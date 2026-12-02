// swift-tools-version: 5.9
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "flutter_watch_os_connectivity",
    platforms: [
        .iOS("13.0")
    ],
    products: [
        .library(name: "flutter-watch-os-connectivity", targets: ["flutter_watch_os_connectivity"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework")
    ],
    targets: [
        .target(
            name: "flutter_watch_os_connectivity",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework")
            ]
        )
    ]
)
