// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Maitils",
    platforms: [
        .macOS("27.0"),
    ],
    products: [
        .executable(name: "Maitils", targets: ["MaitilsApp"]),
    ],
    dependencies: [
        .package(path: "MaitilsBridgeKit"),
    ],
    targets: [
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
