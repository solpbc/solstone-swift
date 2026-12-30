#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-only
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.cargo/bin:$PATH"
shasum -a 256 -c vendor/solstone-folder-eligibility.sha256
cmp Rust/include/folder.h vendor/solstone-folder-eligibility/ffi/folder.h
shasum -a 256 -c vendor/solstone-core-garmin-glow.sha256
shasum -a 256 -c vendor/solstone-core-ogg-opus.sha256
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
WATCH_NIGHTLY_TOOLCHAIN="nightly-2026-11-15"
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
    sources = [Path(name) for name in ("Cargo.lock", "Cargo.toml", "rust-toolchain.toml", "watch-smile/Cargo.toml")]
    sources += sorted(Path("src").rglob("*.rs"))
    sources += sorted(Path("include").glob("*.h"))
    sources += sorted(Path("watch-smile/src").rglob("*.rs"))
    sources += sorted(Path("watch-smile/include").glob("*"))
    sources += sorted(Path("../vendor").glob("solstone-*.sha256"))
    for path in sources:
        key.update(str(path).encode() + b"\0" + hashlib.sha256(path.read_bytes()).digest())
    stamp = cache / "mobile.inputs"
    if not stamp.exists() or stamp.read_text() != key.hexdigest():
        # Keep registry dependencies. Invalidate local crates in both profiles.
        # Include each Cargo.toml path dependency and workspace member here.
        clean = ["cargo", "clean", "--locked", "-p", "solstone-mobile",
                 "-p", "solstone-watch-smile",
                 "-p", "solstone-import-transfer", "-p", "solstone-core-structured-exports",
                 "-p", "solstone-core-garmin-glow", "-p", "solstone-core-ogg-opus",
                 "-p", "solstone-notice-presentation"]
        targets = set(re.findall(r'"([^"]+)"',
                                 re.search(r"targets\s*=\s*\[([^]]+)\]", Path("rust-toolchain.toml").read_text()).group(1)))
        targets.update({"arm64_32-apple-watchos", "x86_64-apple-watchos-sim"})
        for target in sorted(targets):
            clean.extend(["--target", target])
        subprocess.run(clean, check=True)
        subprocess.run(clean + ["--release"], check=True)
        stamp.write_text(key.hexdigest())
PYTHON
export IPHONEOS_DEPLOYMENT_TARGET=26.0
export WATCHOS_DEPLOYMENT_TARGET=26.0
if [[ ${1:-} == test ]]; then
    cargo fmt --all --check
    cargo clippy --workspace --locked --all-targets -- -D warnings
    cargo test --workspace --locked
    cargo test --locked -p solstone-notice-presentation
    exit
fi

