import Foundation
import XCTest
@testable import ATProtoDrive

/// Opt-in file-system work. The input, sandbox, recovered files and archive
/// are all temporary. The result includes byte counts and phase timings only.
final class DriveScaleTests: XCTestCase {
    @MainActor
    func testLibraryBackupAndFinderRecovery() async throws {
        let scale = ProcessInfo.processInfo.environment["ATPROTODRIVE_SCALE"]
        try XCTSkipUnless(["smoke", "full"].contains(scale))
        let full = scale == "full"
        let count = full ? 2_048 : 64
        let parts = full ? 172 : 5
        let source = try DriveTestDirectory(), output = try DriveTestDirectory()
        defer { source.cleanUp(); output.cleanUp() }
        let library = source.disk
        let root = source.root.appendingPathComponent("Export", isDirectory: true)
        try DiskDriveStorage.makePrivateDirectory(root)
        for index in 0..<count {
            _ = try source.file("Export/Set \(index / 64)/Note \(index).txt", bytes: Data("Public fixture \(index)\n".utf8))
        }
        let movie = try source.file("Export/Long recording.bin", bytes: Data())
        let file = try FileHandle(forWritingTo: movie)
        for n in 0..<parts {
            try file.write(contentsOf: Data(repeating: UInt8(n), count: DriveFormat.blockSize))
        }
        try file.write(contentsOf: Data([0x44, 0x21, 0x05]))
        try file.close()

        let clock = ContinuousClock()
        let start = clock.now
        let imported = try await DriveFiles.importItems([root], into: nil, catalog: DriveCatalog(), storage: library)
        let importedAt = clock.now
        let catalog = try await library.load()
        XCTAssertEqual(imported.catalog, catalog)
        XCTAssertEqual(catalog.items.count, count + count / 64 + 2)
        XCTAssertEqual(try catalog.blockSizes().count, count + parts + 1)
        XCTAssertEqual(DriveQuery(search: "Note ").results(in: catalog).count, count)
        let code = try LabyrinthFrames.generateCode()
        let url = try await DriveArchive.export(.drive(catalog, library), code: code, to: source.root)
        let encryptedAt = clock.now
        let summary = try await DriveArchive.inspect(url, code: code)
        let verifiedAt = clock.now
        XCTAssertEqual(summary.catalog, catalog)
        let destination = try await DriveArchive.extract(url, code: code, verified: summary, to: output.root)
        let extractedAt = clock.now
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        for index in 0..<count {
            let item = destination.appendingPathComponent("Set \(index / 64)/Note \(index).txt")
            XCTAssertEqual(try Data(contentsOf: item), Data("Public fixture \(index)\n".utf8))
        }
        let recovered = try FileHandle(forReadingFrom: destination.appendingPathComponent(movie.lastPathComponent))
        defer { try? recovered.close() }
        for n in 0..<parts {
            XCTAssertEqual(try recovered.read(upToCount: DriveFormat.blockSize), Data(repeating: UInt8(n), count: DriveFormat.blockSize))
        }
        XCTAssertEqual(try recovered.read(upToCount: 8), Data([0x44, 0x21, 0x05]))
        XCTAssertNil(try recovered.read(upToCount: 1))
        let report = """
        Input files \(count + 1), catalog items \(catalog.items.count), bytes \(catalog.byteCount)
        Index bytes \(try catalog.encoded().count), archive bytes \(attributes[.size] ?? "unknown")
        Import \(start.duration(to: importedAt))
        Reload, search, encrypt and read back \(importedAt.duration(to: encryptedAt))
        Independent verification \(encryptedAt.duration(to: verifiedAt))
        Revalidate and extract to Finder \(verifiedAt.duration(to: extractedAt))
        Compare all content \(extractedAt.duration(to: clock.now))
        """
        let attachment = XCTAttachment(string: report)
        attachment.name = "Drive transfer \(full ? "full" : "smoke")"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
