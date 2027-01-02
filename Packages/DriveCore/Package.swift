// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DriveCore",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [
        .library(name: "DriveCore", targets: ["DriveCore"]),
        .library(name: "DriveCoreTestFixtures", targets: ["DriveCoreTestFixtures"]),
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
                .product(name: "PetrelGroups", package: "Petrel"),
            ]
        ),
        .target(
            name: "DriveCoreTestFixtures"
        ),
    ]
)
