// swift-tools-version: 6.2
// Client for the local d1-2B decision-model sidecar (`sidecars/d1`, llama.cpp-compatible
// `POST /v1/systemone`): typed questions in, calibrated answers and boxes out.
import PackageDescription

let package = Package(
    name: "ParachuteD1",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "ParachuteD1", targets: ["ParachuteD1"]),
        .executable(name: "d1-bench", targets: ["d1-bench"]),
    ],
    targets: [
        .target(name: "ParachuteD1"),
        .executableTarget(name: "d1-bench", dependencies: ["ParachuteD1"]),
        .testTarget(
            name: "ParachuteD1Tests",
            dependencies: ["ParachuteD1"],
            resources: [.copy("Fixtures")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
