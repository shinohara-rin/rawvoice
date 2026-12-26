#!/usr/bin/env bash
set -euo pipefail

RV_HOME="${RAWVOICE_DATA_DIR:-${HOME}/.local/share/rawvoice}"
BIN_ROOT="${RV_HOME}/sherpa-onnx"
MODELS_ROOT="${RV_HOME}/models"
DEST="${MODELS_ROOT}/sense-voice-int8"

mkdir -p "${RV_HOME}" "${MODELS_ROOT}"

# 1. Install prebuilt sherpa-onnx runtime (~28 MB)
if [ ! -f "${BIN_ROOT}/lib/libsherpa-onnx-c-api.dylib" ]; then
  echo "Downloading sherpa-onnx runtime (macOS arm64, ~28 MB)..."
  TMP_TAR="$(mktemp -t rawvoice-sherpa).tar.bz2"
  curl -fL "https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.4/sherpa-onnx-v2.0.4-osx-arm64-shared-no-tts.tar.bz2" -o "${TMP_TAR}"
  rm -rf "${BIN_ROOT}"
  mkdir -p "${BIN_ROOT}"
  tar -xjf "${TMP_TAR}" -C "${BIN_ROOT}" --strip-components=1
  rm -f "${TMP_TAR}"
  echo "Installed sherpa-onnx -> ${BIN_ROOT}"
else
  echo "sherpa-onnx already installed at ${BIN_ROOT}"
fi

# 2. Install SenseVoice int8 model (~158 MB)
if [ ! -f "${DEST}/model.int8.onnx" ]; then
  echo "Downloading SenseVoice int8 (zh/en/ja/ko/yue, ~158 MB)..."
  TMP_M="$(mktemp -t rawvoice-sv).tar.bz2"
  curl -fL "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2025-09-09.tar.bz2" -o "${TMP_M}"
  rm -rf "${DEST}"
  mkdir -p "${DEST}"
  tar -xjf "${TMP_M}" -C "${DEST}" --strip-components=1
  rm -f "${TMP_M}"
  echo "Installed SenseVoice int8 -> ${DEST}"
else
  echo "SenseVoice int8 already installed at ${DEST}"
fi

echo "Done! Optional live subtitle preview is ready."
