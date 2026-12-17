#!/usr/bin/env bash
# Start the d1-2B sidecar on 127.0.0.1:9931 (POST /v1/systemone, GET /health).
#
#   sidecars/d1/run.sh [--backend mlx|llama] [--model PATH|HF_ID] [--port N] [-- extra server args]
#
# mlx (default, fastest on Apple Silicon, and the only backend that answers box/boxes/text/number/date
# and multiple choice): sidecars/d1/server.py on mlx-vlm with d1-2B-MLX-4bit.
# llama: `llama-server` (brew install llama.cpp) with d1-2B Q8_0. Same request/response JSON, but only
# noul, choice (single) and score: box questions get HTTP 400 and `multiple` is ignored.
#
# Install with scripts/setup-d1.sh first.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
backend="${D1_BACKEND:-mlx}"
model=""
port="${D1_PORT:-9931}"
extra=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --backend) backend="$2"; shift 2 ;;
    --model) model="$2"; shift 2 ;;
    --port) port="$2"; shift 2 ;;
    --) shift; extra=("$@"); break ;;
    -h|--help) sed -n '2,13p' "$0"; exit 0 ;;
    *) extra+=("$1"); shift ;;
  esac
done

case "$backend" in
  mlx)
    py="$here/.venv/bin/python"
    [[ -x $py ]] || { echo "d1: no venv at $here/.venv; run scripts/setup-d1.sh" >&2; exit 1; }
    if [[ -z $model ]]; then
      model="$here/models/d1-2B-MLX-4bit"
      [[ -d $model ]] || model="LiquidAI/d1-2B-MLX-4bit"
    fi
    exec "$py" "$here/server.py" --model "$model" --port "$port" "${extra[@]+"${extra[@]}"}"
    ;;
  llama)
    command -v llama-server >/dev/null || { echo "d1: llama-server not found (brew install llama.cpp)" >&2; exit 1; }
    gguf="$here/models/d1-2B-GGUF"
    if [[ -n $model ]]; then
      if [[ -f $model ]]; then
        src=(-m "$model" --mmproj "${D1_MMPROJ:-$(dirname "$model")/mmproj-d1-2B-Q8_0.gguf}")
      else
        src=(-hf "$model")
      fi
    elif [[ -f $gguf/d1-2B-Q8_0.gguf ]]; then
      src=(-m "$gguf/d1-2B-Q8_0.gguf" --mmproj "$gguf/mmproj-d1-2B-Q8_0.gguf")
    else
      src=(-hf LiquidAI/d1-2B-GGUF:Q8_0)
    fi
    echo "d1: llama backend answers noul/choice/score only (box questions need --backend mlx)" >&2
    exec llama-server "${src[@]}" -b 8192 -ub 8192 --host 127.0.0.1 --port "$port" "${extra[@]+"${extra[@]}"}"
    ;;
  *) echo "d1: unknown backend '$backend' (mlx|llama)" >&2; exit 2 ;;
esac
