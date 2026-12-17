#!/usr/bin/env bash
# Render the benchmark screenshots into <out-dir> as <name>_1280.jpg and <name>_768.jpg:
# 6 mock-ups of native macOS screens (mocks/*.html) and 2 real web pages, at 1512×982 @2x like a Retina capture.
#   sidecars/d1/testdata/make-shots.sh <out-dir>
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
out="$1"; mkdir -p "$out"
chrome="${CHROME:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}"
prof="$(mktemp -d)"; trap 'rm -rf "$prof"' EXIT
shoot() {
  "$chrome" --headless=new --disable-gpu --hide-scrollbars --window-size=1512,982 --force-device-scale-factor=2 \
    --user-data-dir="$prof" --virtual-time-budget=8000 --screenshot="$out/$1.png" "$2" >/dev/null 2>&1
  sips -s format jpeg -s formatOptions 80 -Z 1280 "$out/$1.png" --out "$out/$1_1280.jpg" >/dev/null
  sips -s format jpeg -s formatOptions 80 -Z 768 "$out/$1.png" --out "$out/$1_768.jpg" >/dev/null
  rm "$out/$1.png"
}
for m in editor_saveas editor_plain settings_error mail_loading terminal calendar_menu; do
  shoot "$m" "file://$here/mocks/$m.html"
done
shoot web_wikipedia "https://en.wikipedia.org/wiki/Lisbon"
shoot web_github404 "https://github.com/parachute-nonexistent-org-xyz/nothing-here"
ls "$out"
