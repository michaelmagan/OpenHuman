// swift-tools-version:6.0

import PackageDescription

// The upstream SwiftSoup 2.14.1 manifest without its profiling tool and test targets. See README.md.
let package = Package(
    name: "SwiftSoup",
    // Xcode 27's macOS SDK supports deployment targets starting at macOS 12.
    platforms: [.macOS(.v12), .iOS(.v13), .tvOS(.v13), .watchOS(.v6)],
    products: [
        .library(name: "SwiftSoup", targets: ["SwiftSoup"])
    ],
    targets: [
        .target(
            name: "SwiftSoup",
            path: "Sources")
    ]
)
