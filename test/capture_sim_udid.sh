#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (c) 2026 sol pbc
set -euo pipefail

# Match the entire name, including parentheses. Prefer the running simulator.
devices="$(xcrun simctl list devices available -j)"
jq -er --arg name "$1" '
  [.devices[][] | select(.name == $name)] |
  (map(select(.state == "Booted"))[0] // .[0]).udid // empty
' <<<"$devices"
