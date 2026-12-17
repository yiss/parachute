// swift-tools-version: 6.2
// Parachute's voice pipeline: microphone -> Silero VAD -> Cohere Transcribe Nano (cohere-metal) partials and finals.
import PackageDescription

let package = Package(
    name: "ParachuteVoice",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "ParachuteVoice", targets: ["ParachuteVoice"]),
        .executable(name: "voice-cli", targets: ["voice-cli"]),
    ],
    targets: [
        // Vendored cohere-metal (MIT, github.com/BradleyFarquharson/cohere-metal @ 640c718), see Vendor/README.md.
        // Its kernels are compiled at runtime with Metal 4; they ship as .metalsrc so Xcode doesn't compile them.
        .target(
            name: "CohereMetal",
            path: "Vendor/CohereMetal",
            exclude: ["LICENSE"],
            resources: [.copy("Kernels.metalsrc"), .copy("Alignment.metalsrc"), .copy("Compact.metalsrc")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "ParachuteVoice",
            dependencies: ["CohereMetal"],
            resources: [.copy("Resources/silero_vad_16k.bin")]
        ),
        .executableTarget(name: "voice-cli", dependencies: ["ParachuteVoice", "CohereMetal"]),
        .testTarget(
            name: "ParachuteVoiceTests",
            dependencies: ["ParachuteVoice"],
            resources: [.copy("Resources/silero_reference.bin")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
