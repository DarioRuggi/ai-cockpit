#!/usr/bin/env bash
# Builds and runs the tests of tools/lanes_tool/lanes_core.pas (needs fpc 3.2+
# and the fcl-web units, which come with the fpc package).
#   bash tests/lanes_core_test.sh
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(dirname "$HERE")"
command -v fpc >/dev/null 2>&1 || { echo "fpc not found - install the fpc package"; exit 1; }
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
fpc -Mobjfpc -Sh -FE"$TMP" -FU"$TMP" -Fu"$ROOT/tools/lanes_tool" -o"$TMP/lanes_core_test" \
    "$HERE/lanes_core_test.pas" >"$TMP/fpc.log" 2>&1 || { cat "$TMP/fpc.log"; exit 1; }
# the settings test writes a config file: keep it inside the temp folder
export XDG_CONFIG_HOME="$TMP/config"
export LANES_SCRIPT="$ROOT/scripts/llm_lanes.sh"
"$TMP/lanes_core_test"
