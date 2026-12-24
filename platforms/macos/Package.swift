// swift-tools-version: 6.0
import PackageDescription

let rustStaticLib = "\(Context.packageDirectory)/../../target/release/libmaitils_ffi.a"

let package = Package(
    name: "Maitils",
    platforms: [
        .macOS("27.0"),
    ],
    products: [
        .executable(name: "Maitils", targets: ["MaitilsApp"]),
        .library(name: "MaitilsBridge", targets: ["MaitilsBridge"]),
    ],
    targets: [
        .target(
            name: "CMaitilsFFI",
            path: "Sources/CMaitilsFFI",
            publicHeadersPath: "include"
        ),
        .target(
            name: "MaitilsBridge",
            dependencies: ["CMaitilsFFI"],
            path: "Sources/MaitilsBridge",
            linkerSettings: [
                .unsafeFlags([rustStaticLib]),
            ]
        ),
        .executableTarget(
            name: "MaitilsApp",
            dependencies: ["MaitilsBridge"],
            path: "Sources/MaitilsApp",
            linkerSettings: [
                .unsafeFlags([rustStaticLib]),
            ]
        ),
        .testTarget(
            name: "MaitilsBridgeTests",
            dependencies: ["MaitilsBridge"],
            path: "Tests/MaitilsBridgeTests"
        ),
    ]
)
