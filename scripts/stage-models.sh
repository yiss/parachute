#!/usr/bin/env bash
# Prepares the on-device models for shipping inside Parachute.app, in build/models-stage:
#
#   asr/                  Cohere Transcribe 2 Nano for cohere-metal (exported by setup-asr.sh)
#   d1/python/            self-contained CPython 3.12 (python-build-standalone, via uv) with mlx-vlm
#   d1/server.py          the d1 server
#   d1/models/d1-2B-MLX-4bit
#
# The Xcode build copies the stage into Contents/Resources/models (APFS clones: instant, no extra
# space). Without a stage the app still builds; it then offers the models as downloads.
#
#   scripts/stage-models.sh [--force]
#
# Environment: PARACHUTE_STAGE_DIR (default <repo>/build/models-stage).
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
stage="${PARACHUTE_STAGE_DIR:-$root/build/models-stage}"
force=0
[[ "${1:-}" == "--force" ]] && force=1
[[ $(uname -sm) == "Darwin arm64" ]] || { echo "needs an Apple Silicon Mac" >&2; exit 1; }
command -v uv >/dev/null || { echo "uv not found: brew install uv" >&2; exit 1; }
mkdir -p "$stage"

# 1. Speech model.
asr="$HOME/Library/Application Support/Parachute/models/asr-nano-q8q4"
if [[ $force == 1 || ! -s "$stage/asr/weights.bin" ]]; then
  [[ -s "$asr/weights.bin" ]] || "$root/scripts/setup-asr.sh"
  rm -rf "$stage/asr"
  cp -cR "$asr" "$stage/asr"
  echo "stage: speech model $(du -sh "$stage/asr" | cut -f1)"
fi

# 2. d1 runtime: a relocatable Python with mlx-vlm installed into it (no venv: a venv records
# absolute paths and breaks when the app moves).
py="$stage/d1/python"
if [[ $force == 1 || ! -x "$py/bin/python3" ]]; then
  uv python install --quiet 3.12
  src="$(dirname "$(dirname "$(uv python find --python-preference only-managed 3.12)")")"
  rm -rf "$py"
  mkdir -p "$stage/d1"
  cp -cR "$src" "$py"
  rm -f "$py"/lib/python3.12/EXTERNALLY-MANAGED
  uv pip install --quiet --python "$py/bin/python3" "mlx-vlm==0.8.0"
  # Precompiled once, valid wherever the app goes (the bundle is read-only at run time).
  "$py/bin/python3" -m compileall -q -j 0 --invalidation-mode unchecked-hash "$py/lib/python3.12" >/dev/null || true
  echo "stage: d1 runtime $(du -sh "$py" | cut -f1)"
fi
cp "$root/sidecars/d1/server.py" "$stage/d1/server.py"

# 3. d1 model: the checkout's copy if it has one, else from Hugging Face.
model="$stage/d1/models/d1-2B-MLX-4bit"
if [[ $force == 1 || ! -s "$model/config.json" ]]; then
  rm -rf "$model"
  mkdir -p "$(dirname "$model")"
  if [[ -s "$root/sidecars/d1/models/d1-2B-MLX-4bit/config.json" ]]; then
    cp -cR "$root/sidecars/d1/models/d1-2B-MLX-4bit" "$model"
    rm -rf "$model/.cache"
  else
    HF_HUB_DISABLE_TELEMETRY=1 "$py/bin/hf" download LiquidAI/d1-2B-MLX-4bit --local-dir "$model" >/dev/null
    rm -rf "$model/.cache"
  fi
  echo "stage: d1 model $(du -sh "$model" | cut -f1)"
fi

echo "stage: ready in $stage ($(du -sh "$stage" | cut -f1)); build the app to bundle it"
