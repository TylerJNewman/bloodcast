#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
if [[ -z "${BLOOD_BIN:-}" ]]; then
  if [[ -x "$HOME/.blood/bin/blood" ]]; then
    BLOOD_BIN="$HOME/.blood/bin/blood"
  else
    BLOOD_BIN="$(command -v blood || true)"
  fi
fi

if [[ ! -x "$BLOOD_BIN" ]]; then
  echo "Blood compiler not found. Install from https://github.com/anomalyco/blood or set BLOOD_BIN." >&2
  exit 1
fi

cd "$ROOT_DIR/blood"
"$BLOOD_BIN" pkg fetch --offline >/dev/null 2>&1 || "$BLOOD_BIN" pkg fetch
"$BLOOD_BIN" check
"$BLOOD_BIN" test
"$BLOOD_BIN" build --release --opt=s --lto=full -o "$ROOT_DIR/blood/bloodcast"
if [[ "$(uname -s)" == "Darwin" ]]; then
  clang -shared -O2 -std=c23 -fobjc-arc -Wall -Wextra \
    -I"$ROOT_DIR/blood" \
    -framework AppKit -framework ApplicationServices -framework Carbon -framework Foundation -framework Quartz -framework QuartzCore \
    -install_name "@executable_path/libbloodcast_ui.dylib" \
    "$ROOT_DIR/blood/mac/bc_panel.m" \
    "$ROOT_DIR/blood/mac/bc_actions.m" \
    "$ROOT_DIR/blood/mac/bc_walker.m" \
    "$ROOT_DIR/blood/mac/bc_apps.m" \
    "$ROOT_DIR/blood/mac/bc_frecency.m" \
    -o "$ROOT_DIR/blood/libbloodcast_ui.dylib"
  strip "$ROOT_DIR/blood/bloodcast"
  strip -x "$ROOT_DIR/blood/libbloodcast_ui.dylib"
  codesign --force --sign - "$ROOT_DIR/blood/bloodcast" 2>/dev/null
  codesign --force --sign - "$ROOT_DIR/blood/libbloodcast_ui.dylib" 2>/dev/null
fi
echo "Built $ROOT_DIR/blood/bloodcast ($(ls -lh "$ROOT_DIR/blood/bloodcast" | awk '{print $5}'))"
