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
        // The SHA-256 of the OAuth code challenge where CryptoKit is not part of the platform.
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.0.0"),
        // Only the tests: the in-process WebSocket gateway of the streaming tests.
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.65.0"),
    ],
    targets: [
        .target(
            name: "TradersPost",
            dependencies: [
                .product(name: "WebSocketKit", package: "websocket-kit", condition: .when(platforms: [.linux])),
                .product(name: "NIOSSL", package: "swift-nio-ssl", condition: .when(platforms: [.linux])),
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux, .windows, .android])),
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
            // The vectors of the OAuth helpers (PKCE pair, scopes, redirects), from contract/oauth-vectors.json.
            resources: [.copy("real-frames.json"), .copy("oauth-vectors.json")]
        ),
        // The runnable examples: the README quick start, a dry run, another environment and the two streams. CI compiles them and never runs
        // them: swift build --target QuickstartExample --target DryRunOrderExample --target AnotherEnvironmentExample --target StreamOrdersExample --target StreamQuotesExample --target OAuthSignInExample
        .executableTarget(
            name: "QuickstartExample",
            dependencies: ["TradersPost"],
            path: "Examples/Quickstart"
        ),
        .executableTarget(
            name: "DryRunOrderExample",
            dependencies: ["TradersPost"],
            path: "Examples/DryRunOrder"
        ),
        .executableTarget(
            name: "AnotherEnvironmentExample",
            dependencies: ["TradersPost"],
            path: "Examples/AnotherEnvironment"
        ),
        .executableTarget(
            name: "StreamOrdersExample",
            dependencies: ["TradersPost"],
            path: "Examples/StreamOrders"
        ),
        .executableTarget(
            name: "StreamQuotesExample",
            dependencies: ["TradersPost"],
            path: "Examples/StreamQuotes"
        ),
        .executableTarget(
            name: "OAuthSignInExample",
            dependencies: ["TradersPost"],
            path: "Examples/OAuthSignIn"
        ),
    ],
    swiftLanguageModes: [.v6]
)