archive_ios() {
    SDKROOT="$(xcrun --sdk "$1" --show-sdk-path)" cargo build --locked --release -p solstone-mobile --target "$2"
}
archive_ios iphoneos aarch64-apple-ios
archive_ios iphonesimulator aarch64-apple-ios-sim
archive_ios iphonesimulator x86_64-apple-ios
device="$CARGO_TARGET_DIR/aarch64-apple-ios/release/libsolstone_mobile.a"
arm="$CARGO_TARGET_DIR/aarch64-apple-ios-sim/release/libsolstone_mobile.a"
intel="$CARGO_TARGET_DIR/x86_64-apple-ios/release/libsolstone_mobile.a"
out="$PWD/build/SolstoneRust.xcframework"
shasum -a 256 "$device" "$arm" "$intel" include/* > build/inputs
if [[ ! -f "$out/Info.plist" ]] || ! cmp -s build/inputs build/packaged; then
    tmp=$(mktemp -d "$PWD/build/package.XXXXXX")
    xcrun lipo -create "$arm" "$intel" -output "$tmp/libsolstone_mobile.a"
    xcrun xcodebuild -create-xcframework \
        -library "$device" -headers "$PWD/include" \
        -library "$tmp/libsolstone_mobile.a" -headers "$PWD/include" \
        -output "$tmp/SolstoneRust.xcframework"
    rm -rf "$out"
    mv "$tmp/SolstoneRust.xcframework" "$out"
    rm -rf "$tmp"
    mv build/inputs build/packaged
fi

archive_watch_stable() {
    SDKROOT="$(xcrun --sdk "$1" --show-sdk-path)" cargo build --locked --release -p solstone-watch-smile --target "$2"
}
archive_watch_nightly() {
    SDKROOT="$(xcrun --sdk "$1" --show-sdk-path)" cargo "+$WATCH_NIGHTLY_TOOLCHAIN" build -Zbuild-std=std,panic_abort --locked --release -p solstone-watch-smile --target "$2"
}
archive_watch_stable watchos aarch64-apple-watchos
archive_watch_nightly watchos arm64_32-apple-watchos
archive_watch_stable watchsimulator aarch64-apple-watchos-sim
archive_watch_nightly watchsimulator x86_64-apple-watchos-sim
watch_arm64="$CARGO_TARGET_DIR/aarch64-apple-watchos/release/libsolstone_watch_smile.a"
watch_arm64_32="$CARGO_TARGET_DIR/arm64_32-apple-watchos/release/libsolstone_watch_smile.a"
watch_sim_arm64="$CARGO_TARGET_DIR/aarch64-apple-watchos-sim/release/libsolstone_watch_smile.a"
watch_sim_x86_64="$CARGO_TARGET_DIR/x86_64-apple-watchos-sim/release/libsolstone_watch_smile.a"
smile_out="$PWD/build/SmileCore.xcframework"
shasum -a 256 "$watch_arm64" "$watch_arm64_32" "$watch_sim_arm64" "$watch_sim_x86_64" watch-smile/include/* > build/smile-inputs
if [[ ! -f "$smile_out/Info.plist" ]] || ! cmp -s build/smile-inputs build/smile-packaged; then
    tmp=$(mktemp -d "$PWD/build/smile-package.XXXXXX")
    mkdir -p "$tmp/watchos" "$tmp/watchsimulator"
    xcrun lipo -create "$watch_arm64" "$watch_arm64_32" -output "$tmp/watchos/libsolstone_watch_smile.a"
    xcrun lipo -create "$watch_sim_arm64" "$watch_sim_x86_64" -output "$tmp/watchsimulator/libsolstone_watch_smile.a"
    xcrun xcodebuild -create-xcframework \
        -library "$tmp/watchos/libsolstone_watch_smile.a" -headers "$PWD/watch-smile/include" \
        -library "$tmp/watchsimulator/libsolstone_watch_smile.a" -headers "$PWD/watch-smile/include" \
        -output "$tmp/SmileCore.xcframework"
    rm -rf "$smile_out"
    mv "$tmp/SmileCore.xcframework" "$smile_out"
    rm -rf "$tmp"
    mv build/smile-inputs build/smile-packaged
fi

# Fail-closed verification: every individual watchOS/simulator slice carries expected arch and all 12 SMILe FFI symbols.
watchos_lib="$smile_out/watchos-arm64_arm64_32/libsolstone_watch_smile.a"
watchsim_lib="$smile_out/watchos-arm64_x86_64-simulator/libsolstone_watch_smile.a"
for slice_spec in "$watchos_lib:arm64:arm64_32" "$watchsim_lib:arm64:x86_64"; do
    IFS=: read -r lib arch_a arch_b <<< "$slice_spec"
    test -f "$lib" || { echo "SmileCore missing archive: $lib" >&2; exit 1; }
    archs="$(xcrun lipo -archs "$lib")"
    [[ " $archs " == *" $arch_a "* && " $archs " == *" $arch_b "* ]] || {
        echo "SmileCore archive $lib expected $arch_a + $arch_b; got: $archs" >&2
        exit 1
    }
    for arch in "$arch_a" "$arch_b"; do
        syms="$(nm -arch "$arch" -gU --no-llvm-bc "$lib")"
        for sym in smile_open smile_open_with smile_info smile_error smile_close smile_reset smile_span smile_text smile_set_text smile_pixels smile_queue smile_draw; do
            grep -Eq "(^|[[:space:]])_${sym}(\$|[[:space:]])" <<< "$syms" || {
                echo "SmileCore archive $lib ($arch) missing exported symbol _${sym}" >&2
                exit 1
            }
        done
    done
done
