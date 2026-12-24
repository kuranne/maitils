// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Maitils",
    platforms: [
        .macOS("27.0"),
    ],
    products: [
        .executable(name: "Maitils", targets: ["MaitilsApp"]),
        .library(name: "MusicActionPlugin", type: .dynamic, targets: ["MusicActionPlugin"]),
        .library(name: "SuperKeyPlugin", type: .dynamic, targets: ["SuperKeyPlugin"]),
        .library(name: "ClipboardPlugin", type: .dynamic, targets: ["ClipboardPlugin"]),
    ],
    dependencies: [
        .package(path: "MaitilsBridgeKit"),
    ],
    targets: [
        .target(
            name: "MusicActionPlugin",
            dependencies: [
                .product(name: "MaitilsBridge", package: "MaitilsBridgeKit"),
            ],
            path: "Sources/Plugins/MusicActionPlugin"
        ),
        .target(
            name: "SuperKeyPlugin",
            dependencies: [
                .product(name: "MaitilsBridge", package: "MaitilsBridgeKit"),
            ],
            path: "Sources/Plugins/SuperKeyPlugin"
        ),
        .target(
            name: "ClipboardPlugin",
            dependencies: [
                .product(name: "MaitilsBridge", package: "MaitilsBridgeKit"),
            ],
            path: "Sources/Plugins/ClipboardPlugin"
        ),
        .executableTarget(
            name: "MaitilsApp",
            dependencies: [
                .product(name: "MaitilsBridge", package: "MaitilsBridgeKit"),
            ],
            path: "Sources/MaitilsApp"
        ),
        .testTarget(
            name: "MaitilsBridgeTests",
            dependencies: [
                .product(name: "MaitilsBridge", package: "MaitilsBridgeKit"),
            ],
            path: "Tests/MaitilsBridgeTests"
        ),
    ]
)
