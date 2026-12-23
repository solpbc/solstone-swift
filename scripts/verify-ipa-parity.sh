#!/usr/bin/env bash
# Prove that the device-signed IPA and the App Store IPA carry the same compiled
# binary.
#
# Both are exported from one .xcarchive: the App Store export is what ships, the
# device export is what a hardware gate can actually install. Signing differs by
# construction (Apple Distribution vs Apple Development), so the comparison strips
# signatures before hashing. If these hashes diverge, a device run is no longer
# evidence about the shipping bytes and the gate is worthless -- so this check is
# a hard failure, not a warning.
set -euo pipefail

single_ipa() {
  # $1 = export dir. Echoes its one .ipa. The exported file name follows the built
  # CFBundleName (solstone.ipa since 566af05), so the default is not a fixed name.
  local ipas=("$1"/*.ipa)
  if [ "${#ipas[@]}" -ne 1 ] || [ ! -f "${ipas[0]}" ]; then
    echo "error: expected exactly one .ipa in $1" >&2
    exit 1
  fi
  printf '%s\n' "${ipas[0]}"
}

if [ $# -ge 1 ]; then APPSTORE_IPA="$1"; else APPSTORE_IPA="$(single_ipa build/ipa-appstore)"; fi
if [ $# -ge 2 ]; then DEVICE_IPA="$2"; else DEVICE_IPA="$(single_ipa build/ipa-device)"; fi

for f in "$APPSTORE_IPA" "$DEVICE_IPA"; do
  [ -f "$f" ] || { echo "error: not found: $f" >&2; exit 1; }
done

# Read only the executable members of each local export. An archive member name
# never becomes a filesystem path: codesign works on a private, disposable copy.
exec python3 - "$APPSTORE_IPA" "$DEVICE_IPA" <<'PYTHON'
import hashlib
from pathlib import Path, PurePosixPath
import plistlib
import subprocess
import sys
import tempfile
import zipfile


def executables(archive, scratch):
    with zipfile.ZipFile(archive) as ipa:
        members = ipa.namelist()
        paths = [PurePosixPath(name) for name in members]
        apps = {p.parts[1] for p in paths if len(p.parts) >= 2
                and p.parts[0] == "Payload" and p.parts[1].endswith(".app")}
        if len(apps) != 1:
            raise ValueError(f"{archive}: expected one app in Payload, found {len(apps)}")
        app = PurePosixPath("Payload", apps.pop())
        bundles = {app}
        for path in paths:
            if app in path.parents:
                bundles.update(
                    p for p in (*path.parents, path)
                    if p.suffix in (".framework", ".appex")
                    or (p.suffix == ".app" and p.parent == app / "Watch")
                )
        hashes = {}
        for bundle in sorted(bundles):
            info = str(bundle / "Info.plist")
            if members.count(info) != 1:
                raise ValueError(f"{archive}: expected one {info}")
            executable = plistlib.loads(ipa.read(info))["CFBundleExecutable"]
            if not isinstance(executable, str) or not executable or PurePosixPath(executable).name != executable or executable == "..":
                raise ValueError(f"{info}: invalid CFBundleExecutable")
            member = bundle / executable
            if members.count(str(member)) != 1:
                raise ValueError(f"{archive}: expected one {member}")
            scratch.write_bytes(ipa.read(str(member)))
            subprocess.run(["codesign", "--remove-signature", str(scratch)], check=True)
            # Removing a signature leaves __LINKEDIT vmsize sized for the old one, and the
            # two signatures differ in size. Signing both the same ad-hoc way recomputes it.
            subprocess.run(["codesign", "--force", "--sign", "-", "--identifier", "parity", str(scratch)], check=True)
            key = str(member.relative_to(app))
            hashes[key] = hashlib.sha256(scratch.read_bytes()).hexdigest()
            print(f"{archive}: {key} {hashes[key]}")
        if "Watch/SolstoneWatch.app/SolstoneWatch" not in hashes:
            raise ValueError(f"{archive}: missing Watch/SolstoneWatch.app/SolstoneWatch")
    return hashes


with tempfile.TemporaryDirectory() as work:
    scratch = Path(work) / "executable"
    store, device = (executables(ipa, scratch) for ipa in sys.argv[1:])
    if store != device:
        changed = sorted(k for k in store.keys() | device.keys() if store.get(k) != device.get(k))
        sys.exit("IPA PARITY FAILED: " + ", ".join(changed))
print("IPA PARITY OK: app, extension and framework executables match after removing signatures.")
PYTHON
