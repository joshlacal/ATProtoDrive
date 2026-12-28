import FileProvider
import Foundation
import XCTest
@testable import ATProtoDrive
@testable import DriveCore
import DriveCoreTestFixtures

/// Opt-in file-system work. The input, sandbox, recovered files and archive
/// are all temporary. The recovery sample contains only fixed, public test
/// data and a public fixture code. Real recovery codes never enter attachments.
final class DriveScaleTests: XCTestCase {
    @MainActor
    func testStandaloneRecoverySample() async throws {
        let source = try DriveTestDirectory()
        defer { source.cleanUp() }
        try await attachRecoverySample(source, storage: source.disk, name: "Public standalone recovery fixture")
    }

    /// A backup of a storage v3 drive opens in the same tool.
    @MainActor
    func testStandaloneRecoverySampleFromV3() async throws {
        let source = try DriveTestDirectory()
        defer { source.cleanUp() }
        let drive = try DriveV3Desk(DriveV3FakeHost(), in: source.root).storage()
        _ = try await drive.create(recoveryCode: DriveSpaceCipher.generateRecoveryCode())
        try await attachRecoverySample(source, storage: drive, name: "Public standalone recovery fixture v3")
    }

    @MainActor
    private func attachRecoverySample(_ source: DriveTestDirectory, storage: any DriveStorage, name: String) async throws {
        let root = source.root.appendingPathComponent("Public sample")
        _ = try source.file("Public sample/Notes.txt", bytes: Data("First version".utf8))
        _ = try source.file("Public sample/Hidden/Retired.txt", bytes: Data("Trashed".utf8))
        _ = try source.file("Public sample/Été – 京都.txt", bytes: Data("Winter".utf8))
        _ = try source.file("Public sample/.empty", bytes: Data())
        try DiskDriveStorage.makePrivateDirectory(root.appendingPathComponent("Subfolder"))
        var data = Data(repeating: 0x52, count: 2 * DriveFormat.blockSize)
        data.append(Data("Final block".utf8))
        let binary = try source.file("Public sample/Subfolder/Data.bin", bytes: data)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_612_345_678)],
                                              ofItemAtPath: binary.path)

        let imported = try await DriveFiles.importItems([root], into: nil, catalog: storage.load(), storage: storage).catalog
        var catalog = imported
        let retired = try XCTUnwrap(catalog.items.values.first { $0.name == "Hidden" })
        let note = try XCTUnwrap(catalog.items.values.first { $0.name == "Notes.txt" })
        try catalog.trash([retired.id])
        catalog = try await storage.save(catalog, replacing: imported)
        let current = try await DriveFiles.text("Updated", named: note.name, parent: note.parent, catalog: catalog,
                                                storage: storage, replacing: note.id)
        let file = try await DriveArchive.export(.drive(current.catalog, storage), code: DriveArchiveFixture.publicCode,
                                                 to: source.root)
        let verified = try await DriveArchive.inspect(file, code: DriveArchiveFixture.publicCode)
        XCTAssertEqual(verified.count, 8)
        let sample = XCTAttachment(data: try Data(contentsOf: file), uniformTypeIdentifier: "public.data")
        sample.name = name
        sample.lifetime = .keepAlways
        add(sample)
    }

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
        XCTAssertEqual(try catalog.blocks().count, count + parts + 1)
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

    func testLargeCatalogMultiPageWorkingSetEnumeration() async throws {
        let scale = ProcessInfo.processInfo.environment["ATPROTODRIVE_SCALE"]
        let full = scale == "full"
        let folderCount = full ? 1_000 : 250
        let filesPerFolder = 4
        let expectedTotal = folderCount * (1 + filesPerFolder)

        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        var catalog = DriveCatalog()
        let empty = DriveVersion(size: 0, blocks: [])
        var folderIDs: [UUID] = []
        folderIDs.reserveCapacity(folderCount)
        for f in 0..<folderCount {
            let folderID = try catalog.createFolder(named: "Folder-\(f)", parent: nil)
            folderIDs.append(folderID)
            for i in 0..<filesPerFolder {
                try catalog.insert(DriveItem(parent: folderID, name: "File-\(f)-\(i).txt", kind: .file, versions: [empty]))
            }
        }
        _ = try await dir.disk.save(catalog)

        let stateRoot = dir.root.appendingPathComponent("SyncState")
        let configStore = DriveSharedConfigStore(root: stateRoot)
        let stateStore = DriveDomainStateStore(domainID: "scale-local-drive", root: stateRoot)
        let engine = DriveFileProviderEngine(
            domainID: "scale-local-drive",
            displayName: "Scale Test",
            backend: .local(disk: dir.disk),
            stateStore: stateStore,
            configStore: configStore
        )

        let clock = ContinuousClock()
        let start = clock.now
        var enumerated: [DriveFileProviderItem] = []
        enumerated.reserveCapacity(expectedTotal)
        var offset = 0
        var pageCount = 0
        while true {
            let page = try await engine.enumerateItems(container: .workingSet, pageOffset: offset, pageSize: 200)
            pageCount += 1
            enumerated.append(contentsOf: page.items.compactMap { $0 as? DriveFileProviderItem })
            guard let next = page.nextOffset else { break }
            offset = next
        }
        let elapsed = start.duration(to: clock.now)

        XCTAssertEqual(enumerated.count, expectedTotal)
        XCTAssertGreaterThan(pageCount, 1)

        let folderSet = Set(folderIDs)
        var checkedFolders = 0
        for item in enumerated where folderSet.contains(item.driveItemID) {
            XCTAssertEqual(item.childItemCount?.intValue, filesPerFolder)
            checkedFolders += 1
        }
        XCTAssertEqual(checkedFolders, folderCount)
        XCTAssertLessThan(elapsed, .seconds(full ? 30 : 10))

        let report = "Enumerated \(expectedTotal) items (\(folderCount) folders) across \(pageCount) pages in \(elapsed)"
        let attachment = XCTAttachment(string: report)
        attachment.name = "Working set multi-page enumeration"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
