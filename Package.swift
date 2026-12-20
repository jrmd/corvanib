// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CorvanibCore",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "CorvanibCore", targets: ["CorvanibCore"]),
        .executable(name: "corvanib-mcp", targets: ["CorvanibMCP"])
    ],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.6"),
        .package(url: "https://github.com/bdewey/static-libgit2.git", from: "0.5.0")
    ],
    targets: [
        .binaryTarget(
            name: "llama",
            url: "https://github.com/ggml-org/llama.cpp/releases/download/b11960/llama-b11960-xcframework.zip",
            checksum: "feba05e0b7cb5e682ae3354abb455bf9723ae2cc95c69e24d073264e6a34d759"
        ),
        .target(name: "MicrophoneBridge"),
        .target(
            name: "CorvanibCore",
            dependencies: [
                .target(name: "MicrophoneBridge", condition: .when(platforms: [.macOS])),
                .product(name: "FluidAudio", package: "FluidAudio"),
                .target(name: "llama", condition: .when(platforms: [.macOS])),
                .product(name: "static-libgit2", package: "static-libgit2")
            ]
        ),
        .executableTarget(
            name: "CorvanibMCP",
            dependencies: ["CorvanibCore"]
        ),
        .testTarget(name: "CorvanibCoreTests", dependencies: ["CorvanibCore"])
    ],
    swiftLanguageModes: [.v5]
)
