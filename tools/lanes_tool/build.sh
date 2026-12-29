#!/usr/bin/env bash
# Build Lanes Tool with Lazarus (lazbuild) and Free Pascal.
# Needs: fpc 3.2+, lazarus (lazbuild) and the LCL for your widget set.
#   Linux Mint / Ubuntu:  sudo nala install fpc lazarus-ide-gtk2 lcl-gtk2
#   (use lazarus-ide-qt5 and WS=qt5 for the Qt5 look)
# Usage: bash build.sh [output-path]      (default: ./lanes_tool)
set -e
cd "$(dirname "$0")"
WS="${WS:-gtk2}"
OUT="${1:-$PWD/lanes_tool}"
command -v lazbuild >/dev/null 2>&1 || { echo "lazbuild not found - install the lazarus package"; exit 1; }
lazbuild --ws="$WS" --build-mode=Default lanes_tool.lpi
[ "$OUT" = "$PWD/lanes_tool" ] || cp lanes_tool "$OUT"
echo "built: $OUT ($(stat -c %s "$OUT") bytes)"
