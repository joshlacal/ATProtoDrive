// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "DriveCore",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "DriveCore", targets: ["DriveCore"]),
        .library(name: "DriveCoreTestFixtures", targets: ["DriveCoreTestFixtures"]),
    ],
    dependencies: [
        .package(path: "../../DriveLabyrinth"),
        .package(path: "../../../Petrel"),
    ],
    targets: [
        .target(
            name: "DriveCore",
            dependencies: [
                .product(name: "DriveLabyrinth", package: "DriveLabyrinth"),
                .product(name: "Petrel", package: "Petrel"),
                .product(name: "PetrelGroups", package: "Petrel"),
            ]
        ),
        .target(
            name: "DriveCoreTestFixtures"
        ),
    ]
)
