// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "agent-cacher",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "AgentCacherCore", targets: ["AgentCacherCore"]),
        .executable(name: "cacher", targets: ["AgentCacherCLI"]),
        .executable(name: "cacher-mcp", targets: ["AgentCacherMCP"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.7.1"),
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk", from: "0.12.0"),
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
                .product(name: "MCP", package: "swift-sdk"),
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
