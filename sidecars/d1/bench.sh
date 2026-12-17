#!/usr/bin/env bash
# Benchmark d1-2B backends one after another on the same screenshots.
#   sidecars/d1/bench.sh <shots-dir> <out-dir> <config>...
# configs: mlx:<model-dir>  |  llama:<model.gguf>:<mmproj.gguf>
# Each config: cold start to /health, the bench.py scenarios, peak memory, then stop.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
shots="$1"; out="$2"; shift 2
port=9949
py="$here/.venv/bin/python"
mkdir -p "$out"

now() { "$py" -c 'import time; print(time.time())'; }

for cfg in "$@"; do
  IFS=: read -r backend model mmproj <<<"$cfg"
  label="$backend-$(basename "$model" .gguf)"
  t0=$(now)
  if [[ $backend == mlx ]]; then
    "$py" "$here/server.py" --model "$model" --port $port --feature-cache "${FEATURE_CACHE:-0}" >"$out/$label.log" 2>&1 &
    box=--box
  else
    llama-server -m "$model" --mmproj "$mmproj" -b 8192 -ub 8192 --host 127.0.0.1 --port $port >"$out/$label.log" 2>&1 &
    box=
  fi
  pid=$!
  until curl -sf "127.0.0.1:$port/health" >/dev/null; do
    kill -0 $pid 2>/dev/null || { echo "$label: server died"; tail "$out/$label.log"; exit 1; }
    sleep 0.1
  done
  cold=$("$py" -c "print(round($(now) - $t0, 2))")
  echo "$label: ready in ${cold}s"
  "$py" "$here/bench.py" --url "http://127.0.0.1:$port" --shots "$shots" --label "$label" $box \
    ${BENCH_ARGS:-} --out "$out/$label.json"
  mem=$(footprint $pid 2>/dev/null | awk '/phys_footprint:/{f=$2$3} /phys_footprint_peak:/{p=$2$3} END{print f" (peak "p")"}')
  rss=$(ps -o rss= -p $pid | awk '{printf "%.0fMB", $1/1024}')
  echo "$label: cold_start=${cold}s footprint=$mem rss=$rss" | tee -a "$out/summary.txt"
  kill $pid; wait $pid 2>/dev/null || true
done
