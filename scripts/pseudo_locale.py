#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 sol pbc
"""Dev/test-only en-XA pseudo-locale sweep for solstone-swift.

Transforms compiled en-US.lproj *.strings and *.stringsdict resources inside
an isolated APFS clone of the simulator test products into bracketed,
vowel-expanded `⟦...⟧` BEFORE placeholder interpolation, preserving committed
Localization/, i18n/generated/, i18n/generated-lock.json, and
Sources/Push/PushMessages.xcstrings byte-unchanged.

Runs PseudoLocaleTests (iOS) and WatchPseudoLocaleTests (watchOS) on freshly
created ephemeral simulators that are always deleted on exit, then checks every
captured string, canary, scenario, plural branch, protected slot, and rendered
en-XA PNG output.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import random
import re
import shutil
import signal
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parent.parent

PLURAL_KEYS = frozenset({"zero", "one", "two", "few", "many", "other"})

VOWEL_MAP = str.maketrans({
    "a": "áá",
    "e": "éé",
    "i": "íí",
    "o": "óó",
    "u": "úú",
    "A": "ÁÁ",
    "E": "ÉÉ",
    "I": "ÍÍ",
    "O": "ÓÓ",
    "U": "ÚÚ",
})

# Preserve printf specifiers, stringsdict substitutions, and AppShortcuts tokens.
PLACEHOLDER_RE = re.compile(
    r"%%"
    r"|%(?:\d+\$)?#@[^@]+@"
    r"|%(?:\d+\$)?[-+ #0]*(?:\d+|\*)?(?:\.(?:\d+|\*))?(?:hh|h|ll|l|q|z|t|j)?[@dDiIuUxXoOeEfFgGcCsSp]"
    r"|\$\{[A-Za-z0-9_]+\}"
)

# Keep fixed product marks and inline technical tokens verbatim inside brackets.
PROTECTED_INLINE_RE = re.compile(
    r"https?://[^\s,);]+"
    r"|[^\s@]+@solstone\.app"
    r"|\bsolstone\.me\b"
    r"|\bsolstone\.app\b"
    r"|\bsol pbc\b"
    r"|\bsolstone\b"
    r"|\bvit\b",
    re.IGNORECASE,
)

# Whole phrases allowed outside ⟦...⟧ when passed dynamically or emitted as fixed marks/OS names.
ALLOWED_PHRASES = (
    "solstone.me",
    "solstone.app",
    "sol pbc",
    "Google Takeout",
    "Apple Watch",
    "Face ID",
    "Touch ID",
    "Optic ID",
    "Connect IQ",
    "App Store",
    "Control Center",
    "Dynamic Island",
    "Smart Stack",
)

# Surgical allowlist: fixed marks, OS proper names, units/formats, and distinctive Fx* fixtures.
# Never add common English UI words, wire/protocol tokens, or third-party app nouns here.
ALLOWED_TOKENS = frozenset({
    "solstone",
    "vit",
    "Apple",
    "iPhone",
    "iPad",
    "iOS",
    "iPadOS",
    "watchOS",
    "macOS",
    "iCloud",
    "TestFlight",
    "PDF",
    "ZIP",
    "PNG",
    "JPG",
    "JPEG",
    "HEIC",
    "MOV",
    "MP4",
    "M4A",
    "AI",
    "MCP",
    "KB",
    "MB",
    "GB",
    "KiB",
    "MiB",
    "GiB",
    "ms",
    "px",
    "dB",
    "Hz",
    "kHz",
    "FPS",
    # Distinctive synthetic fixtures owned by PseudoLocaleTests / WatchPseudoLocaleTests.
    "FxJournal",
    "FxDevice",
    "FxPhone",
    "FxTablet",
    "FxWatch",
    "FxFolder",
    "FxVault",
    "FxTileAlpha",
    "FxCalendar",
    "FxFile",
    "FxOwner",
    "fx-host.example",
    "fx-export.zip",
    "fx-notes.md",
    "fx-photo.heic",
    "fx-mark-alpha",
    "fx-import-01",
    "support@solstone.app",
    "go.solstone.app",
    "link.solstone.app",
    "solstone.app",
    "solstone.me",
})

# Scoped allowlist for explicit diagnostic/about technical tokens only.
SCOPED_ALLOWED_TOKENS = {
    "about_tech": frozenset({
        "ios",
        "ipados",
        "watchos",
        "macos",
        "linux",
        "windows",
        "arm64",
        "x86_64",
    }),
    "shortcut_template": frozenset({
        "applicationName",
    }),
}

REQUIRED_IOS_BUNDLES = (
    "solstone-swift.app",
    "solstone-swift.app/PlugIns/solstone-swiftTests.xctest",
    "solstone-swift.app/PlugIns/SolstoneNotificationService.appex",
    "solstone-swift.app/PlugIns/SolstoneLiveActivityWidget.appex",
    "solstone-swift.app/PlugIns/SolstoneShareExtension.appex",
    "solstone-swift.app/PlugIns/SolstoneSafariExtension.appex",
    "solstone-swift.app/PlugIns/solstone-broadcast.appex",
    "solstone-swift.app/Watch/SolstoneWatch.app",
    "solstone-swift.app/Watch/SolstoneWatch.app/PlugIns/SolstoneWatchComplication.appex",
)

REQUIRED_IOS_SCENARIOS = frozenset({
    "canary.app",
    "canary.tests",
    "canary.notification_service",
    "canary.live_activity",
    "canary.share_extension",
    "canary.safari_extension",
    "canary.broadcast_extension",
    "canary.watch_app",
    "canary.watch_complication",
    "canary.push_messages",
    "canary.info_plist",
    "canary.app_shortcuts",
    "plural.waiting.one",
    "plural.waiting.other",
    "plural.push_proof_count.one",
    "plural.push_proof_count.other",
    "plural.watch_waiting.one",
    "plural.watch_waiting.other",
    "plural.watch_today_handed.one",
    "plural.watch_today_handed.other",
    "state.home.happy",
    "state.home.unpaired",
    "state.home.offline",
    "state.home.queued",
    "state.home.stalled",
    "state.home.awaiting_mark",
    "state.home.journal_gap",
    "state.source.disk_full",
    "state.source.denied",
    "state.source.enrolling_paired",
    "state.watch.unknown",
    "state.watch.stale",
    "state.garmin.quiet",
    "state.import.failure",
    "state.glow.attention",
    "state.glow.not_ready",
    "state.webtile.refused",
    "state.social_join.error",
    "state.widget.small_unavailable",
    "state.live_activity.backlog_zero",
})

REQUIRED_WATCH_SCENARIOS = frozenset({
    "canary.watch_tests",
    "state.watch_face.active",
    "state.watch_face.off",
    "state.watch_face.enrolling",
    "state.watch_face.attention",
    "state.complication.offline",
    "state.complication.healthy",
    "state.complication.attention",
    "state.complication.paused",
    "state.complication.connecting",
    "state.watch_glow.guide",
    "state.watch_glow.categories",
    "state.watch_glow.mic_pills",
    "state.watch_glow.errors",
})

MIN_IOS_ENTRIES = 60
MIN_IOS_RENDERS = 8
MIN_WATCH_ENTRIES = 28
MIN_WATCH_RENDERS = 7

BYTE_LOCK_PATHS = (
    "Localization",
    "i18n/generated",
    "i18n/generated-lock.json",
    "Sources/Push/PushMessages.xcstrings",
)

BRACKET_RE = re.compile(r"⟦[^⟦⟧]*⟧")
ASCII_WORD_RE = re.compile(r"[A-Za-z][A-Za-z0-9._:/-]*")
PHRASE_RES = tuple(
    re.compile(r"(?<![A-Za-z])" + re.escape(p) + r"(?![A-Za-z])")
    for p in ALLOWED_PHRASES
)

DEFAULT_IOS_RUNTIME = "com.apple.CoreSimulator.SimRuntime.iOS-26-5"
DEFAULT_IOS_DEVICETYPE = "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"
DEFAULT_WATCH_RUNTIME = "com.apple.CoreSimulator.SimRuntime.watchOS-26-5"
DEFAULT_WATCH_DEVICETYPE = "com.apple.CoreSimulator.SimDeviceType.Apple-Watch-Series-11-46mm"


def snapshot_byte_locks(root: Path) -> dict[str, str]:
    digests: dict[str, str] = {}
    for rel in BYTE_LOCK_PATHS:
        target = root / rel
        if target.is_file():
            digests[rel] = hashlib.sha256(target.read_bytes()).hexdigest()
        elif target.is_dir():
            for child in sorted(p for p in target.rglob("*") if p.is_file()):
                child_rel = child.relative_to(root).as_posix()
                digests[child_rel] = hashlib.sha256(child.read_bytes()).hexdigest()
    return digests


def transform_text_segment(segment: str) -> str:
    if not re.search(r"[A-Za-z]", segment):
        return segment
    strip_chars = " \t\r\n\u00a0\u200e\u200f\u202a\u202b\u202c\u202d\u202e\u2066\u2067\u2068\u2069\ufeff"
    leading_len = len(segment) - len(segment.lstrip(strip_chars))
    trailing_len = len(segment) - len(segment.rstrip(strip_chars))
    leading = segment[:leading_len]
    trailing = segment[len(segment) - trailing_len:] if trailing_len else ""
    core = segment[leading_len : len(segment) - trailing_len if trailing_len else len(segment)]

    parts: list[str] = []
    pos = 0
    for match in PROTECTED_INLINE_RE.finditer(core):
        if match.start() > pos:
            parts.append(core[pos : match.start()].translate(VOWEL_MAP))
        parts.append(match.group(0))
        pos = match.end()
    if pos < len(core):
        parts.append(core[pos:].translate(VOWEL_MAP))
    return f"{leading}⟦{''.join(parts)}⟧{trailing}"


def pseudo_localize_template(template: str) -> str:
    """Wrap each literal text segment between placeholders in ⟦...⟧."""
    out: list[str] = []
    pos = 0
    for match in PLACEHOLDER_RE.finditer(template):
        if match.start() > pos:
            out.append(transform_text_segment(template[pos : match.start()]))
        out.append(match.group(0))
        pos = match.end()
    if pos < len(template):
        out.append(transform_text_segment(template[pos:]))
    result = "".join(out)
    before = PLACEHOLDER_RE.findall(template)
    after = PLACEHOLDER_RE.findall(result)
    if before != after:
        raise ValueError(f"placeholder mismatch: {template!r} -> {result!r}")
    return result


def transform_strings_plist(data: bytes) -> tuple[bytes, int]:
    obj = plistlib.loads(data)
    if not isinstance(obj, dict):
        raise ValueError(".strings root must be a dict")
    transformed: dict[str, str] = {}
    for key, value in obj.items():
        if not isinstance(value, str):
            raise ValueError(f".strings value for {key} is not a string")
        transformed[key] = pseudo_localize_template(value)
    return plistlib.dumps(transformed, fmt=plistlib.FMT_BINARY), len(transformed)


def transform_stringsdict_node(node: object) -> object:
    if not isinstance(node, dict):
        raise ValueError(".stringsdict entry must be a dict")
    out: dict[str, object] = {}
    for key, value in node.items():
        if isinstance(value, dict):
            out[key] = transform_stringsdict_node(value)
        elif (key in PLURAL_KEYS or key == "NSStringLocalizedFormatKey") and isinstance(value, str):
            out[key] = pseudo_localize_template(value)
        else:
            out[key] = value
    return out


def transform_stringsdict_plist(data: bytes) -> tuple[bytes, int]:
    obj = plistlib.loads(data)
    if not isinstance(obj, dict):
        raise ValueError(".stringsdict root must be a dict")
    transformed = {k: transform_stringsdict_node(v) for k, v in obj.items()}
    return plistlib.dumps(transformed, fmt=plistlib.FMT_BINARY), len(transformed)


def transform_loctable_if_supported(path: Path) -> None:
    raise RuntimeError(
        f"unexpected .loctable resource encountered (not transformed): {path}; "
        "add explicit .loctable handling before relaxing this check"
    )


def has_balanced_brackets(text: str) -> bool:
    depth = 0
    for ch in text:
        if ch == "⟦":
            if depth > 0:
                return False
            depth += 1
        elif ch == "⟧":
            if depth == 0:
                return False
            depth -= 1
    return depth == 0


def find_unbracketed_hits(text: str, scope: str = "ui") -> list[str]:
    if not has_balanced_brackets(text):
        return ["<unbalanced-brackets>"]
    stripped = text
    while BRACKET_RE.search(stripped):
        stripped = BRACKET_RE.sub(" ", stripped)
    for rx in PHRASE_RES:
        stripped = rx.sub(" ", stripped)
    stripped = re.sub(r"https?://[^\s,);]+", " ", stripped)
    stripped = re.sub(r"[^\s@]+@solstone\.app", " ", stripped)
    scoped = SCOPED_ALLOWED_TOKENS.get(scope, frozenset())

    hits: list[str] = []
    for match in ASCII_WORD_RE.finditer(stripped):
        token = match.group(0).strip(".,:;!?()[]{}\"'`<>")
        if not token:
            continue
        if token in ALLOWED_TOKENS or token in scoped:
            continue
        if re.fullmatch(r"v?\d+(?:\.\d+)+(?:-[A-Za-z0-9]+)?", token):
            continue
        hits.append(token)
    return hits


def check_protected_slots(root: Path) -> list[str]:
    """Verify every non-whitespace protected_slots literal survives unmutated in en-XA
    and every consent/legal/statutory/payment meta row matches source-lock.json."""
    meta_dir = root / "i18n/catalog/meta"
    if not meta_dir.is_dir():
        return [f"missing meta directory: {meta_dir}"]

    lock_path = root / "i18n/catalog/source-lock.json"
    lock_map: dict[str, str] = {}
    if lock_path.is_file():
        lock_data = json.loads(lock_path.read_text(encoding="utf-8"))
        lock_map = {entry["id"]: entry["source"] for entry in lock_data.get("messages", [])}

    info_id_map: dict[str, str] = {}
    targets_path = root / "i18n/targets.json"
    if targets_path.is_file():
        targets_data = json.loads(targets_path.read_text(encoding="utf-8"))
        for target_name, keys in targets_data.get("info", {}).items():
            for plist_key, spec in keys.items():
                msg_id = spec.get("id") if isinstance(spec, dict) else None
                if msg_id:
                    info_id_map[f"{target_name}:{plist_key}"] = msg_id

    def extract_xcstrings(xc_path: Path, out: dict[str, str], map_key=None) -> None:
        if not xc_path.is_file():
            return
        xc = json.loads(xc_path.read_text(encoding="utf-8"))
        for k, entry in xc.get("strings", {}).items():
            target_k = map_key(k) if map_key else k
            loc = entry.get("localizations", {}).get("en-US", {})
            unit = loc.get("stringUnit", {}).get("value")
            if isinstance(unit, str):
                out[target_k] = unit
            for sub in loc.get("substitutions", {}).values():
                for var in sub.get("variations", {}).get("plural", {}).values():
                    punit = var.get("stringUnit", {}).get("value")
                    if isinstance(punit, str):
                        out[target_k] = out.get(target_k, "") + "\n" + punit

    catalog_strings: dict[str, str] = {}
    extract_xcstrings(root / "Localization/Localizable.xcstrings", catalog_strings)
    extract_xcstrings(root / "Localization/AppShortcuts.xcstrings", catalog_strings)
    extract_xcstrings(root / "Sources/Push/PushMessages.xcstrings", catalog_strings)

    info_strings_by_id: dict[str, str] = {}
    for xp in sorted((root / "Localization/Metadata").glob("*/InfoPlist.xcstrings")):
        target_name = xp.parent.name
        temp: dict[str, str] = {}
        extract_xcstrings(xp, temp)
        for plist_key, val in temp.items():
            msg_id = info_id_map.get(f"{target_name}:{plist_key}")
            if msg_id:
                info_strings_by_id[msg_id] = val

    failures: list[str] = []
    for meta_path in sorted(meta_dir.glob("*.json")):
        meta = json.loads(meta_path.read_text(encoding="utf-8"))
        msg_id = meta_path.stem
        risk = meta.get("risk", "routine")
        if risk in ("consent", "legal", "statutory", "payment") and lock_map:
            meta_rev = meta.get("source_revision")
            lock_rev = lock_map.get(msg_id)
            if not meta_rev or meta_rev != lock_rev:
                failures.append(
                    f"{msg_id}: risk={risk} source_revision mismatch "
                    f"(meta={meta_rev!r}, lock={lock_rev!r})"
                )

        slots = [s for s in meta.get("protected_slots", []) if s.get("kind") != "whitespace"]
        if not slots:
            continue
        res_key = "m" + msg_id.encode("utf-8").hex()
        source = catalog_strings.get(res_key) or info_strings_by_id.get(msg_id)
        if source is None:
            continue
        xa = pseudo_localize_template(source)
        for slot in slots:
            val = slot.get("value", "")
            if val and val in source and val not in xa:
                failures.append(
                    f"{msg_id}: protected slot {slot.get('name')}={val!r} mutated in {xa!r}"
                )
    return failures


def clone_tree(src: Path, dst: Path) -> None:
    if sys.platform == "darwin":
        res = subprocess.run(["cp", "-cR", str(src), str(dst)], check=False)
        if res.returncode == 0:
            return
    shutil.copytree(src, dst, symlinks=True)


def transform_bundle_lproj(bundle_path: Path) -> dict[str, int]:
    """Mutate en-US.lproj inside a single staged bundle and remove sibling *.lproj dirs."""
    if not bundle_path.is_dir():
        raise SystemExit(f"staged bundle missing: {bundle_path}")

    for child in list(bundle_path.rglob("*.loctable")):
        if child.is_file():
            transform_loctable_if_supported(child)

    en_dir = bundle_path / "en-US.lproj"
    if not en_dir.is_dir():
        raise SystemExit(f"missing en-US.lproj in staged bundle: {bundle_path}")

    removed = 0
    for child in list(bundle_path.iterdir()):
        if child.is_dir() and child.name.endswith(".lproj") and child.name != "en-US.lproj":
            shutil.rmtree(child)
            removed += 1

    counts: dict[str, int] = {"removed_lproj": removed, "strings_files": 0, "strings_keys": 0, "stringsdict_keys": 0}
    for entry in sorted(en_dir.iterdir()):
        if not entry.is_file():
            continue
        if entry.suffix == ".strings":
            out, n = transform_strings_plist(entry.read_bytes())
            entry.write_bytes(out)
            counts["strings_files"] += 1
            counts["strings_keys"] += n
        elif entry.suffix == ".stringsdict":
            out, n = transform_stringsdict_plist(entry.read_bytes())
            entry.write_bytes(out)
            counts["stringsdict_keys"] += n
    return counts


def resign_bundle(bundle_path: Path) -> None:
    if not shutil.which("codesign"):
        return
    subprocess.run(
        ["codesign", "--force", "--sign", "-", "--preserve-metadata=entitlements", str(bundle_path)],
        check=True,
    )


def stage_products(
    derived: Path,
    stage_root: Path,
    ios_report: Path,
    ios_png_dir: Path,
    watch_report: Path,
    watch_png_dir: Path,
) -> tuple[Path, Path, dict[str, dict[str, int]]]:
    products = derived / "Build/Products"
    src_ios = products / "Debug-iphonesimulator"
    src_watch = products / "Debug-watchsimulator"
    if not src_ios.is_dir():
        raise SystemExit(f"missing Debug-iphonesimulator at {src_ios}")
    if not src_watch.is_dir():
        raise SystemExit(f"missing Debug-watchsimulator at {src_watch}")

    ios_xr_matches = sorted(
        products.glob("solstone-swift_*iphonesimulator*.xctestrun"),
        key=lambda p: p.stat().st_mtime,
    )
    watch_xr_matches = sorted(
        products.glob("SolstoneWatch_*watchsimulator*.xctestrun"),
        key=lambda p: p.stat().st_mtime,
    )
    if not ios_xr_matches:
        raise SystemExit(f"missing iOS .xctestrun in {products}")
    if not watch_xr_matches:
        raise SystemExit(f"missing Watch .xctestrun in {products}")
    src_ios_xr = ios_xr_matches[-1]
    src_watch_xr = watch_xr_matches[-1]

    dst_ios = stage_root / "Debug-iphonesimulator"
    dst_watch = stage_root / "Debug-watchsimulator"
    clone_tree(src_ios, dst_ios)
    clone_tree(src_watch, dst_watch)

    counts: dict[str, dict[str, int]] = {}
    for rel in REQUIRED_IOS_BUNDLES:
        counts[rel] = transform_bundle_lproj(dst_ios / rel)

    # Also transform watch simulator standalone products if present.
    watch_bundles = ["SolstoneWatchTests.xctest"]
    for opt in ("SolstoneWatch.app/PlugIns/SolstoneWatchComplication.appex", "SolstoneWatch.app"):
        if (dst_watch / opt).is_dir():
            watch_bundles.append(opt)
    for rel in watch_bundles:
        counts[f"watch:{rel}"] = transform_bundle_lproj(dst_watch / rel)

    # Re-sign inside-out so nested extensions keep valid ad-hoc signatures and entitlements.
    for rel in (
        "solstone-swift.app/Watch/SolstoneWatch.app/PlugIns/SolstoneWatchComplication.appex",
        "solstone-swift.app/Watch/SolstoneWatch.app",
        "solstone-swift.app/PlugIns/SolstoneNotificationService.appex",
        "solstone-swift.app/PlugIns/SolstoneLiveActivityWidget.appex",
        "solstone-swift.app/PlugIns/SolstoneShareExtension.appex",
        "solstone-swift.app/PlugIns/SolstoneSafariExtension.appex",
        "solstone-swift.app/PlugIns/solstone-broadcast.appex",
        "solstone-swift.app/PlugIns/solstone-swiftTests.xctest",
        "solstone-swift.app",
    ):
        resign_bundle(dst_ios / rel)
    for rel in (
        "SolstoneWatch.app/PlugIns/SolstoneWatchComplication.appex",
        "SolstoneWatch.app",
        "SolstoneWatchTests.xctest",
    ):
        p = dst_watch / rel
        if p.is_dir():
            resign_bundle(p)

    ios_xr = stage_root / "pseudo-ios.xctestrun"
    write_staged_xctestrun(
        src_ios_xr,
        ios_xr,
        target_name="solstone-swiftTests",
        env_updates={
            "SOLSTONE_PSEUDO_LOCALE": "1",
            "SOLSTONE_PSEUDO_LOCALE_REPORT": str(ios_report),
            "SOLSTONE_PSEUDO_LOCALE_PNG_DIR": str(ios_png_dir),
        },
    )
    watch_xr = stage_root / "pseudo-watch.xctestrun"
    write_staged_xctestrun(
        src_watch_xr,
        watch_xr,
        target_name="SolstoneWatchTests",
        env_updates={
            "SOLSTONE_PSEUDO_LOCALE": "1",
            "SOLSTONE_PSEUDO_LOCALE_REPORT": str(watch_report),
            "SOLSTONE_PSEUDO_LOCALE_PNG_DIR": str(watch_png_dir),
        },
    )
    return ios_xr, watch_xr, counts


def write_staged_xctestrun(
    src_xr: Path,
    dst_xr: Path,
    target_name: str,
    env_updates: dict[str, str],
) -> None:
    data = plistlib.loads(src_xr.read_bytes())
    matched = False
    if "TestConfigurations" in data:
        for cfg in data.get("TestConfigurations", []):
            kept = []
            for target in cfg.get("TestTargets", []):
                if target.get("BlueprintName") == target_name:
                    env = dict(target.get("TestingEnvironmentVariables", {}))
                    env.update(env_updates)
                    target["TestingEnvironmentVariables"] = env
                    kept.append(target)
                    matched = True
            cfg["TestTargets"] = kept
    elif isinstance(data.get(target_name), dict):
        target = data[target_name]
        env = dict(target.get("TestingEnvironmentVariables", {}))
        env.update(env_updates)
        target["TestingEnvironmentVariables"] = env
        matched = True
    if not matched:
        raise SystemExit(f"target {target_name} not found in {src_xr}")
    dst_xr.write_bytes(plistlib.dumps(data, fmt=plistlib.FMT_XML))


def resolve_runtime(preferred: str, platform_prefix: str) -> str:
    raw = subprocess.check_output(["xcrun", "simctl", "list", "runtimes", "-j"], text=True)
    runtimes = json.loads(raw).get("runtimes", [])
    available = [r for r in runtimes if r.get("isAvailable") and r["identifier"].startswith(platform_prefix)]
    for r in available:
        if r["identifier"] == preferred:
            return preferred
    if available:
        available.sort(key=lambda r: tuple(int(p) for p in re.findall(r"\d+", r.get("version", "0"))))
        return available[-1]["identifier"]
    raise SystemExit(f"no available simulator runtime matching {platform_prefix}")


def create_ephemeral_sim(name: str, devicetype: str, runtime: str) -> str:
    udid = subprocess.check_output(["xcrun", "simctl", "create", name, devicetype, runtime], text=True).strip()
    if not udid:
        raise SystemExit(f"failed to create simulator {name}")
    return udid


def delete_sim(udid: str) -> None:
    subprocess.run(["xcrun", "simctl", "shutdown", udid], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
    subprocess.run(["xcrun", "simctl", "delete", udid], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)


def build_products(root: Path, derived: Path) -> None:
    env_ios_runtime = os.environ.get("CI_SIM_RUNTIME", DEFAULT_IOS_RUNTIME)
    env_watch_runtime = os.environ.get("CI_WATCH_SIM_RUNTIME", DEFAULT_WATCH_RUNTIME)
    ios_ver = env_ios_runtime.rsplit("iOS-", 1)[-1].replace("-", ".")
    watch_ver = env_watch_runtime.rsplit("watchOS-", 1)[-1].replace("-", ".")

    ios_dest = f"generic/platform=iOS Simulator"
    watch_dest = f"generic/platform=watchOS Simulator"
    print(f"[pseudo-locale] build-for-testing solstone-swift ({ios_dest}; runtime hint {ios_ver})")
    subprocess.run(
        [
            "xcodebuild", "build-for-testing",
            "-project", str(root / "solstone-swift.xcodeproj"),
            "-scheme", "solstone-swift",
            "-skipMacroValidation",
            "-destination", ios_dest,
            "-derivedDataPath", str(derived),
            "COMPILATION_CACHE_ENABLE_CACHING=YES",
        ],
        cwd=root,
        check=True,
    )
    print(f"[pseudo-locale] build-for-testing SolstoneWatch ({watch_dest}; runtime hint {watch_ver})")
    subprocess.run(
        [
            "xcodebuild", "build-for-testing",
            "-project", str(root / "solstone-swift.xcodeproj"),
            "-scheme", "SolstoneWatch",
            "-skipMacroValidation",
            "-destination", watch_dest,
            "-derivedDataPath", str(derived),
            "COMPILATION_CACHE_ENABLE_CACHING=YES",
        ],
        cwd=root,
        check=True,
    )


def evaluate_report(
    label: str,
    report_path: Path,
    required_scenarios: frozenset[str],
    min_entries: int,
    min_renders: int,
) -> dict[str, object]:
    if not report_path.is_file():
        return {
            "label": label,
            "missing_report": True,
            "entries": 0,
            "scenarios": 0,
            "renders": 0,
            "missing_scenarios": sorted(required_scenarios),
            "failed_canaries": [],
            "violations": [],
        }
    report = json.loads(report_path.read_text(encoding="utf-8"))
    entries = report.get("entries", [])
    scenarios = set(report.get("scenarios", []))
    renders = report.get("renders", [])
    canaries = report.get("canaries", {})

    failed_canaries = sorted(k for k, ok in canaries.items() if not ok)
    missing_scenarios = sorted(required_scenarios - scenarios)
    violations: list[dict[str, object]] = []
    for entry in entries:
        scope = entry.get("scope", "ui")
        text = entry.get("text", "")
        hits = find_unbracketed_hits(text, scope=scope)
        if hits:
            violations.append({
                "id": entry.get("id", "?"),
                "scope": scope,
                "hits": hits,
                "text": text,
            })

    return {
        "label": label,
        "missing_report": False,
        "entries": len(entries),
        "scenarios": len(scenarios),
        "renders": len(renders),
        "render_files": renders,
        "min_entries": min_entries,
        "min_renders": min_renders,
        "failed_canaries": failed_canaries,
        "missing_scenarios": missing_scenarios,
        "violations": violations,
        "canaries": canaries,
    }


def self_test() -> int:
    sample = pseudo_localize_template("no answer: %1$@")
    assert sample == "⟦nóó áánswéér:⟧ %1$@", f"unexpected: {sample!r}"
    assert find_unbracketed_hits(sample.replace("%1$@", "execution")) == ["execution"]
    assert find_unbracketed_hits(sample.replace("%1$@", "⟦rééáásóón⟧")) == []

    shortcut = pseudo_localize_template("start audio in ${applicationName}")
    assert shortcut == "⟦stáárt ááúúdííóó íín⟧ ${applicationName}", shortcut
    assert find_unbracketed_hits(shortcut, scope="shortcut_template") == []

    brand = pseudo_localize_template("the solstone app by sol pbc")
    assert "solstone" in brand and "sol pbc" in brand and brand.startswith("⟦") and brand.endswith("⟧"), brand

    isolate = pseudo_localize_template("\u2068%2$@\u2069 item is ready.")
    assert isolate == "\u2068%2$@\u2069 ⟦íítéém íís rééáády.⟧", repr(isolate)

    assert find_unbracketed_hits("status") == ["status"]
    assert find_unbracketed_hits("unavailable") == ["unavailable"]
    assert find_unbracketed_hits("running") == ["running"]
    assert find_unbracketed_hits("HTTP 500") == ["HTTP"]
    assert find_unbracketed_hits("Safari") == ["Safari"]
    assert find_unbracketed_hits("⟦chóóséé⟧ Google Takeout ⟦óór⟧ FxVault") == []
    assert find_unbracketed_hits("⟦únclosed") == ["<unbalanced-brackets>"]
    sd_sample = transform_stringsdict_node({
        "NSStringLocalizedFormatKey": "waiting: %#@quantity@",
        "quantity": {"one": "%lld item", "other": "%lld items"},
    })
    assert sd_sample["NSStringLocalizedFormatKey"] == "⟦wááíítííng:⟧ %#@quantity@", sd_sample

    # Check committed catalog resources without modifying any byte on disk.
    before = snapshot_byte_locks(ROOT)
    plain_count = 0
    plural_count = 0
    xc_paths = [
        ROOT / "Localization/Localizable.xcstrings",
        ROOT / "Localization/AppShortcuts.xcstrings",
        ROOT / "Sources/Push/PushMessages.xcstrings",
        *sorted((ROOT / "Localization/Metadata").glob("*/InfoPlist.xcstrings")),
    ]
    for xc_path in xc_paths:
        if not xc_path.is_file():
            continue
        loc = json.loads(xc_path.read_text(encoding="utf-8"))
        for key, entry in loc.get("strings", {}).items():
            en = entry.get("localizations", {}).get("en-US", {})
            val = en.get("stringUnit", {}).get("value")
            if isinstance(val, str):
                _ = pseudo_localize_template(val)
                plain_count += 1
            for sub in en.get("substitutions", {}).values():
                for var in sub.get("variations", {}).get("plural", {}).values():
                    pval = var.get("stringUnit", {}).get("value")
                    if isinstance(pval, str):
                        _ = pseudo_localize_template(pval)
                        plural_count += 1

    ps_failures = check_protected_slots(ROOT)
    assert not ps_failures, "protected slot failures:\n" + "\n".join(ps_failures)

    after = snapshot_byte_locks(ROOT)
    assert before == after, "byte-lock mismatch during self-test"
    print(
        f"pseudo-locale self-test ok: plain={plain_count} plural={plural_count} "
        f"protected_slots=ok byte_locked={len(before)}"
    )
    return 0


def run_check(args: argparse.Namespace) -> int:
    derived = Path(args.derived).resolve()
    locks_before = snapshot_byte_locks(ROOT)
    ps_failures = check_protected_slots(ROOT)
    if ps_failures:
        print("protected_slots failures:", file=sys.stderr)
        for line in ps_failures:
            print(f"  {line}", file=sys.stderr)
        if args.strict:
            return 1

    if not args.skip_build:
        build_products(ROOT, derived)

    stage_root = Path(tempfile.mkdtemp(prefix="solstone-swift-pseudo-"))
    png_root = Path(args.render_dir).resolve() if args.render_dir else stage_root / "pngs"
    ios_png_dir = png_root / "ios"
    watch_png_dir = png_root / "watch"
    ios_png_dir.mkdir(parents=True, exist_ok=True)
    watch_png_dir.mkdir(parents=True, exist_ok=True)

    ios_report = stage_root / "ios-report.json"
    watch_report = stage_root / "watch-report.json"
    created_sims: list[str] = []

    def cleanup_sims() -> None:
        while created_sims:
            delete_sim(created_sims.pop())

    def handle_signal(signum: int, _frame: object) -> None:
        cleanup_sims()
        raise SystemExit(128 + signum)

    prev_sigterm = signal.signal(signal.SIGTERM, handle_signal)
    prev_sigint = signal.signal(signal.SIGINT, handle_signal)

    try:
        ios_xr, watch_xr, bundle_counts = stage_products(
            derived=derived,
            stage_root=stage_root,
            ios_report=ios_report,
            ios_png_dir=ios_png_dir,
            watch_report=watch_report,
            watch_png_dir=watch_png_dir,
        )

        token = f"{os.getpid()}-{random.randint(1000, 9999)}"
        ios_runtime = resolve_runtime(os.environ.get("CI_SIM_RUNTIME", DEFAULT_IOS_RUNTIME), "com.apple.CoreSimulator.SimRuntime.iOS-")
        watch_runtime = resolve_runtime(os.environ.get("CI_WATCH_SIM_RUNTIME", DEFAULT_WATCH_RUNTIME), "com.apple.CoreSimulator.SimRuntime.watchOS-")
        ios_devicetype = os.environ.get("CI_SIM_DEVICETYPE", DEFAULT_IOS_DEVICETYPE)
        watch_devicetype = os.environ.get("CI_WATCH_SIM_DEVICETYPE", DEFAULT_WATCH_DEVICETYPE)

        ios_udid = create_ephemeral_sim(f"solstone-pseudo-ios-{token}", ios_devicetype, ios_runtime)
        created_sims.append(ios_udid)
        print(f"[pseudo-locale] running PseudoLocaleTests on ephemeral iOS sim {ios_udid} ({ios_runtime})")
        ios_res = subprocess.run(
            [
                "xcodebuild", "test-without-building",
                "-xctestrun", str(ios_xr),
                "-destination", f"platform=iOS Simulator,id={ios_udid}",
                "-only-testing:solstone-swiftTests/PseudoLocaleTests",
                "-resultBundlePath", str(stage_root / "ios.xcresult"),
            ],
            cwd=ROOT,
            check=False,
        )

        watch_udid = create_ephemeral_sim(f"solstone-pseudo-watch-{token}", watch_devicetype, watch_runtime)
        created_sims.append(watch_udid)
        print(f"[pseudo-locale] running WatchPseudoLocaleTests on ephemeral watchOS sim {watch_udid} ({watch_runtime})")
        watch_res = subprocess.run(
            [
                "xcodebuild", "test-without-building",
                "-xctestrun", str(watch_xr),
                "-destination", f"platform=watchOS Simulator,id={watch_udid}",
                "-only-testing:SolstoneWatchTests/WatchPseudoLocaleTests",
                "-resultBundlePath", str(stage_root / "watch.xcresult"),
            ],
            cwd=ROOT,
            check=False,
        )

        ios_eval = evaluate_report("ios", ios_report, REQUIRED_IOS_SCENARIOS, MIN_IOS_ENTRIES, MIN_IOS_RENDERS)
        watch_eval = evaluate_report("watch", watch_report, REQUIRED_WATCH_SCENARIOS, MIN_WATCH_ENTRIES, MIN_WATCH_RENDERS)

        locks_after = snapshot_byte_locks(ROOT)
        byte_lock_drift = sorted(
            k for k in set(locks_before) | set(locks_after)
            if locks_before.get(k) != locks_after.get(k)
        )

        summary = {
            "bundles": bundle_counts,
            "byte_lock_files": len(locks_before),
            "byte_lock_drift": byte_lock_drift,
            "protected_slot_failures": ps_failures,
            "ios_test_exit": ios_res.returncode,
            "watch_test_exit": watch_res.returncode,
            "ios": ios_eval,
            "watch": watch_eval,
            "png_dir": str(png_root),
        }

        if args.report:
            Path(args.report).write_text(json.dumps(summary, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        if args.json_out:
            Path(args.json_out).write_text(json.dumps(summary, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

        for ev in (ios_eval, watch_eval):
            print(
                f"pseudo-locale [{ev['label']}]: missing_report={ev['missing_report']} "
                f"entries={ev['entries']} scenarios={ev['scenarios']} renders={ev['renders']} "
                f"failed_canaries={len(ev['failed_canaries'])} "
                f"missing_scenarios={len(ev['missing_scenarios'])} "
                f"violations={len(ev['violations'])}"
            )
            if ev["failed_canaries"]:
                print(f"  failed canaries: {', '.join(ev['failed_canaries'])}", file=sys.stderr)
            if ev["missing_scenarios"]:
                print(f"  missing scenarios: {', '.join(ev['missing_scenarios'])}", file=sys.stderr)
            for v in ev["violations"][:80]:
                print(f"  UNBRACKETED [{ev['label']}/{v['scope']}] {v['id']}: {v['hits']} -> {v['text']!r}", file=sys.stderr)

        print(f"pseudo-locale byte_lock: files={len(locks_before)} drift={len(byte_lock_drift)}")
        if byte_lock_drift:
            print("  BYTE LOCK DRIFT: " + ", ".join(byte_lock_drift), file=sys.stderr)
        print(f"renders: {png_root}")

        failed = (
            ios_res.returncode != 0
            or watch_res.returncode != 0
            or bool(byte_lock_drift)
            or ios_eval["missing_report"]
            or watch_eval["missing_report"]
            or bool(ios_eval["failed_canaries"])
            or bool(watch_eval["failed_canaries"])
            or bool(ios_eval["missing_scenarios"])
            or bool(watch_eval["missing_scenarios"])
            or ios_eval["entries"] < MIN_IOS_ENTRIES
            or ios_eval["renders"] < MIN_IOS_RENDERS
            or watch_eval["entries"] < MIN_WATCH_ENTRIES
            or watch_eval["renders"] < MIN_WATCH_RENDERS
            or (
                args.strict
                and (bool(ios_eval["violations"]) or bool(watch_eval["violations"]) or bool(ps_failures))
            )
        )
        return 1 if failed else 0
    finally:
        cleanup_sims()
        signal.signal(signal.SIGTERM, prev_sigterm)
        signal.signal(signal.SIGINT, prev_sigint)
        if not args.keep_stage:
            if args.render_dir:
                for child in stage_root.iterdir():
                    if child.exists():
                        if child.is_dir():
                            shutil.rmtree(child, ignore_errors=True)
                        else:
                            child.unlink(missing_ok=True)
                shutil.rmtree(stage_root, ignore_errors=True)
            else:
                shutil.rmtree(stage_root, ignore_errors=True)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--strict", action="store_true", help="Fail on any unallowlisted unbracketed run or protected-slot mutation.")
    parser.add_argument("--skip-build", action="store_true", help="Reuse already-built test products in --derived.")
    parser.add_argument("--derived", default=str(ROOT / "DerivedData"), help="Path to DerivedData directory.")
    parser.add_argument("--render-dir", help="Directory to retain rendered en-XA PNG screenshots.")
    parser.add_argument("--report", help="Path to write combined pseudo-locale report JSON.")
    parser.add_argument("--json-out", help="Path to write summary JSON.")
    parser.add_argument("--keep-stage", action="store_true", help="Keep staged simulator bundle directory.")
    parser.add_argument("--self-test", action="store_true", help="Run offline Python self-test over committed en-US catalog.")
    args = parser.parse_args()
    if args.self_test:
        return self_test()
    return run_check(args)


if __name__ == "__main__":
    raise SystemExit(main())
