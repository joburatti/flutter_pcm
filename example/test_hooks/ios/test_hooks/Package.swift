// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "test_hooks",
    platforms: [
        .iOS("15.0")
    ],
    products: [
        .library(name: "test-hooks", targets: ["test_hooks"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework")
    ],
    targets: [
        .target(
            name: "test_hooks",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework")
            ],
            linkerSettings: [
                .linkedFramework("AVFoundation")
            ]
        )
    ]
)
