// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DriveCore",
    platforms: [
        .macOS(.v15),
    ],
    products: [
        .library(
            name: "DriveCore",
            targets: ["DriveCore"]
        ),
        .library(
            name: "DriveBackgroundSync",
            targets: ["DriveBackgroundSync"]
        ),
    ],
    dependencies: [
        .package(path: "../../../Petrel"),
    ],
    targets: [
        .systemLibrary(
            name: "CDriveLabyrinth",
            path: "Sources/CDriveLabyrinth"
        ),
        .target(
            name: "DriveCore",
            dependencies: [
                "CDriveLabyrinth",
                .product(name: "Petrel", package: "Petrel"),
            ]
        ),
        .target(
            name: "DriveBackgroundSync",
            dependencies: [
                "DriveCore",
            ]
        ),
    ]
)
