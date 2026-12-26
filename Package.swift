// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "agent-cacher",
    platforms: [
        .macOS(.v15),
    ],
    products: [
        .library(name: "AgentCacherCore", targets: ["AgentCacherCore"]),
        .executable(name: "cacher", targets: ["AgentCacherCLI"]),
        .executable(name: "cacher-mcp", targets: ["AgentCacherMCP"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.7.1"),
        .package(url: "https://github.com/PsychQuant/che-mcp-kit-swift.git", .upToNextMinor(from: "0.3.0"))
    ],
    targets: [
        .target(
            name: "AgentCacherCore",
            path: "Sources/AgentCacherCore"
        ),
        .executableTarget(
            name: "AgentCacherCLI",
            dependencies: [
                "AgentCacherCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Sources/AgentCacherCLI"
        ),
        .executableTarget(
            name: "AgentCacherMCP",
            dependencies: [
                "AgentCacherCore",
                .product(name: "CheMCPKit", package: "che-mcp-kit-swift"),
            ],
            path: "Sources/AgentCacherMCP"
        ),
        .testTarget(
            name: "AgentCacherCoreTests",
            dependencies: ["AgentCacherCore"],
            path: "Tests/AgentCacherCoreTests"
        ),
    ]
)
