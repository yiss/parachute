#!/bin/bash
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
vision="$root/app/Packages/ParachuteVision"
swift build --package-path "$vision" -c release --target ParachuteVision
bin=$(swift build --package-path "$vision" -c release --show-bin-path)
swiftc -O -swift-version 6 -target arm64-apple-macosx26.0 -I "$bin/Modules" \
  "$bin/ParachuteKit.build/"*.swift.o "$bin/ParachuteVision.build/"*.swift.o \
  "$root/app/Sources/Parachute/Sensors/"{TextReader,RegionalOCR}.swift \
  "$root/app/Evals/Screen/main.swift" -o "$bin/screen-eval"
exec "$bin/screen-eval"
