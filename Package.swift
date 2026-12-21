// swift-tools-version:6.0

import PackageDescription

let package = Package(
    name: "TradersPost",
    platforms: [
        .iOS(.v15),
        .macOS(.v12),
        .tvOS(.v15),
        .watchOS(.v8),
    ],
    products: [
        // The SDK, one library. It has no dependency on Apple platforms; on Linux it builds on SwiftNIO for the WebSocket
        // (Foundation there has none) and for trusting a private CA.
        .library(
            name: "TradersPost",
            targets: ["TradersPost"]
        ),
    ],
    dependencies: [
        .package(url: "https://github.com/vapor/websocket-kit.git", from: "2.16.2"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.25.0"),
        // Only the tests: the in-process WebSocket gateway of the streaming tests.
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.65.0"),
    ],
    targets: [
        .target(
            name: "TradersPost",
            dependencies: [
                .product(name: "WebSocketKit", package: "websocket-kit", condition: .when(platforms: [.linux])),
                .product(name: "NIOSSL", package: "swift-nio-ssl", condition: .when(platforms: [.linux])),
            ],
            path: "Sources/TradersPost"
        ),
        // Tests of the client against the mock of the API in contract/server.js: CONTRACT_BASE_URL=http://127.0.0.1:8089 swift test
        .testTarget(
            name: "ContractTests",
            dependencies: [
                "TradersPost",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOWebSocket", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
            ],
            path: "Tests/ContractTests",
            // The real gateway frames every SDK is tested against: the same file in each, from contract/real-frames.json (bin/dev sdk:frames).
            resources: [.copy("real-frames.json")]
        ),
        // The README quick start and the streaming example, compiled by CI (never run): swift build --target QuickstartExample --target StreamExample
        .executableTarget(
            name: "QuickstartExample",
            dependencies: ["TradersPost"],
            path: "Examples/Quickstart/Sources/Quickstart"
        ),
        .executableTarget(
            name: "StreamExample",
            dependencies: ["TradersPost"],
            path: "Examples/Quickstart/Sources/Stream"
        ),
    ],
    swiftLanguageModes: [.v6]
)
