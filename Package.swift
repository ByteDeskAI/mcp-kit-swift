// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "mcp-kit-swift",
    platforms: [
        .macOS(.v13),
        .iOS(.v16),
    ],
    products: [
        .library(
            name: "MCPKit",
            targets: ["MCPKit"]
        ),
        .library(
            name: "MCPKitTesting",
            targets: ["MCPKitTesting"]
        ),
    ],
    targets: [
        .target(
            name: "MCPKit",
            swiftSettings: [
                .enableUpcomingFeature("ExistentialAny"),
                .enableUpcomingFeature("InternalImportsByDefault"),
            ]
        ),
        .target(
            name: "MCPKitTesting",
            dependencies: ["MCPKit"],
            swiftSettings: [
                .enableUpcomingFeature("ExistentialAny"),
                .enableUpcomingFeature("InternalImportsByDefault"),
            ]
        ),
        .testTarget(
            name: "MCPKitTests",
            dependencies: ["MCPKit", "MCPKitTesting"]
        ),
    ]
)
