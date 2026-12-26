#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
OUT_BIN="${ROOT}/bin/rawvoice"
BIN_DIR="${HOME}/.local/bin"

mkdir -p "${ROOT}/bin" "${BIN_DIR}"
rm -rf "${ROOT}/RawVoice.app" "${ROOT}/app"

TMP_OBJ="$(mktemp -t rawvoice-sherpa).o"
trap 'rm -f "${TMP_OBJ}"' EXIT

echo "Compiling optional sherpa-onnx dlopen bridge..."
/usr/bin/clang -O2 -target arm64-apple-macos14.0 -c "${ROOT}/src/sherpa_bridge.c" -o "${TMP_OBJ}"

echo "Compiling rawvoice single-file CLI + MCP binary..."
/usr/bin/swiftc -O -target arm64-apple-macos14.0 \
  -import-objc-header "${ROOT}/src/sherpa_bridge.h" \
  "${ROOT}/src/main.swift" "${TMP_OBJ}" \
  -o "${OUT_BIN}" \
  -framework AppKit \
  -framework ApplicationServices \
  -framework AVFoundation \
  -framework CoreGraphics \
  -framework QuartzCore \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "${ROOT}/src/Info.plist"

if [ "${RAWVOICE_SKIP_SYMLINKS:-0}" != "1" ]; then
  ln -sf "${OUT_BIN}" "${BIN_DIR}/rawvoice"
fi

echo ""
echo "Built: ${OUT_BIN} ($(du -sh "${OUT_BIN}" | awk '{print $1}'))"
echo "CLI / MCP entrypoint: ${BIN_DIR}/rawvoice"
echo ""
echo "Next steps:"
echo "  1. rawvoice setup   # Register Codex MCP + Antigravity plugin"
echo "  2. rawvoice start   # Start background PTT (inherits your terminal's permissions)"
