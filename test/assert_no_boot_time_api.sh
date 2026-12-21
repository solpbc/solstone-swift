#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 sol pbc
set -euo pipefail

# The app and everything it links carry no boot-time API. Apple lists
# `systemUptime` and `mach_absolute_time()` as required-reason APIs
# (NSPrivacyAccessedAPICategorySystemBootTime); no privacy manifest here
# declares that category, and the choice is to keep it that way rather than
# declare it. Elapsed time uses Date(); expiries are enforced by the peer that
# issued them. This scans the app's shipped Swift/Rust sources, resolved SwiftPM
# checkouts, the static Rust archives inside SolstoneRust.xcframework, AND the
# built app executable (`nm -u` for `_mach_absolute_time` and `otool`
# `__objc_methname` for `systemUptime`). Run after a build that used
# -derivedDataPath "$DERIVED".

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"; cd "$ROOT_DIR"

DERIVED="${DERIVED:-DerivedData}"
checkouts="${DERIVED}/SourcePackages/checkouts"
pattern='systemUptime|mach_absolute_time'

# Fail closed: a missing checkout directory would otherwise read as "clean".
if [ ! -d "${checkouts}/solstone-photos-swift/Sources" ]; then
  echo "boot-time API assertion failed: resolved packages not found at ${checkouts}" >&2
  exit 1
fi

app_sources=()
while IFS= read -r path; do
  app_sources+=("$path")
done < <(git ls-files '*.swift' ':!Tests/' ':!UITests/' ':!WatchTests/')
if [ "${#app_sources[@]}" -eq 0 ]; then
  echo "boot-time API assertion failed: no app sources found" >&2
  exit 1
fi

rust_scan_dirs=()
for dir in Rust/src Rust/watch-smile Rust/Sources/SolstoneSmile vendor; do
  if [ -d "$dir" ]; then
    rust_scan_dirs+=("$dir")
  fi
done

# Only ripgrep exit 1 means "no match". Anything >=2 is an error and fails closed.
status=0
rg -n -e "$pattern" \
  -g '*.swift' -g '*.rs' -g '*.h' -g '*.c' -g '*.cc' -g '*.cpp' -g '*.m' -g '*.mm' \
  "${app_sources[@]}" "$checkouts" "${rust_scan_dirs[@]}" || status=$?
case "$status" in
  0)
    echo "boot-time API assertion failed: the lines above use a SystemBootTime required-reason API; use Date() instead"
    exit 1
    ;;
  1) ;;
  *)
    echo "boot-time API assertion failed: rg error (exit ${status})" >&2
    exit 1
    ;;
esac

# Linked Rust static archives (both iOS and watchOS device + simulator slices must be present and clean).
rust_archives=(
  "Rust/build/SolstoneRust.xcframework/ios-arm64/libsolstone_mobile.a"
  "Rust/build/SolstoneRust.xcframework/ios-arm64_x86_64-simulator/libsolstone_mobile.a"
  "Rust/build/SmileCore.xcframework/watchos-arm64_arm64_32/libsolstone_watch_smile.a"
  "Rust/build/SmileCore.xcframework/watchos-arm64_x86_64-simulator/libsolstone_watch_smile.a"
)
rust_archive_count=0
for archive in "${rust_archives[@]}"; do
  if [ ! -f "$archive" ]; then
    echo "boot-time API assertion failed: missing Rust archive ${archive}" >&2
    exit 1
  fi
  rust_archive_count=$((rust_archive_count + 1))
  archive_syms="$(nm -u --no-llvm-bc "$archive")"
  if grep -Eq '(^|[[:space:]])_mach_absolute_time($|[[:space:]])' <<< "$archive_syms"; then
    echo "boot-time API assertion failed: ${archive} imports _mach_absolute_time" >&2
    exit 1
  fi
done
if [ "$rust_archive_count" -ne 4 ]; then
  echo "boot-time API assertion failed: expected 4 Rust archives, checked ${rust_archive_count}" >&2
  exit 1
fi

# Built app and watch binaries under DERIVED (fail closed if either family is absent).
scan_macho_binary() {
  local bin="$1"
  local bin_syms
  bin_syms="$(nm -u --no-llvm-bc "$bin")"
  if grep -Eq '(^|[[:space:]])_mach_absolute_time($|[[:space:]])' <<< "$bin_syms"; then
    echo "boot-time API assertion failed: ${bin} imports _mach_absolute_time" >&2
    exit 1
  fi
  local bin_methnames
  bin_methnames="$(otool -v -s __TEXT __objc_methname "$bin")"
  if grep -Eq '(^|[[:space:]])systemUptime($|[[:space:]])' <<< "$bin_methnames"; then
    echo "boot-time API assertion failed: ${bin} references ObjC selector systemUptime" >&2
    exit 1
  fi
}

app_binary_count=0
while IFS= read -r app_bin; do
  [ -f "$app_bin" ] || continue
  app_binary_count=$((app_binary_count + 1))
  scan_macho_binary "$app_bin"
done < <(find "${DERIVED}/Build/Products" -maxdepth 3 -path '*.app/solstone-swift' -type f 2>/dev/null | LC_ALL=C sort)

if [ "$app_binary_count" -lt 1 ]; then
  echo "boot-time API assertion failed: no built solstone-swift app binary found under ${DERIVED}/Build/Products" >&2
  exit 1
fi

watch_binary_count=0
while IFS= read -r watch_bin; do
  [ -f "$watch_bin" ] || continue
  watch_binary_count=$((watch_binary_count + 1))
  scan_macho_binary "$watch_bin"
done < <(find "${DERIVED}/Build/Products" -maxdepth 5 -path '*/SolstoneWatch.app/SolstoneWatch' -type f 2>/dev/null | LC_ALL=C sort)

if [ "$watch_binary_count" -lt 1 ]; then
  echo "boot-time API assertion failed: no built SolstoneWatch app binary found under ${DERIVED}/Build/Products" >&2
  exit 1
fi

echo "boot-time API assertion passed (${#app_sources[@]} app sources, $(ls "$checkouts" | wc -l | tr -d ' ') package checkouts, ${rust_archive_count} Rust archives, ${app_binary_count} app binaries, ${watch_binary_count} watch binaries)"
