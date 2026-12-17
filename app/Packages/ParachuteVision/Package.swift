// swift-tools-version: 6.2
// Parachute's screen pipeline: ScreenCaptureKit NV12 frames -> tile change map (CPU by default,
// Metal optional) -> motion classes, settle detection, keyframes and labelled change atlases
// (Core Image + hardware JPEG).
import PackageDescription

let package = Package(
    name: "ParachuteVision",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "ParachuteVision", targets: ["ParachuteVision"]),
        .executable(name: "vision-bench", targets: ["vision-bench"]),
    ],
    dependencies: [.package(path: "../ParachuteKit")],
    targets: [
        .target(name: "ParachuteVision", dependencies: ["ParachuteKit"]),
        .executableTarget(name: "vision-bench", dependencies: ["ParachuteVision", "ParachuteKit"]),
        .testTarget(name: "ParachuteVisionTests", dependencies: ["ParachuteVision", "ParachuteKit"]),
    ],
    swiftLanguageModes: [.v6]
)
