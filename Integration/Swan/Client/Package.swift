// swift-tools-version: 6.1
// This executable uses the application's current Petrel. Swan has a separate package graph.
import PackageDescription

let package = Package(
    name: "DriveClient",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(path: "../../../Petrel"),
        .package(path: "../../Packages/DriveCore"),
    ],
    targets: [
        .executableTarget(
            name: "DriveRoundTrip",
            dependencies: [
                .product(name: "Petrel", package: "Petrel"),
                .product(name: "DriveCore", package: "DriveCore"),
            ]
        )
    ]
)
