// swift-tools-version:6.0
// Contract tests of the generated client against the mock of the API in contract/server.js. A package of its own because the
// generated Package.swift is not ours to edit. Run: CONTRACT_BASE_URL=http://127.0.0.1:8089 swift test --package-path ContractTests

import Foundation
import PackageDescription

// A package at a path is known by the name of its directory, which is whatever the repository was cloned as.
let parent = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().lastPathComponent

let package = Package(
    name: "ContractTests",
    platforms: [.macOS(.v12)],
    dependencies: [
        .package(path: ".."),
        // The in-process WebSocket gateway of the streaming tests.
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.65.0"),
    ],
    targets: [
        .testTarget(
            name: "ContractTests",
            dependencies: [
                .product(name: "TradersPost", package: parent),
                .product(name: "TradersPostNIO", package: parent),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOWebSocket", package: "swift-nio"),
            ],
            path: "Tests/ContractTests",
            // The real gateway frames every SDK is tested against: the same file in each, from contract/real-frames.json (bin/dev sdk:frames).
            resources: [.copy("real-frames.json")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
