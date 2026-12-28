// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "DriveLabyrinth",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "DriveLabyrinth", targets: ["DriveLabyrinth"]),
    ],
    targets: [
        .systemLibrary(
            name: "DriveLabyrinth",
            path: "include"
        ),
    ]
)
