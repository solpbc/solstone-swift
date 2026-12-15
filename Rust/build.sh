#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-only
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.cargo/bin:$PATH"
shasum -a 256 -c vendor/solstone-folder-eligibility.sha256
cmp Rust/include/folder.h vendor/solstone-folder-eligibility/ffi/folder.h
shasum -a 256 -c vendor/solstone-core-structured-exports.sha256
shasum -a 256 -c vendor/solstone-import-transfer.sha256
shasum -a 256 -c vendor/solstone-notice-presentation.sha256
cd Rust
lock=$(shasum -a 256 Cargo.lock)
grep -Fqx "Cargo.lock SHA-256 ${lock%% *}" notices/RustNotices.txt || {
    echo "Refresh Rust notices after changing Cargo.lock" >&2
    exit 1
}
export CARGO_TARGET_DIR="$PWD/build/cargo"
# A sync can replace sources with older files. Check their contents before
# Cargo uses timestamps, even when host tests and packaging start together.
python3 - <<'PYTHON'
import fcntl
import hashlib
import os
from pathlib import Path
import re
import subprocess

cache = Path(os.environ["CARGO_TARGET_DIR"])
cache.mkdir(parents=True, exist_ok=True)
with (cache / "mobile.lock").open("a") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    key = hashlib.sha256()
    sources = [Path(name) for name in ("Cargo.lock", "Cargo.toml", "rust-toolchain.toml")]
    sources += sorted(Path("src").rglob("*.rs"))
    sources += sorted(Path("include").glob("*.h"))
    sources += sorted(Path("../vendor").glob("solstone-*.sha256"))
    for path in sources:
        key.update(str(path).encode() + b"\0" + hashlib.sha256(path.read_bytes()).digest())
    stamp = cache / "mobile.inputs"
    if not stamp.exists() or stamp.read_text() != key.hexdigest():
        # Keep registry dependencies. Invalidate local crates in both profiles.
        # Include each Cargo.toml path dependency here. Inline modules build with solstone-mobile.
        clean = ["cargo", "clean", "--locked", "-p", "solstone-mobile",
                 "-p", "solstone-import-transfer", "-p", "solstone-core-structured-exports",
                 "-p", "solstone-notice-presentation"]
        targets = re.search(r"targets\s*=\s*\[([^]]+)\]", Path("rust-toolchain.toml").read_text())
        for target in re.findall(r'"([^"]+)"', targets.group(1)):
            clean.extend(["--target", target])
        subprocess.run(clean, check=True)
        subprocess.run(clean + ["--release"], check=True)
        stamp.write_text(key.hexdigest())
PYTHON
export IPHONEOS_DEPLOYMENT_TARGET=26.0
if [[ ${1:-} == test ]]; then
    cargo fmt --check
    cargo clippy --locked --all-targets -- -D warnings
    cargo test --locked
    cargo test --locked -p solstone-notice-presentation
    exit
fi
archive() {
    SDKROOT="$(xcrun --sdk "$1" --show-sdk-path)" cargo build --locked --release --target "$2"
}
archive iphoneos aarch64-apple-ios
archive iphonesimulator aarch64-apple-ios-sim
archive iphonesimulator x86_64-apple-ios
device="$CARGO_TARGET_DIR/aarch64-apple-ios/release/libsolstone_mobile.a"
arm="$CARGO_TARGET_DIR/aarch64-apple-ios-sim/release/libsolstone_mobile.a"
intel="$CARGO_TARGET_DIR/x86_64-apple-ios/release/libsolstone_mobile.a"
out="$PWD/build/SolstoneRust.xcframework"
shasum -a 256 "$device" "$arm" "$intel" include/* > build/inputs
if [[ -f "$out/Info.plist" ]] && cmp -s build/inputs build/packaged; then exit 0; fi
tmp=$(mktemp -d "$PWD/build/package.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
xcrun lipo -create "$arm" "$intel" -output "$tmp/libsolstone_mobile.a"
xcrun xcodebuild -create-xcframework \
    -library "$device" -headers "$PWD/include" \
    -library "$tmp/libsolstone_mobile.a" -headers "$PWD/include" \
    -output "$tmp/SolstoneRust.xcframework"
rm -rf "$out"
mv "$tmp/SolstoneRust.xcframework" "$out"
mv build/inputs build/packaged
