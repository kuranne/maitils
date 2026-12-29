// swift-tools-version: 6.0
import PackageDescription

let rustStaticLib = "\(Context.packageDirectory)/../../../target/release/libmaitils_ffi.a"

let package = Package(
    name: "MaitilsBridgeKit",
    platforms: [
        .macOS("27.0"),
    ],
    products: [
        .library(name: "MaitilsBridge", type: .dynamic, targets: ["MaitilsBridge"]),
    ],
    targets: [
        .target(
            name: "CMaitilsFFI",
            path: "Sources/CMaitilsFFI",
            publicHeadersPath: "include"
        ),
        .target(
            name: "MaitilsMenuBarShim",
            path: "Sources/MaitilsMenuBarShim",
            publicHeadersPath: "include"
        ),
        .target(
            name: "MaitilsBridge",
            dependencies: ["CMaitilsFFI", "MaitilsMenuBarShim"],
            path: "Sources/MaitilsBridge",
            linkerSettings: [
                .unsafeFlags([rustStaticLib]),
            ]
        ),
    ]
)
