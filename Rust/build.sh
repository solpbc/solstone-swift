#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-only
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.cargo/bin:$PATH"
shasum -a 256 -c vendor/solstone-core-structured-exports.sha256
shasum -a 256 -c vendor/solstone-import-transfer.sha256
cd Rust
lock=$(shasum -a 256 Cargo.lock)
grep -Fqx "Cargo.lock SHA-256 ${lock%% *}" notices/RustNotices.txt || {
    echo "Refresh Rust notices after changing Cargo.lock" >&2
    exit 1
}
export CARGO_TARGET_DIR="$PWD/build/cargo"
export IPHONEOS_DEPLOYMENT_TARGET=26.0
if [[ ${1:-} == test ]]; then
    cargo fmt --check
    cargo clippy --locked --all-targets -- -D warnings
    cargo test --locked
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
