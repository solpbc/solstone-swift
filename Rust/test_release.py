# SPDX-License-Identifier: AGPL-3.0-only
"""Offline checks with inert export bytes and no Apple credentials."""
import copy
import os
from pathlib import Path
import plistlib
import struct
import tempfile
import unittest
from unittest.mock import patch
from zipfile import ZipFile, ZipInfo

from jsonschema import ValidationError
import release as r


def fixture(path, facts, platform=2, development=False, truncate=False):
    profile = {"Entitlements": {"get-task-allow": development, "beta-reports-active": True}}
    info = dict(CFBundleIdentifier="app.solstone.swift", CFBundleExecutable="solstone-swift",
                CFBundleVersion=facts["build"], CFBundleShortVersionString=facts["version"],
                DTPlatformName="iphoneos", DTSDKBuild=r.TOOLS["sdk_build"],
                DTXcodeBuild=r.TOOLS["xcodebuild"].split()[-1],
                solstoneSourceCommit=facts["source_commit"], solstoneBuildConfiguration="Release")
    with ZipFile(path, "w") as z:
        def put(name, data):
            z.writestr(ZipInfo("Payload/solstone-swift.app/" + name), data)
        put("Info.plist", plistlib.dumps(info))
        put("embedded.mobileprovision", plistlib.dumps(profile))
        put("solstone-swift", struct.pack("<14I", 0xfeedfacf, 0x0100000c, 0, 2, 1, 24, 0, 0,
                                         0x32, 24, platform, 0, 0, 0))
        put("THIRD_PARTY_NOTICES.md", (r.ROOT / "THIRD_PARTY_NOTICES.md").read_bytes())
        rust = (r.RUST / "notices/RustNotices.txt").read_bytes()
        put("RustNotices.txt", rust[:200] + rust[300:] if truncate else rust)


def inputs(facts):
    stamp = "2026-12-12T01:02:03Z"
    receipt = r.encode(dict(utc=stamp, max_age=86400, synced_commit="a"*40))
    return dict(facts, rust=r.COMPILER, native_tools=r.TOOLS,
                dependency_policy=dict(advisory_checked_at=stamp, cargo_deny_version=r.DENY,
                                       deterministic_gate="pass"),
                advisory_snapshot=dict(revision="a"*40, tree="b"*40, received_at=stamp,
                                       receipt_sha256=r.sha(receipt), bundle_sha256="c"*64))


