#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 sol pbc

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

TARGETS=(
  Sources/Onboarding
  Sources/Home
  Sources/Location
  Sources/Calendar
)

# Only exit 1 means no matches. Check the search before consuming its output.
buttons="$(rg -n '\bButton\b\s*\{' "${TARGETS[@]}")" || [[ $? == 1 ]]
status=0
while IFS=: read -r file line _; do
  [[ -n "$file" ]] || continue
  end=$(( line + 60 ))
  block="$(sed -n "${line},${end}p" "$file")"
  [[ "$block" == *'Image(systemName:'* ]] || continue
  if ! grep -Eq 'frame\(minWidth: 44, minHeight: 44(, [^)]*)?\)|frame\(maxWidth: \.infinity, minHeight: 44(, [^)]*)?\)|frame\(width: 56, height: 56\)|controlSize\(\.large\)' <<<"$block"; then
    echo "tap target sizing missing for icon-only control near ${file}:${line}"
    status=1
  fi
done <<<"$buttons"

colors="$(rg -n 'Color\((red:|white:|hue:)|Color\(hex:|UIColor\((red:|white:|hue:)' "${TARGETS[@]}")" || [[ $? == 1 ]]
if [[ -n "$colors" ]]; then
  echo "raw color literals found in Wave 5 UI files:"
  echo "$colors"
  exit 1
fi

if [ "$status" -ne 0 ]; then
  exit "$status"
fi

echo "tap target and color assertion passed"
