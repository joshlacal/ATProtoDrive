// swift-tools-version: 6.1
// This executable uses the application's current Petrel. Swan has a separate package graph.
import PackageDescription

let package = Package(
    name: "DriveClient",
    platforms: [.macOS(.v15)],
    dependencies: [.package(url: "https://github.com/joshlacal/Petrel.git", revision: "fdfb032a8dfb4ebeda4d48d53e92161d0e4f63f3")],
    targets: [
        .executableTarget(
            name: "DriveRoundTrip",
            dependencies: [.product(name: "Petrel", package: "Petrel")]
        )
    ]
)
