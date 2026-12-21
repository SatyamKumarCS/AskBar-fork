#!/usr/bin/env bash
# Compiles and runs AskBar's local offline ASR evaluation CLI against the
# vendored CrispASR XCFramework. No Python or extra packages required.
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$PROJECT_DIR/scripts/eval_asr.swift"
BIN="$PROJECT_DIR/build/eval_asr"
FW_DIR="$PROJECT_DIR/Vendor/crispasr.xcframework/macos-arm64"

if [ ! -d "$FW_DIR/crispasr.framework" ]; then
  echo "error: missing $FW_DIR/crispasr.framework" >&2
  exit 1
fi

mkdir -p "$PROJECT_DIR/build"
if [ ! -x "$BIN" ] || [ "$SRC" -nt "$BIN" ]; then
  swiftc -O \
    -F "$FW_DIR" \
    -framework crispasr \
    -framework Accelerate \
    -framework Metal \
    -framework Foundation \
    -framework AudioToolbox \
    -framework CoreAudio \
    -framework CoreFoundation \
    -lc++ \
    "$SRC" -o "$BIN"
fi

exec "$BIN" "$@"
