// swift-tools-version: 6.1
// This executable uses the application's current Petrel. Swan has a separate package graph.
import PackageDescription

let package = Package(
    name: "DriveClient",
    platforms: [.macOS(.v15)],
    dependencies: [.package(url: "https://github.com/joshlacal/Petrel.git", revision: "dedde3776793ac5ad664b51c071b0cd75d3321d1")],
    targets: [
        .executableTarget(
            name: "DriveRoundTrip",
            dependencies: [.product(name: "Petrel", package: "Petrel")]
        )
    ]
)
