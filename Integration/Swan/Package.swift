// swift-tools-version: 6.1
// Standalone SwiftPM test package keeping Swan server dependencies out of the macOS app.
import PackageDescription

let package = Package(
    name: "DriveSwan",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/joshlacal/Petrel.git", revision: "d3d352a96c2f6111bd3cbd3166e54ac0105b5dca"),
        .package(path: "../../../Swan"),
        .package(path: "Channel"),
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", exact: "2.25.1"),
        .package(url: "https://github.com/apple/swift-http-types.git", exact: "1.6.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "3.15.1"),
        .package(url: "https://github.com/apple/swift-log.git", from: "1.6.0"),
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.101.3"),
    ],
    targets: [
        .testTarget(
            name: "DriveSwanTests",
            dependencies: [
                .product(name: "SwanTestSupport", package: "Swan"),
                .product(name: "SwanHTTP", package: "Swan"),
                .product(name: "SwanCore", package: "Swan"),
                .product(name: "SwanSQLite", package: "Swan"),
                .product(name: "SwanOAuth", package: "Swan"),
                .product(name: "SwanSpaces", package: "Swan"),
                .product(name: "SwanStorage", package: "Swan"),
                .product(name: "DriveSwanChannel", package: "Channel"),
                .product(name: "Petrel", package: "Petrel"),
                .product(name: "PetrelCrypto", package: "Petrel"),
                .product(name: "HummingbirdTesting", package: "hummingbird"),
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "HTTPTypes", package: "swift-http-types"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "NIOCore", package: "swift-nio"),
            ]
        )
    ]
)