class Evidence(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.facts = dict(schema_version=1, product="solstone-swift", version="0.0.0", build="1",
                          source_commit="1"*40, source_dirty=False, cargo_lock_sha256="2"*64,
                          policy_sha256="3"*64, target=r.TARGET, active_exceptions=[])
        self.bundle = self.root / "bundle"
        self.ipa = self.bundle / r.artifact_name(self.facts)
        self.manifest = self.bundle / r.MANIFEST
        self.export = self.root / "solstone.ipa"
        self.pre = self.root / "pre.json"
        commit = patch.dict(os.environ, RELEASE_COMMIT=self.facts["source_commit"])
        commit.start()
        self.addCleanup(commit.stop)
        self.pre.write_bytes(r.encode(inputs(self.facts)))
        fixture(self.export, self.facts)
        with self.environment():
            r.candidate(True)
        self.record = r.json.loads(self.manifest.read_bytes())

    def environment(self):
        return patch.multiple(r, BUNDLE=self.bundle, PREFLIGHT=self.pre, EXPORT=self.export,
                              source=lambda: self.facts, tools=lambda: None, clean=lambda _: None,
                              now=lambda: "2026-12-12T02:00:00Z")

    def test_deterministic_and_export_rechecked(self):
        other = self.root / "second"
        with self.environment(), patch.object(r, "BUNDLE", other):
            r.candidate(True)
            self.assertEqual({f.name: f.read_bytes() for f in other.iterdir()},
                             {f.name: f.read_bytes() for f in self.bundle.iterdir()})
            r.candidate(False)
            self.export.write_bytes(self.export.read_bytes() + b"repack")
            with self.assertRaisesRegex(ValueError, "changed after"):
                r.candidate(False)

    def test_manifest_mutations(self):
        for path, value in (
            ("source_commit", "2"*40), ("source_dirty", True), ("version", "9.9.9"),
            ("cargo_lock_sha256", "4"*64), ("active_exceptions", ["new"]),
            ("target.kind", "source"), ("target.triple", "aarch64-apple-ios-sim"),
            ("target.profile", "debug"), ("target.features", ["extra"]),
            ("native_tools.ld", "wrong"), ("native_tools", {}), ("rust.cargo_version", "wrong"),
            ("native_tools.secret", "/private/SECRET"), ("dependency_policy.deterministic_gate", "fail"),
            ("dependency_policy.advisory_checked_at", "2026-12-16T00:00:00Z"),
            ("dependency_policy.advisory_checked_at", "2026-12-12T01:02:03+00:00"),
            ("advisory_snapshot.revision", "f"*40), ("artifacts.0.bytes", 1),
            ("artifacts.0.sha256", "1"*64), ("artifacts.0.path", "../other"),
            ("artifacts.0.path", "/absolute"), ("artifacts.0.path", "device.ipa"),
            ("artifacts", []), ("artifacts", self.record["artifacts"] * 2),
        ):
            with self.subTest(path=path):
                record = copy.deepcopy(self.record)
                cursor = record
                *keys, last = path.split(".")
                for key in keys:
                    cursor = cursor[int(key) if key.isdigit() else key]
                cursor[last] = value
                self.manifest.write_bytes(r.encode(record))
                with self.assertRaises((ValidationError, ValueError)):
                    r.validate(self.bundle, self.facts)
        self.record["dependency_policy"]["advisory_checked_at"] = "2026-02-30T12:34:56Z"
        with self.assertRaises(ValidationError):
            r.SCHEMA.validate(self.record)

    def test_changed_membership(self):
        for extra in ("old.ipa", "another.json", "unknown", self.ipa.name.upper()):
            with self.subTest(extra=extra):
                path = self.bundle / extra
                if path.exists():  # Case-insensitive filesystems cannot hold both names.
                    continue
                path.touch()
                with self.assertRaises(ValueError):
                    r.validate(self.bundle, self.facts)
                path.unlink()
        self.ipa.rename(self.root / "copy")
        with self.assertRaises(ValueError):
            r.validate(self.bundle, self.facts)
        self.ipa.symlink_to(self.root / "copy")
        with self.assertRaises(ValueError):
            r.validate(self.bundle, self.facts)
        self.ipa.unlink()
        os.mkfifo(self.ipa)
        with self.assertRaises(ValueError):
            r.validate(self.bundle, self.facts)

    def test_wrong_export_with_matching_digest(self):
        for changes in (dict(development=True), dict(platform=7), dict(truncate=True)):
            with self.subTest(changes=changes):
                fixture(self.ipa, self.facts, **changes)
                self.record["artifacts"] = [r.artifact(self.ipa)]
                self.manifest.write_bytes(r.encode(self.record))
                with self.assertRaises(ValueError):
                    r.validate(self.bundle, self.facts)

    def test_refuse_dirty_or_ignored_inputs(self):
        for status in (["wrong"], ["commit", " M Rust/Cargo.lock"],
                       ["commit", "?? source.swift"], ["commit", "", "Sources/sneaky.ipa"]):
            with patch.object(r, "run", side_effect=status), self.assertRaises(ValueError):
                r.clean("commit", initial=True)

    def test_failed_advisory_never_issues_evidence(self):
        with self.environment(), patch.dict(os.environ, RELEASE_COMMIT="1"*40, ADVISORY_PACKET=".",
                                            ADVISORY_LOCATOR="test", clear=True), \
                patch.object(r, "clean"), patch.object(r, "tools", return_value=({}, {})), \
                patch.object(r, "run", return_value='{"resolve":{"root":1,"nodes":[{"id":1,"features":[]}]}}'), \
                patch.object(r, "audit", side_effect=ValueError("audit failed")):
            self.pre.unlink()
            with self.assertRaisesRegex(ValueError, "audit failed"):
                r.preflight()
            self.assertFalse(self.pre.exists())


if __name__ == "__main__":
    unittest.main()
