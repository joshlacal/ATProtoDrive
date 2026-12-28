// swift-tools-version: 6.1
// This executable uses the application's current Petrel via DriveCore. Swan has a separate package graph.
import PackageDescription

let package = Package(
    name: "DriveClient",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(path: "../../../Packages/DriveCore"),
        .package(path: "../../../../Petrel"),
        .package(path: "../Channel"),
    ],
    targets: [
        .executableTarget(
            name: "DriveRoundTrip",
            dependencies: [
                .product(name: "DriveCore", package: "DriveCore"),
                .product(name: "DriveCoreTestFixtures", package: "DriveCore"),
                .product(name: "DriveSwanChannel", package: "Channel"),
                .product(name: "Petrel", package: "Petrel"),
                .product(name: "PetrelGroups", package: "Petrel"),
            ]
        )
    ]
)
