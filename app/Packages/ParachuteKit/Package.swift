// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ParachuteKit",
    platforms: [.macOS("26.0")],
    products: [.library(name: "ParachuteKit", targets: ["ParachuteKit"])],
    targets: [
        .target(name: "ParachuteKit"),
        .testTarget(name: "ParachuteKitTests", dependencies: ["ParachuteKit"]),
    ]
)
