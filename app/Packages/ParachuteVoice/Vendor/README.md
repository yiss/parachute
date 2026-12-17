# Vendored code

## CohereMetal

[cohere-metal](https://github.com/BradleyFarquharson/cohere-metal) (MIT, see `CohereMetal/LICENSE`), library target
`Sources/CohereMetal` at commit `640c71845dbeffbc989d0a33264a73974c24953d`.

The only change: the three Metal sources are renamed `*.metal` → `*.metalsrc` (and the three
`Bundle.module.url(forResource:withExtension:)` lookups in `GPU.swift`, `AlignmentHeads.swift` and
`CompactEngine.swift` updated). The engine compiles them at runtime with `MTLCompileOptions.languageVersion = 4.0`
(Metal 4 tensor ops). With the `.metal` extension, Xcode compiles them at build time without Metal 4 and the app build
fails (`undeclared identifier 'mpp'`); SwiftPM only copies them.

To update: copy `Sources/CohereMetal` from a newer upstream commit and repeat the rename.
