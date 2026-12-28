// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "Channel",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "DriveSwanChannel", targets: ["DriveSwanChannel"]),
    ],
    targets: [
        .target(name: "DriveSwanChannel"),
    ]
)
