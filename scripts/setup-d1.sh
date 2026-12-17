#!/usr/bin/env bash
# Install the d1-2B sidecar: a Python 3.12 venv with mlx-vlm in sidecars/d1/.venv and the model in
# sidecars/d1/models/. Idempotent. PARACHUTE_D1_DIR installs it elsewhere instead (the app uses
# ~/Library/Application Support/Parachute/d1), with its own copy of server.py and run.sh.
#
#   scripts/setup-d1.sh [--quant 4bit|8bit] [--with-llama]
#
# --quant 8bit   d1-2B-MLX-8bit instead of 4bit (same speed, +0.8 GB RAM, better calibrated)
# --with-llama   also install llama.cpp (Homebrew) and d1-2B Q8_0 GGUF for `run.sh --backend llama`
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
d1="$root/sidecars/d1"
if [[ -n "${PARACHUTE_D1_DIR:-}" ]]; then
  mkdir -p "$PARACHUTE_D1_DIR"
  cp "$d1/server.py" "$d1/run.sh" "$PARACHUTE_D1_DIR/"
  chmod +x "$PARACHUTE_D1_DIR/run.sh"
  d1="$PARACHUTE_D1_DIR"
fi
quant=4bit
llama=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --quant) quant="$2"; shift 2 ;;
    --with-llama) llama=1; shift ;;
    -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
[[ $quant == 4bit || $quant == 8bit ]] || { echo "--quant must be 4bit or 8bit" >&2; exit 2; }
[[ $(uname -sm) == "Darwin arm64" ]] || { echo "d1 sidecar needs an Apple Silicon Mac" >&2; exit 1; }
command -v uv >/dev/null || { echo "uv not found: brew install uv" >&2; exit 1; }

export HF_HUB_DISABLE_TELEMETRY=1
cd "$d1"
echo "d1: installing the runtime (Python + mlx-vlm)"
[[ -x .venv/bin/python ]] || uv venv --python 3.12 .venv
VIRTUAL_ENV="$d1/.venv" uv pip install --quiet "mlx-vlm==0.8.0"

fetch() {  # repo dest [files...]
  local repo="$1" dest="$2"; shift 2
  # --local-dir keeps small metadata in $dest/.cache so re-runs skip files that are already there.
  .venv/bin/hf download "$repo" "$@" --local-dir "$dest" >/dev/null
}

model="models/d1-2B-MLX-$quant"
echo "d1: downloading LiquidAI/d1-2B-MLX-$quant → $d1/$model"
fetch "LiquidAI/d1-2B-MLX-$quant" "$model"

if [[ $llama == 1 ]]; then
  command -v llama-server >/dev/null || brew install llama.cpp
  echo "d1: downloading LiquidAI/d1-2B-GGUF Q8_0 → sidecars/d1/models/d1-2B-GGUF"
  fetch LiquidAI/d1-2B-GGUF models/d1-2B-GGUF d1-2B-Q8_0.gguf mmproj-d1-2B-Q8_0.gguf
fi

du -sh .venv models | sed 's/^/d1: /'
echo "d1: ready. Start with: sidecars/d1/run.sh$([[ $quant == 8bit ]] && echo " --model $d1/$model")"
