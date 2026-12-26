#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 sol pbc
#
# Vendor the Safari build of the solstone extension, and the native-browser
# contract its native handler checks frames against, from one clean
# solstone-browser checkout. Both come from the same revision, recorded with a
# digest of the vendored trees in vendor/safari-extension.json.
# Usage: scripts/vendor_safari_extension.sh <solstone-browser checkout> | --check
set -euo pipefail
cd "$(dirname "$0")/.."

digest() (
  cd "$1" || exit 1
  find . -type f | LC_ALL=C sort | while IFS= read -r f; do
    hash="$(shasum -a 256 "$f")" || exit 1
    printf '%s  %s\n' "${hash%% *}" "$f"
  done | shasum -a 256 | cut -d' ' -f1
)

check_digest() {
  local expected actual
  expected="$(node -p 'require("./vendor/safari-extension.json")[process.argv[1]]' "$2")"
  actual="$(digest "$1")"
  if [ "$actual" != "$expected" ]; then
    echo "$1 digest mismatch: expected $expected, got $actual" >&2
    exit 1
  fi
}

if [ "${1:-}" = --check ]; then
  for file in vendor/safari-extension.json vendor/safari-extension/manifest.json; do
    if [ ! -f "$file" ]; then
      echo "missing $file" >&2
      exit 1
    fi
  done
  check_digest vendor/safari-extension tree_sha256
  if [ ! -d vendor/browser-contract ]; then
    echo "missing vendor/browser-contract" >&2
    exit 1
  fi
  check_digest vendor/browser-contract contract_sha256
  echo "Safari vendor digests match"
  exit 0
fi

SRC="$(cd "${1:?solstone-browser checkout}" && pwd)"
if [ -n "$(git -C "$SRC" status --porcelain --untracked-files=no)" ]; then
  echo "solstone-browser checkout has uncommitted changes" >&2
  exit 1
fi
REV="$(git -C "$SRC" rev-parse HEAD)"
(cd "$SRC" && node scripts/build.mjs >/dev/null)
VERSION="$(node -p "JSON.parse(require('fs').readFileSync('$SRC/extension/manifest.json','utf8')).version")"
STAGE="$SRC/dist/solstone-browser-$VERSION-safari"
test -f "$STAGE/manifest.json"
rm -rf vendor/safari-extension vendor/browser-contract
mkdir -p vendor
cp -R "$STAGE" vendor/safari-extension
# This app's copy starts on the normal logo: iPhone and iPad never repaint the toolbar.
# Its name is the literal brand name: App Store Connect does not resolve a __MSG_ name and
# rejects the upload when the raw field is over 40 characters (ITMS-90849). The name is never
# translated, so every locale still shows "solstone".
node --input-type=module -e "
import { iosSafariManifest } from '$SRC/scripts/verify-package.mjs';
import { readFileSync, writeFileSync } from 'node:fs';
const path = 'vendor/safari-extension/manifest.json';
const manifest = iosSafariManifest(JSON.parse(readFileSync(path, 'utf8')));
manifest.name = 'solstone';
writeFileSync(path, JSON.stringify(manifest, null, 2) + '\\n');
"
mkdir -p vendor/browser-contract/contracts/native-browser vendor/browser-contract/crates/native-browser-frame/src
for f in authority.json envelope.schema.json browser.schema.json manifest.json; do
  cp "$SRC/contracts/native-browser/$f" vendor/browser-contract/contracts/native-browser/
done
cp "$SRC/crates/native-browser-frame/src/constants.rs" vendor/browser-contract/crates/native-browser-frame/src/
DIGEST="$(digest vendor/safari-extension)"
CONTRACT_DIGEST="$(digest vendor/browser-contract)"
cat > vendor/safari-extension.json <<JSON
{
  "source": "solstone-browser",
  "revision": "$REV",
  "version": "$VERSION",
  "tree_sha256": "$DIGEST",
  "contract_sha256": "$CONTRACT_DIGEST"
}
JSON
echo "vendored solstone-browser $VERSION at $REV"
