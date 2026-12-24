# SPDX-License-Identifier: AGPL-3.0-only
"""Check the device build and its signed App Store export, offline."""
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import zipfile

from jsonschema import Draft202012Validator, FormatChecker
import rfc3339_validator  # Required for jsonschema's optional date-time check.
import xxhash

RUST = Path(__file__).resolve().parent
ROOT = RUST.parent
BUILD = ROOT / "build"
EXPORT = BUILD / "ipa-appstore/solstone.ipa"
BUNDLE = BUILD / "rust-release"
PREFLIGHT = BUILD / "rust-preflight.json"
MANIFEST = "rust-release-manifest.json"
KEY = "c9fb713fe57791afbdebddde7b334e950ce1efcc167d49daf4cc1cbd930bb122"
DENY = "cargo-deny 0.20.2"
TARGET = dict(kind="compiled", triple="aarch64-apple-ios", profile="release", features=[])
WATCH_EXCEPTION = "watchos-arm64_32-pinned-nightly-build-std"
WATCH_NIGHTLY_CHANNEL = "nightly-2026-11-15"
WATCH_NIGHTLY_RUSTC_VERBOSE = """rustc 1.102.0-nightly (5f4effd57 2026-11-13)
binary: rustc
commit-hash: 5f4effd579500175af844241eb179e756190f1e7
commit-date: 2026-11-13
host: aarch64-apple-darwin
release: 1.102.0-nightly
LLVM version: 23.1.5"""
WATCH_RUST = dict(
    package="solstone-watch-smile",
    targets=["aarch64-apple-watchos", "arm64_32-apple-watchos"],
    profile="release",
    features=[],
    nightly_channel=WATCH_NIGHTLY_CHANNEL,
    nightly_rustc_verbose=WATCH_NIGHTLY_RUSTC_VERBOSE,
)
COMPILER = {
    "rustc_verbose": """rustc 1.97.1 (8bab26f4f 2026-07-14)
binary: rustc
commit-hash: 8bab26f4f68e0e26f0bb7960be334d5b520ea452
commit-date: 2026-07-14
host: aarch64-apple-darwin
release: 1.97.1
LLVM version: 22.1.6""",
    "cargo_version": "cargo 1.97.1 (c980f4866 2026-06-30)",
}
TOOLS = {
    "xcodebuild": "Xcode 27.3\nBuild version 27C47", "iphoneos": "27.3",
    "sdk_build": "24C60", "watchos": "27.3", "xcodegen": "Version: 2.45.3",
    "clang": "Apple clang version 21.0.0 (clang-2100.5.3.3)",
    "swiftc": "Apple Swift version 6.4.4 (swiftlang-6.4.4.3.6 clang-2100.5.3.3)",
    "ld": "27200", "codesign_os_build": "26C91",
    "codesign_sha256": "41bc269e5f729351976fd822c696721b6ace353465d405f7e563ec92180c9ec4",
}
SCHEMA = Draft202012Validator(json.loads((RUST / "rust-release-manifest.schema.json").read_bytes()),
                              format_checker=FormatChecker())


def require(condition, message):
    if not condition:
        raise ValueError(message)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def encode(data):
    return (json.dumps(data, separators=(",", ":"), sort_keys=True) + "\n").encode()


def run(*args, cwd=RUST):
    return subprocess.check_output(args, cwd=cwd, text=True).strip()


