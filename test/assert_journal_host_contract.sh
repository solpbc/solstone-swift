#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 sol pbc
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

download="$(mktemp /var/tmp/solstone-journal-host-contract.XXXXXX)"
trap 'rm -f "$download"' EXIT

# Keep the required set explicit so a missing file and pin cannot pass together.
for name in host export-host tile-host import-host continuity-host back-host auth-host; do
  file="$name-contract.json"
  pin="Sources/Portal/$name-contract.provenance.txt"
  commit="$(awk '$1 == "commit:" { print $2 }' "$pin")"
  expected="$(awk '$1 == "sha256:" { print $2 }' "$pin")"
  path="contracts/journal-web-host/$file"
  if ! [[ "$commit" =~ ^[0-9a-f]{40}$ && "$expected" =~ ^[0-9a-f]{64}$ ]] ||
     ! grep -Fxq "repository: solpbc/solstone-journal" "$pin" ||
     ! grep -Fxq "path: $path" "$pin"; then
    echo "invalid contract pin: $pin" >&2
    exit 1
  fi
  echo "checking $file at $commit"
  curl --fail --location --silent --show-error --max-time 30 \
    "https://raw.githubusercontent.com/solpbc/solstone-journal/$commit/$path" --output "$download"
  actual="$(shasum -a 256 "$download")"
  if [[ "${actual%% *}" != "$expected" ]]; then
    echo "$file: expected $expected, got ${actual%% *}" >&2
    exit 1
  fi
  if ! cmp -s "$download" "Sources/Portal/$file"; then
    echo "$file: packaged bytes differ from pinned source" >&2
    exit 1
  fi
done

echo "journal host contract assertion passed"
