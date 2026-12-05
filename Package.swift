// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "LLMGatewayKit",
    platforms: [
        .iOS(.v16),
        .macOS(.v13),
    ],
    products: [
        .library(name: "LLMGatewayKit", targets: ["LLMGatewayKit"]),
        .library(name: "LLMPricing", targets: ["LLMPricing"]),
    ],
    targets: [
        // Price table and token counts. Foundation only, so other packages can share it.
        .target(name: "LLMPricing", path: "Sources/LLMPricing"),
        .target(
            name: "LLMGatewayKit",
            dependencies: ["LLMPricing"],
            path: "Sources/LLMGatewayKit"
        ),
        // Fault-injection benchmark: a virtual-time model of the cascade, and its CLI.
        .target(name: "GatewayBenchCore", dependencies: ["LLMGatewayKit"], path: "Sources/GatewayBenchCore"),
        .executableTarget(name: "LLMGatewayBench", dependencies: ["GatewayBenchCore"], path: "Sources/LLMGatewayBench"),
        .executableTarget(
            name: "LLMGatewayKitDemo",
            dependencies: ["LLMGatewayKit"],
            path: "Sources/LLMGatewayKitDemo"
        ),
        .testTarget(
            name: "LLMGatewayKitTests",
            dependencies: ["LLMGatewayKit", "GatewayBenchCore"],
            path: "Tests/LLMGatewayKitTests"
        ),
    ]
)
