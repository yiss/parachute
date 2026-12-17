// swift-tools-version: 6.2
// Parachute's model side: a streaming client for OpenAI-compatible providers (with DeepSeek's
// Files API and cache fields), the tool-call stream parser, the append-only conversation, the
// tool schema and the system prompt.
import PackageDescription

let package = Package(
    name: "ParachuteCore",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "ParachuteCore", targets: ["ParachuteCore"]),
        .executable(name: "llm-latency", targets: ["llm-latency"]),
    ],
    dependencies: [
        .package(path: "../ParachuteKit"),
    ],
    targets: [
        .target(name: "ParachuteCore", dependencies: ["ParachuteKit"]),
        // Helpers shared by the live tests and the latency benchmark (sample frames, fake AX maps).
        .target(name: "CoreTestKit", dependencies: ["ParachuteCore", "ParachuteKit"]),
        .executableTarget(name: "llm-latency", dependencies: ["ParachuteCore", "CoreTestKit"]),
        .testTarget(
            name: "ParachuteCoreTests",
            dependencies: ["ParachuteCore", "CoreTestKit", "ParachuteKit"],
            resources: [.copy("Fixtures")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
