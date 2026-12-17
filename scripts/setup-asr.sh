#!/usr/bin/env bash
# Exports Cohere Transcribe 2.0 Nano for ParachuteVoice (8-bit: encoder q8, decoder q4, ~463 MB).
#
#   scripts/setup-asr.sh [--force] [--keep-venv]
#
# Idempotent: does nothing if the model is already exported. Otherwise it clones cohere-metal at the commit
# vendored in app/Packages/ParachuteVoice/Vendor (so the export format matches the engine), creates a throwaway
# Python venv (torch + transformers, ~0.9 GB), downloads the checkpoint (~0.9 GB), exports, and deletes the venv,
# the Hugging Face download and the uv cache entries it created.
#
# Environment:
#   PARACHUTE_ASR_DIR    output folder (default: ~/Library/Application Support/Parachute/models/asr-nano-q8q4)
#   PARACHUTE_DEPS_DIR   where cohere-metal is cloned (default: <repo>/../parachute-deps)
set -euo pipefail

COHERE_METAL_URL="https://github.com/BradleyFarquharson/cohere-metal"
COHERE_METAL_REV="640c71845dbeffbc989d0a33264a73974c24953d"
MODEL_ID="CohereLabs/cohere-transcribe-2.0-nano"

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="${PARACHUTE_ASR_DIR:-$HOME/Library/Application Support/Parachute/models/asr-nano-q8q4}"
DEPS="${PARACHUTE_DEPS_DIR:-$(dirname "$REPO_DIR")/parachute-deps}"
SRC="$DEPS/cohere-metal"
FORCE=0
KEEP_VENV=0
for arg in "$@"; do
  case "$arg" in
    --force) FORCE=1 ;;
    --keep-venv) KEEP_VENV=1 ;;
    -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

if [[ $FORCE -eq 0 && -s "$OUT/weights.bin" && -s "$OUT/index.json" && -s "$OUT/vocab.json" && -s "$OUT/alignment.json" ]]; then
  echo "ASR model already exported in $OUT ($(du -sh "$OUT" | cut -f1)). Use --force to redo."
  exit 0
fi

need() { command -v "$1" >/dev/null || { echo "missing: $1" >&2; exit 1; }; }
need git
[[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]] || { echo "needs macOS on Apple Silicon" >&2; exit 1; }

# 1. cohere-metal at the pinned commit (only tools/ is used).
echo "asr: fetching the converter"
mkdir -p "$DEPS"
if [[ ! -d "$SRC/.git" ]]; then
  git clone --filter=blob:none --no-checkout "$COHERE_METAL_URL" "$SRC"
fi
if [[ "$(git -C "$SRC" rev-parse HEAD 2>/dev/null || true)" != "$COHERE_METAL_REV" ]]; then
  git -C "$SRC" fetch --quiet origin "$COHERE_METAL_REV" || git -C "$SRC" fetch --quiet origin
  git -C "$SRC" -c advice.detachedHead=false checkout --quiet "$COHERE_METAL_REV"
fi

# 2. Throwaway venv.
VENV="$SRC/.venv"
HF_TMP="$DEPS/hf-cache"
cleanup() {
  rm -rf "$HF_TMP"
  if [[ $KEEP_VENV -eq 0 ]]; then
    rm -rf "$VENV"
    if command -v uv >/dev/null; then
      uv cache clean torch torchaudio transformers scipy sympy networkx >/dev/null 2>&1 || true
    fi
  fi
}
trap cleanup EXIT

echo "asr: installing the converter (PyTorch, about 0.9 GB, removed afterwards)"
if [[ ! -x "$VENV/bin/python" ]]; then
  if command -v uv >/dev/null; then
    uv venv --quiet -p 3.12 "$VENV"
  else
    need python3
    python3 -m venv "$VENV"
  fi
fi
if command -v uv >/dev/null; then
  VIRTUAL_ENV="$VENV" uv pip install --quiet -r "$SRC/tools/requirements.txt"
else
  "$VENV/bin/pip" install --quiet -r "$SRC/tools/requirements.txt"
fi

# 3. Export into a temp folder, then move into place (so a failed export never leaves a half-written model).
TMP_OUT="$OUT.partial"
echo "asr: downloading and converting $MODEL_ID"
rm -rf "$TMP_OUT"
mkdir -p "$(dirname "$OUT")"
HF_HOME="$HF_TMP" HF_HUB_DISABLE_PROGRESS_BARS=1 "$VENV/bin/python" "$SRC/tools/export.py" \
  --model-dir "$MODEL_ID" --encoder-quant q8 --decoder-quant q4 --out "$TMP_OUT"
rm -rf "$OUT"
mv "$TMP_OUT" "$OUT"
echo "Exported $MODEL_ID (q8/q4) to $OUT ($(du -sh "$OUT" | cut -f1))."
