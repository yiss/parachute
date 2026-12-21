#!/bin/bash
# Synthetic observations only. The evaluator has no screen reader or action executor.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
core="$root/app/Packages/ParachuteCore"
swift build --package-path "$core" -c release --target CoreTestKit
bin=$(swift build --package-path "$core" -c release --show-bin-path)
# SwiftPM leaves old object files behind when a source moves to another target.
sources=()
for module in ParachuteKit ParachuteCore CoreTestKit; do
  while IFS= read -r src; do
    sources+=("$bin/$module.build/${src##*/}.o")
  done < "$bin/$module.build/sources"
done
sources+=("$root/app/Sources/Parachute/System/Keychain.swift" "$root/app/Sources/Parachute/Dev/DecisionCases.swift"
  "$root/app/Evals/CandidateStudy.swift" "$root/app/Evals/main.swift")
for src in "${sources[@]}" "$0"; do
  if [[ ! -x "$bin/intent-eval" || "$src" -nt "$bin/intent-eval" ]]; then
    swiftc -O -swift-version 6 -target arm64-apple-macosx26.0 -I "$bin/Modules" "${sources[@]}" -o "$bin/intent-eval"
    break
  fi
done
exec "$bin/intent-eval" "$@"
