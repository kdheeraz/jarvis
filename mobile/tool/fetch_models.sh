#!/usr/bin/env bash
# Rebuilds mobile/assets/models/ (gitignored, ~180MB):
#   vad/  Silero VAD            (sherpa-onnx release)
#   stt/  Moonshine tiny int8   (sherpa-onnx release)
#   tts/  Jarvis medium Piper   (huggingface jgkawell/jarvis, MIT) + sherpa metadata
# Needs: curl, tar, uv.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$HERE/../assets/models"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
GH=https://github.com/k2-fsa/sherpa-onnx/releases/download
HF=https://huggingface.co/jgkawell/jarvis/resolve/main/en/en_GB/jarvis/medium

mkdir -p "$OUT/vad" "$OUT/stt" "$OUT/tts"
cd "$WORK"

curl -fsSL -o "$OUT/vad/silero_vad.onnx" "$GH/asr-models/silero_vad.onnx"

curl -fsSLO "$GH/asr-models/sherpa-onnx-moonshine-tiny-en-int8.tar.bz2"
tar xjf sherpa-onnx-moonshine-tiny-en-int8.tar.bz2
cp sherpa-onnx-moonshine-tiny-en-int8/{preprocess.onnx,encode.int8.onnx,uncached_decode.int8.onnx,cached_decode.int8.onnx,tokens.txt} "$OUT/stt/"

curl -fsSLO "$HF/jarvis-medium.onnx"
curl -fsSLO "$HF/jarvis-medium.onnx.json"
uv run --no-project --with onnx python -I "$HERE/convert_piper.py" \
  jarvis-medium.onnx jarvis-medium.onnx.json "$OUT/tts" jarvis-medium.onnx

# espeak-ng-data from sherpa's piper bundle, keeping only the English dictionary.
curl -fsSLO "$GH/tts-models/vits-piper-en_US-amy-medium.tar.bz2"
tar xjf vits-piper-en_US-amy-medium.tar.bz2
rm -rf "$OUT/tts/espeak-ng-data"
rsync -a --exclude='*_dict' vits-piper-en_US-amy-medium/espeak-ng-data/ "$OUT/tts/espeak-ng-data/"
cp vits-piper-en_US-amy-medium/espeak-ng-data/en_dict "$OUT/tts/espeak-ng-data/"

du -sh "$OUT"/*
echo "Done. Asset dirs must match pubspec.yaml 'assets:' list."