def now():
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def utc(value):
    require(re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ", value), "expected UTC timestamp")
    return dt.datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ")


def fresh(received, checked):
    age = (utc(checked) - utc(received)).total_seconds()
    require(-300 <= age <= 86400, "stale or future advisory receipt")


def tools():
    rust = dict(rustc_verbose=run("rustc", "-Vv"), cargo_version=run("cargo", "-V"))
    sdk = ("xcrun", "--sdk", "iphoneos")
    signer = Path(run(*sdk, "-f", "codesign"))
    native = dict(
        xcodebuild=run("xcodebuild", "-version"), iphoneos=run(*sdk, "--show-sdk-version"),
        sdk_build=run(*sdk, "--show-sdk-build-version"),
        watchos=run("xcrun", "--sdk", "watchos", "--show-sdk-version"),
        xcodegen=run("xcodegen", "--version"),
        clang=run(*sdk, "clang", "--version").splitlines()[0],
        swiftc=run("xcrun", "swiftc", "--version").splitlines()[0],
        ld=json.loads(run(*sdk, "ld", "-version_details"))["version"],
        codesign_os_build=run("sw_vers", "-buildVersion"), codesign_sha256=sha(signer.read_bytes()))
    for actual, expected in ((rust, COMPILER), (native, TOOLS)):
        for name, version in expected.items():
            require(actual[name] == version, f"unexpected {name} version")
    require(run("rustc", f"+{WATCH_NIGHTLY_CHANNEL}", "-Vv") == WATCH_NIGHTLY_RUSTC_VERBOSE,
            "unexpected watch nightly rustc version")
    nightly_sysroot = Path(run("rustc", f"+{WATCH_NIGHTLY_CHANNEL}", "--print", "sysroot"))
    require((nightly_sysroot / "lib/rustlib/src/rust/library/.cargo/config.toml").is_file()
            and (nightly_sysroot / "lib/rustlib/src/rust/library/vendor").is_dir(),
            "missing vendored rust-src for offline arm64_32 watchOS build")
    require(run("cargo-deny", "--version") == DENY, f"expected {DENY}")
    return rust, native


def audit(packet, locator):
    # cargo-deny 0.20.2 indexes each local mirror by its lowercased URL.
    require(re.fullmatch(r"(?:https|ssh)://[^?#\s]+/rustsec-advisory-db\.git", locator),
            "supply an explicit advisory mirror locator")
    cache_key = xxhash.xxh64_hexdigest(locator.lower().encode(), seed=0xCA80DE71)
    with tempfile.TemporaryDirectory() as work:
        tmp = Path(work)
        receipt = tmp / "freshness.json"
        bundle = tmp / "advisory-db.bundle"
        key = tmp / "solpbc-transparency-1.pub"
        for path in (key, receipt, receipt.with_suffix(".json.minisig"), bundle):
            shutil.copyfile(packet / path.name, path)
        require(sha(key.read_bytes()) == KEY, "unexpected advisory signing key")
        run("minisign", "-Vm", receipt, "-p", key)
        raw = receipt.read_bytes()
        info = json.loads(raw)
        commit, acquired = info["synced_commit"], info["utc"]
        require(re.fullmatch("[a-f0-9]{40}", commit) and
                raw == encode(dict(max_age=86400, synced_commit=commit, utc=acquired)), "invalid receipt")
        fresh(acquired, now())
        heads = run("git", "bundle", "list-heads", bundle, cwd=tmp).splitlines()
        require(sorted(heads) == [commit + " HEAD", commit + " refs/heads/main"], "wrong advisory revision")
        db = tmp / "db" / ("rustsec-advisory-db.git-" + cache_key)
        run("git", "-c", "protocol.allow=never", "-c", "protocol.file.allow=always",
            "clone", "--quiet", "--no-tags", bundle, db, cwd=tmp)
        require(run("git", "rev-parse", "HEAD", cwd=db) == commit and
                not run("git", "status", "--porcelain", cwd=db), "wrong advisory checkout")
        tree = run("git", "rev-parse", "HEAD^{tree}", cwd=db)
        policy = (RUST / "deny.toml").read_text()
        header = "[advisories]\n"
        require(policy.count(header) == 1, "missing advisory policy")
        config = tmp / "deny.toml"
        config.write_text(policy.replace(header, header + f"db-path = {json.dumps(str(db.parent))}\n"
                                         f"db-urls = [{json.dumps(locator)}]\n"))
        run("cargo-deny", "--manifest-path", RUST / "Cargo.toml", "--locked", "--offline",
            "--config", config, "check", "licenses", "bans", "sources", "advisories")
        checked = now()
        fresh(acquired, checked)
        return dict(revision=commit, tree=tree, received_at=acquired, receipt_sha256=sha(raw),
                    bundle_sha256=sha(bundle.read_bytes())), checked


def source():
    commit = run("git", "rev-parse", "HEAD", cwd=ROOT)
    spec = (ROOT / "project.yml").read_text()
    version, = re.findall(r'(?m)^    MARKETING_VERSION: "(\d+\.\d+\.\d+)"$', spec)
    build, = re.findall(r"(?m)^    CURRENT_PROJECT_VERSION: ([1-9]\d*)$", spec)
    return dict(schema_version=1, product="solstone-swift", version=version, build=build,
                source_commit=commit, source_dirty=False, cargo_lock_sha256=sha((RUST / "Cargo.lock").read_bytes()),
                policy_sha256=sha((RUST / "deny.toml").read_bytes()), target=TARGET,
                watch_rust=WATCH_RUST, active_exceptions=[WATCH_EXCEPTION])


def clean(expected, initial=False):
    require(run("git", "rev-parse", "HEAD") == expected, "wrong release commit")
    require(not run("git", "status", "--porcelain", "--untracked-files=all", cwd=ROOT), "dirty release source")
    if initial:
        require(not (ROOT / "config/testflight.env").is_symlink(), "unexpected signing config link")
        extra = run("git", "ls-files", "--others", "-z", cwd=ROOT).strip("\0").split("\0")
        require(set(extra) <= {"", "config/testflight.env"}, "use a fresh checkout without ignored outputs")
        for path in (BUILD, RUST / "build", ROOT / "DerivedData", ROOT / "solstone-swift.xcodeproj"):
            require(not os.path.lexists(path), "release output already exists")


def preflight():
    commit = os.environ["RELEASE_COMMIT"]
    clean(commit, initial=True)
    require(not any(k.startswith(("CARGO_PROFILE_", "CARGO_TARGET_", "CARGO_BUILD_", "RUSTC"))
                    or k in ("RUSTFLAGS", "CARGO_ENCODED_RUSTFLAGS", "RUSTUP_TOOLCHAIN")
                    for k in os.environ), "remove compiler overrides")
    rust, native = tools()
    evidence = source()
    graph = json.loads(run("cargo", "metadata", "--format-version", "1", "--locked", "--offline",
                           "--filter-platform", TARGET["triple"]))["resolve"]
    root, = (node for node in graph["nodes"] if node["id"] == graph["root"])
    require(root["features"] == TARGET["features"], "unexpected device features")
    for watch_triple in WATCH_RUST["targets"]:
        wmeta = json.loads(run("cargo", "metadata", "--format-version", "1", "--locked", "--offline",
                               "--filter-platform", watch_triple))
        watch_pkg, = (pkg["id"] for pkg in wmeta["packages"] if pkg["name"] == WATCH_RUST["package"])
        watch_node, = (node for node in wmeta["resolve"]["nodes"] if node["id"] == watch_pkg)
        require(watch_node["features"] == WATCH_RUST["features"],
                f"unexpected watch features for {watch_triple}")
    run(sys.executable, "-B", RUST / "notices.py", "--check")
    snapshot, checked = audit(Path(os.environ["ADVISORY_PACKET"]), os.environ["ADVISORY_LOCATOR"])
    clean(commit, initial=True)
    evidence.update(rust=rust, native_tools=native, advisory_snapshot=snapshot,
                    dependency_policy=dict(cargo_deny_version=DENY, deterministic_gate="pass",
                                           advisory_checked_at=checked))
    BUILD.mkdir()
    PREFLIGHT.write_bytes(encode(evidence))
    print("Rust release preflight passed", commit, snapshot["revision"], checked)


def package(ipa, facts):
    with zipfile.ZipFile(ipa) as archive:
        prefix = "Payload/solstone-swift.app/"
        names = archive.namelist()
        require({n.split("/")[1] for n in names if n.startswith("Payload/") and n != "Payload/"}
                == {"solstone-swift.app"}, "expected one app")

        def read(name):
            member = prefix + name
            require(names.count(member) == 1, f"expected one {member}")
            return archive.read(member)

        info = plistlib.loads(read("Info.plist"))
        for key, value in dict(CFBundleIdentifier="app.solstone.swift", CFBundleExecutable="solstone-swift",
                               CFBundleVersion=facts["build"], CFBundleShortVersionString=facts["version"],
                               DTPlatformName="iphoneos", DTSDKBuild=TOOLS["sdk_build"],
                               DTXcodeBuild=TOOLS["xcodebuild"].split()[-1],
                               solstoneSourceCommit=facts["source_commit"],
                               solstoneBuildConfiguration="Release").items():
            require(info.get(key) == value, f"unexpected IPA {key}")
        exe = read(info["CFBundleExecutable"])
        magic, cpu, _, kind, count = struct.unpack_from("<5I", exe)
        require((magic, cpu, kind) == (0xfeedfacf, 0x0100000c, 2), "expected arm64 Mach-O executable")
        offset = 32
        platforms = []
        for _ in range(count):
            cmd, size = struct.unpack_from("<II", exe, offset)
            require(size >= 8 and offset + size <= len(exe), "invalid Mach-O load command")
            if cmd == 0x32:  # LC_BUILD_VERSION
                platforms.append(struct.unpack_from("<I", exe, offset + 8)[0])
            offset += size
        require(platforms == [2], "expected device iOS build")
        # Classify the export. Signing and verification belong to Xcode and the device gate.
        profile = read("embedded.mobileprovision")
        start = profile.index(b"<?xml")
        data = plistlib.loads(profile[start:profile.index(b"</plist>", start) + 8])
        rights = data["Entitlements"]
        require(not {"ProvisionedDevices", "ProvisionsAllDevices"}.intersection(data)
                and rights.get("get-task-allow") is False and rights.get("beta-reports-active") is True,
                "expected App Store provisioning profile")
        for path in (ROOT / "THIRD_PARTY_NOTICES.md", RUST / "notices/RustNotices.txt"):
            require(read(path.name) == path.read_bytes(), f"wrong packaged {path.name}")
        # Embedded Watch app links SolstoneSmile (Rust) across arm64 + arm64_32.
        watch_info = plistlib.loads(read("Watch/SolstoneWatch.app/Info.plist"))
        require(watch_info.get("CFBundleIdentifier") == "app.solstone.swift.watch"
                and watch_info.get("CFBundleVersion") == facts["build"]
                and watch_info.get("CFBundleShortVersionString") == facts["version"],
                "unexpected embedded Watch Info.plist")
        watch_exe = read("Watch/SolstoneWatch.app/" + watch_info["CFBundleExecutable"])
        fat_magic, nfat = struct.unpack_from(">2I", watch_exe, 0)
        require(fat_magic == 0xcafebabe and nfat == 2, "expected universal arm64+arm64_32 Watch Mach-O")
        seen_slices = {}
        for i in range(nfat):
            fat_cpu, _, slice_off, slice_size, _ = struct.unpack_from(">5I", watch_exe, 8 + i * 20)
            require(slice_off + slice_size <= len(watch_exe) and slice_size >= 32, "invalid fat Watch slice")
            slice_bytes = watch_exe[slice_off:slice_off + slice_size]
            smagic, scpu, _, skind, scount = struct.unpack_from("<5I", slice_bytes, 0)
            require(scpu == fat_cpu and skind == 2, "expected Mach-O executable in Watch slice")
            if smagic == 0xfeedfacf:
                require(scpu == 0x0100000c, "unexpected 64-bit Watch CPU")
                soff = 32
            elif smagic == 0xfeedface:
                require(scpu == 0x0200000c, "unexpected 32-bit Watch CPU")
                soff = 28
            else:
                raise ValueError("unexpected Watch Mach-O magic")
            wplatforms = []
            for _ in range(scount):
                cmd, size = struct.unpack_from("<II", slice_bytes, soff)
                require(size >= 8 and soff + size <= len(slice_bytes), "invalid Watch Mach-O load command")
                if cmd == 0x32:  # LC_BUILD_VERSION
                    wplatforms.append(struct.unpack_from("<I", slice_bytes, soff + 8)[0])
                soff += size
            require(wplatforms == [4], "expected watchOS device build in Watch slice")
            seen_slices[scpu] = smagic
        require(seen_slices == {0x0100000c: 0xfeedfacf, 0x0200000c: 0xfeedface},
                "expected arm64 and arm64_32 watchOS slices")


def artifact_name(facts):
    return f"solstone-swift-{facts['version']}-{facts['build']}-appstore.ipa"


def artifact(path):
    require(path.is_file() and not path.is_symlink(), "expected regular IPA")
    data = path.read_bytes()
    return dict(path=path.name, sha256=sha(data), bytes=len(data))


def validate(directory, facts, candidate=None):
    name = artifact_name(facts)
    require(not directory.is_symlink() and {p.name for p in directory.iterdir()} == {name, MANIFEST},
            "expected exactly the versioned IPA and its manifest")
    manifest = directory / MANIFEST
    require(manifest.is_file() and not manifest.is_symlink(), "expected regular manifest")
    raw = manifest.read_bytes()
    record = json.loads(raw)
    SCHEMA.validate(record)
    require(raw == encode(record), "noncanonical or duplicate manifest fields")
    snapshot = record["advisory_snapshot"]
    checked = record["dependency_policy"]["advisory_checked_at"]
    fresh(snapshot["received_at"], checked)
    for field, length in (("tree", 40), ("revision", 40), ("bundle_sha256", 64), ("receipt_sha256", 64)):
        require(re.fullmatch(f"[a-f0-9]{{{length}}}", snapshot[field]), "bad snapshot " + field)
    receipt = dict(max_age=86400, synced_commit=snapshot["revision"], utc=snapshot["received_at"])
    require(sha(encode(receipt)) == snapshot["receipt_sha256"] and len(snapshot) == 5, "wrong receipt")
    ipa = directory / name
    expected = dict(facts, rust=COMPILER, native_tools=TOOLS, advisory_snapshot=snapshot,
                    dependency_policy=dict(cargo_deny_version=DENY, deterministic_gate="pass",
                                           advisory_checked_at=checked))
    if candidate is not None:
        require(candidate == expected, "release inputs changed")
        fresh(snapshot["received_at"], now())
    require(raw == encode(dict(expected, artifacts=[artifact(ipa)])), "manifest or artifact mismatch")
    package(ipa, facts)
    return record["artifacts"][0]["sha256"]


def check_export():
    require(not EXPORT.parent.is_symlink() and not BUILD.is_symlink()
            and [p for p in EXPORT.parent.iterdir() if p.suffix.lower() == ".ipa"] == [EXPORT],
            "expected only solstone.ipa in App Store export")
    return artifact(EXPORT)["sha256"]


def candidate(finalize):
    facts = source()
    clean(facts["source_commit"])
    evidence = json.loads(PREFLIGHT.read_bytes())
    digest = check_export()
    if finalize:
        require(evidence["source_commit"] == os.environ["RELEASE_COMMIT"], "release commit changed")
        tools()
        BUNDLE.mkdir()
        ipa = BUNDLE / artifact_name(facts)
        shutil.copyfile(EXPORT, ipa)
        (BUNDLE / MANIFEST).write_bytes(encode(dict(evidence, artifacts=[artifact(ipa)])))
    require(validate(BUNDLE, facts, evidence) == digest, "IPA changed after export")
    return digest


def historical(directory):
    facts = source()
    clean(facts["source_commit"])
    tag = f"refs/tags/v{facts['version']}-{facts['build']}"
    require(run("git", "rev-parse", tag + "^{commit}") == facts["source_commit"], "wrong release tag")
    print("Retained App Store IPA SHA-256", validate(directory, facts))


if __name__ == "__main__":
    if sys.argv[1:] == ["preflight"]:
        preflight()
    elif sys.argv[1:] in (["finalize"], ["verify"]):
        print("App Store IPA SHA-256", candidate(sys.argv[1] == "finalize"))
    elif len(sys.argv) == 3 and sys.argv[1] == "historical":
        historical(Path(sys.argv[2]))
    else:
        sys.exit("expected preflight, finalize, verify or historical DIRECTORY")
