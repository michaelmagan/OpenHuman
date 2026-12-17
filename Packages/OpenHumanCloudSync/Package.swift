// swift-tools-version: 6.4
import PackageDescription

let crypto: Target.Dependency = .product(name: "Crypto", package: "swift-crypto")

let package = Package(
    name: "OpenHumanCloudSync",
    platforms: [.macOS(.v26), .iOS(.v27)],
    products: [
        .library(name: "OpenHumanCloudSync", targets: ["OpenHumanCloudSync"]),
        .library(name: "OpenHumanCloudSyncTesting", targets: ["OpenHumanCloudSyncTesting"]),
        .library(name: "OpenHumanCloudSyncApple", targets: ["OpenHumanCloudSyncApple"]),
        .library(name: "OpenHumanCloudSyncAdapters", targets: ["OpenHumanCloudSyncAdapters"]),
    ],
    dependencies: [
        .package(path: "../OpenHumanCore"),
        .package(path: "../OpenHumanStore"),
        .package(path: "../OpenHumanMailCore"),
        .package(url: "https://github.com/apple/swift-crypto", exact: "3.15.1"),
    ],
    targets: [
        .target(name: "OpenHumanCloudSync", dependencies: ["OpenHumanCore", crypto]),
        .target(name: "OpenHumanCloudSyncTesting", dependencies: ["OpenHumanCloudSync", "OpenHumanCore"]),
        .target(name: "OpenHumanCloudSyncApple", dependencies: ["OpenHumanCloudSync"]),
        .target(name: "OpenHumanCloudSyncAdapters",
                dependencies: ["OpenHumanCloudSync", "OpenHumanCloudSyncApple", "OpenHumanCore",
                               .product(name: "OpenHumanStore", package: "OpenHumanStore"),
                               .product(name: "MailFeatures", package: "OpenHumanMailCore"),
                               .product(name: "MailTheme", package: "OpenHumanMailCore")]),
        .testTarget(name: "OpenHumanCloudSyncAdaptersTests",
                    dependencies: ["OpenHumanCloudSyncAdapters", "OpenHumanCloudSync", "OpenHumanCloudSyncApple",
                                   "OpenHumanCloudSyncTesting", "OpenHumanCore",
                                   .product(name: "OpenHumanStore", package: "OpenHumanStore"),
                                   .product(name: "OpenHumanStoreTesting", package: "OpenHumanStore"),
                                   .product(name: "MailFeatures", package: "OpenHumanMailCore"),
                                   .product(name: "MailTheme", package: "OpenHumanMailCore")]),
        .testTarget(name: "OpenHumanCloudSyncTests",
                    dependencies: ["OpenHumanCloudSync", "OpenHumanCloudSyncApple", "OpenHumanCloudSyncTesting",
                                   "OpenHumanCore"]),
        .testTarget(name: "OpenHumanCloudSyncAppleTests", dependencies: ["OpenHumanCloudSyncApple", "OpenHumanCloudSync"]),
    ],
    swiftLanguageModes: [.v6]
)
