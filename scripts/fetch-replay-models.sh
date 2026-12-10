#!/usr/bin/env bash
# Downloads the models the replay report uses (optional; the app itself never goes online).
# Installs them to ~/Library/Application Support/VoiceIsolator/ReplayModels.
# The app ships its own copies of Silero VAD and WeSpeaker (scripts/fetch-deps.sh) and prefers
# those; the copies here are only a fallback. Parakeet is only ever fetched here.
#   - Parakeet TDT 0.6B v3 int8 (NVIDIA, CC-BY-4.0), sherpa-onnx export: transcription
#   - Silero VAD (MIT): finds speech
#   - WeSpeaker ResNet34 VoxCeleb (Apache-2.0): tells your voice from others
set -euo pipefail
DEST="$HOME/Library/Application Support/VoiceIsolator/ReplayModels"
TMP="$(cd "$(dirname "$0")/.." && pwd)/.downloads"
mkdir -p "$DEST" "$TMP"
BASE="https://github.com/k2-fsa/sherpa-onnx/releases/download"
PARAKEET="sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8"
PARAKEET_SHA="1495e91b59d7fc53ddca91f3431758ec99f8fa253fdb0e1e851be0f72b14b0f9"
VAD_SHA="9e2449e1087496d8d4caba907f23e0bd3f78d91fa552479bb9c23ac09cbb1fd6"
SPK_SHA="6928c40c3b5c695352998c261cb6f2250c4e52a991e324c0f63c2e10fe7c31f8"

fetch() { # url dest sha256
  if [[ -f "$2" ]] && echo "$3  $2" | shasum -a 256 -c --status; then return; fi
  echo "Downloading $(basename "$2")..."
  curl -fL --progress-bar -o "$2.part" "$1"
  echo "$3  $2.part" | shasum -a 256 -c --status || { echo "Checksum mismatch for $2"; exit 1; }
  mv "$2.part" "$2"
}

fetch "$BASE/asr-models/silero_vad.onnx" "$DEST/silero_vad.onnx" "$VAD_SHA"
fetch "$BASE/speaker-recongition-models/wespeaker_en_voxceleb_resnet34.onnx" "$DEST/speaker.onnx" "$SPK_SHA"
if [[ ! -f "$DEST/parakeet/tokens.txt" ]]; then
  fetch "$BASE/asr-models/$PARAKEET.tar.bz2" "$TMP/$PARAKEET.tar.bz2" "$PARAKEET_SHA"
  tar -xjf "$TMP/$PARAKEET.tar.bz2" -C "$TMP"
  rm -rf "$DEST/parakeet"; mkdir -p "$DEST/parakeet"
  cp "$TMP/$PARAKEET"/{encoder.int8.onnx,decoder.int8.onnx,joiner.int8.onnx,tokens.txt} "$DEST/parakeet/"
  rm -rf "$TMP/$PARAKEET"
fi
echo "Replay models ready in $DEST"
