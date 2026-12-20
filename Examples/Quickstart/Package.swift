// swift-tools-version:6.0
// The README quick start and the streaming example, compiled by CI against the generated package (swift build only, it is never run). A package of its own
// because the generated Package.swift is not ours to edit. Build: swift build --package-path Examples/Quickstart

import Foundation
import PackageDescription

// A package at a path is known by the name of its directory, which is whatever the repository was cloned as.
let parent = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().lastPathComponent

let package = Package(
    name: "Quickstart",
    platforms: [.macOS(.v12)],
    dependencies: [
        .package(path: "../.."),
    ],
    targets: [
        .executableTarget(
            name: "Quickstart",
            dependencies: [.product(name: "TradersPost", package: parent)],
            path: "Sources/Quickstart"
        ),
        .executableTarget(
            name: "Stream",
            dependencies: [
                .product(name: "TradersPost", package: parent),
                .product(name: "TradersPostNIO", package: parent, condition: .when(platforms: [.linux])),
            ],
            path: "Sources/Stream"
        ),
    ],
    swiftLanguageModes: [.v6]
)
