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
        // The SDK. It has no dependency.
        .library(
            name: "TradersPost",
            targets: ["TradersPost"]
        ),
        // Streaming over SwiftNIO, for Linux (and anywhere else you want one WebSocket transport): add it next to TradersPost to
        // stream there. It is the only part of this package that depends on other packages.
        .library(
            name: "TradersPostNIO",
            targets: ["TradersPostNIO"]
        ),
    ],
    dependencies: [
        .package(url: "https://github.com/vapor/websocket-kit.git", from: "2.16.2"),
        // The TLS configuration of the NIO transport (trusting a private CA).
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.25.0"),
    ],
    targets: [
        .target(
            name: "TradersPost",
            dependencies: [],
            path: "Sources/TradersPost"
        ),
        .target(
            name: "TradersPostNIO",
            dependencies: [
                "TradersPost",
                .product(name: "WebSocketKit", package: "websocket-kit"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
            ],
            path: "Sources/TradersPostNIO"
        ),
    ],
    swiftLanguageModes: [.v6]
)
