#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
BLOOD_BIN="${BLOOD_BIN:-$(command -v blood || printf '%s' "$HOME/.blood/bin/blood")}"

if [[ ! -x "$BLOOD_BIN" ]]; then
  echo "Blood compiler not found. Install from https://github.com/anomalyco/blood or set BLOOD_BIN." >&2
  exit 1
fi

cd "$ROOT_DIR/blood"
"$BLOOD_BIN" check
"$BLOOD_BIN" test
"$BLOOD_BIN" build --release --lto=full -o "$ROOT_DIR/blood/bloodcast"
if [[ "$(uname -s)" == "Darwin" ]]; then
  strip "$ROOT_DIR/blood/bloodcast"
  codesign --force --sign - "$ROOT_DIR/blood/bloodcast" 2>/dev/null
fi
echo "Built $ROOT_DIR/blood/bloodcast ($(ls -lh "$ROOT_DIR/blood/bloodcast" | awk '{print $5}'))"
