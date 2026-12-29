import AppKit
import Foundation
import Testing
@testable import ATProtoDrive

struct DriveTestDirectory {
    let root: URL
    var disk: DiskDriveStorage { DiskDriveStorage(root: root.appendingPathComponent("Library")) }

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("atd-test-\(UUID().uuidString)", isDirectory: true)
        try DiskDriveStorage.makePrivateDirectory(root)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }

    func file(_ name: String, bytes: Data) throws -> URL {
        let url = root.appendingPathComponent(name)
        try DiskDriveStorage.makePrivateDirectory(url.deletingLastPathComponent())
        try bytes.write(to: url)
        return url
    }
}

@Suite("Drive library")
struct DriveLibraryTests {
    @Test func folderCyclesMissingParentsAndDuplicateNamesFailAtomically() throws {
        var catalog = DriveCatalog()
        let parent = try catalog.createFolder(named: "Café", parent: nil)
        let child = try catalog.createFolder(named: "Resources", parent: parent)
        let sibling = try catalog.createFolder(named: "Resources", parent: nil)
        let original = catalog
        #expect(throws: DriveError.invalidLocation) { try catalog.move([parent], into: child) }
        #expect(throws: DriveError.invalidLocation) { try catalog.move([child], into: UUID()) }
        #expect(throws: DriveError.duplicateName) { try catalog.move([child], into: nil) }
        #expect(throws: DriveError.duplicateName) { try catalog.rename(sibling, to: "CAFE\u{301}") }
        #expect(catalog == original)
        try catalog.move([child, parent], into: sibling)
        #expect(catalog.items[child]?.parent == parent)
        #expect(catalog.items[parent]?.parent == sibling)
    }

    @Test(arguments: ["", "   ", ".", "..", "/tmp/new", "../name", "a:b", "a\nb", "a\u{0}b", String(repeating: "é", count: 128)])
    func invalidNames(_ name: String) throws {
        #expect(throws: DriveError.invalidName) { try DriveFormat.validate(name: name) }
    }

    @Test func duplicateNamingHandlesHugeExtensionsAndGraphemes() throws {
        let longName = "a." + String(repeating: "b", count: 253)
        let unicodeName = String(repeating: "🍎", count: 62) + ".txt"
        let singleCluster = "e" + String(repeating: "\u{301}", count: 127)
        for name in [longName, unicodeName, singleCluster] {
            var taken = Set([DriveFormat.nameKey(name)])
            for n in 2...12 {
                let copy = try DriveCatalog.uniqueName(name, excluding: taken)
                try DriveFormat.validate(name: copy)
                #expect(copy.contains(" (\(n))"))
                if name == unicodeName { #expect(copy.hasSuffix(".txt")) }
                #expect(taken.insert(DriveFormat.nameKey(copy)).inserted)
            }
        }
    }

    @Test func trashKeepsHierarchyAndRestoresWithoutOverwriting() throws {
        var catalog = DriveCatalog()
        let folder = try catalog.createFolder(named: "Plans", parent: nil)
        let child = try catalog.createFolder(named: "Drafts", parent: folder)
        let hidden = try catalog.createFolder(named: "Old", parent: child)
        try catalog.trash([hidden])
        try catalog.trash([child, folder])
        let nested = try #require(catalog.items[child])
        #expect(catalog.isTrashed(nested))
        #expect(nested.trashedAt == nil)
        #expect(throws: DriveError.invalidLocation) { try catalog.createFolder(named: "New", parent: child) }
        let fresh = try catalog.createFolder(named: "Plans", parent: nil)
        try catalog.restore([folder])
        #expect(catalog.items[fresh]?.name == "Plans")
        #expect(catalog.items[folder]?.name == "Plans (2)")
        #expect(catalog.items[child]?.parent == folder)
        #expect(catalog.items[hidden]?.trashedAt != nil)
        #expect(try DriveCatalog.decode(catalog.encoded()) == catalog)
    }

    @Test func twoWindowsCannotOverwriteUnseenChanges() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let left = folder.disk
        let right = folder.disk
        var a = try await left.load()
        var b = try await right.load()
        _ = try a.createFolder(named: "One", parent: nil)
        _ = try b.createFolder(named: "Two", parent: nil)
        let committed = try await left.save(a)
        await #expect(throws: DriveError.conflict) { try await right.save(b) }
        #expect(try await right.load() == committed)
    }

    @Test func nestedImportAndExportPreserveBinaryAndEmptyFiles() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let disk = folder.disk
        let payload = Data(repeating: 0xe1, count: DriveFormat.blockSize * 2 + 31)
        _ = try folder.file("Project/Images/Cover.bin", bytes: payload)
        _ = try folder.file("Project/Empty.txt", bytes: Data())
        try DiskDriveStorage.makePrivateDirectory(folder.root.appendingPathComponent("Project/Empty Folder"))
        let imported = try await DriveFiles.importItems([folder.root.appendingPathComponent("Project")],
                                                        into: nil, catalog: DriveCatalog(), storage: disk)
        let catalog = try await folder.disk.load()
        #expect(catalog == imported.catalog)
        #expect(catalog.items.count == 5)
        #expect(try catalog.blocks().count == 2)
        let output = try await DriveFiles.export(catalog.projection(of: imported.selection), from: disk, to: folder.root)
        #expect(output.lastPathComponent == "Project (2)")
        #expect(try Data(contentsOf: output.appendingPathComponent("Images/Cover.bin")) == payload)
        #expect(try Data(contentsOf: output.appendingPathComponent("Empty.txt")).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: output.appendingPathComponent("Empty Folder").path).isEmpty)
    }

    @Test func importingALinkDoesNotFollowItOrPublishPartialContent() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let file = try folder.file("sample.txt", bytes: Data([1]))
        let link = folder.root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        await #expect(throws: DriveError.unsupportedFile) {
            try await DriveFiles.importItems([file, link], into: nil, catalog: DriveCatalog(), storage: folder.disk)
        }
        #expect(try await folder.disk.load().items.isEmpty)
    }

    @Test func oldVersionCanBecomeCurrentAndSharingOnlyIncludesTheSelectedVersion() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let disk = folder.disk
        let first = try await DriveFiles.text("one", named: "notes.txt", parent: nil, catalog: DriveCatalog(), storage: disk)
        let id = try #require(first.selection.first)
        let version = try #require(first.catalog.items[id]?.current)
        var draft = try await DriveFiles.text("two", named: "notes.txt", parent: nil, catalog: first.catalog,
                                              storage: disk, replacing: id).catalog
        _ = try draft.createFolder(named: "Private", parent: nil)
        try draft.star([id], value: true)
        try draft.restoreVersion(version.id, of: id)
        let saved = try await disk.save(draft)
        #expect(saved.items[id]?.versions.count == 3)
        let shared = try saved.projection(of: [id])
        #expect(shared.items.count == 1)
        #expect(shared.items[id]?.starred == false)
        #expect(shared.items[id]?.versions.count == 1)
        let current = try #require(shared.items[id]?.current)
        #expect(current.id != version.id)
        #expect(try await DriveFiles.read(current, from: disk, maximum: 10) == Data("one".utf8))
    }

    @Test func corruptedContentNeverBecomesAnExport() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let disk = folder.disk
        let saved = try await DriveFiles.text("original", named: "all.txt", parent: nil, catalog: DriveCatalog(), storage: disk)
        let key = try #require(saved.catalog.items.values.first?.current?.blocks?.first)
        try Data("tampered".utf8).write(to: await disk.root.appendingPathComponent("Objects/\(key)"))
        await #expect(throws: DriveError.invalidBlock) {
            try await DriveFiles.export(saved.catalog, from: disk, to: folder.root)
        }
        #expect(!FileManager.default.fileExists(atPath: folder.root.appendingPathComponent("all.txt").path))
    }

    @MainActor @Test func boundedThumbnailsCanReadLocalImagesAndIgnoreUntrustedExtensions() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let source = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 900, pixelsHigh: 450,
                                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                                   isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let pixels = try #require(source.bitmapData)
        pixels.update(repeating: 196, count: source.bytesPerPlane)
        let bytes = try #require(source.representation(using: .png, properties: [:]))
        let url = try folder.file("test.png", bytes: bytes)
        let imported = try await DriveFiles.importItems([url], into: nil, catalog: DriveCatalog(), storage: folder.disk)
        let item = try #require(imported.catalog.items.values.first)
        let loader = DriveThumbnails()
        let thumbnail = try await loader.image(item, from: folder.disk)
        #expect(thumbnail?.width == 320)
        #expect(thumbnail?.height == 160)
        var inert = item
        inert.name = "example.svg"
        #expect(!DriveThumbnails.supports(inert))
        let tooLarge = DriveVersion(size: 17 * 1024 * 1024, blocks: [])
        inert.name = "large.jpg"
        inert.versions = [tooLarge]
        #expect(!DriveThumbnails.supports(inert))
    }

    @MainActor @Test func duplicateInRecentAndStarredSavesOneRevisionPerSelection() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let library = DriveLibrary(root: directory.root, isSample: true)
        try await DriveSample.seed(library.disk)
        var catalog = try await library.disk.load()
        let names: Set<String> = ["August checklist.txt", "Site outline.md"]
        let files = catalog.items.values.filter { names.contains($0.name) }
        let ids = Set(files.map(\.id))
        let parents = Set(files.map(\.parent))
        #expect(parents.count == 2)
        try catalog.star(ids, value: true)
        _ = try await library.disk.save(catalog)
        let model = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        await model.load()
        for section in [DriveSection.recent, .starred] {
            model.navigate(to: nil, section: section)
            model.selection = ids
            let revision = model.catalog.revision
            model.duplicate()
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while model.busy != nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            let saved = try await library.disk.load()
            #expect(model.problem == nil)
            #expect(saved.revision == revision + 1)
            #expect(model.selection.isDisjoint(with: ids))
            #expect(model.selection.count == 2)
            #expect(Set(model.selection.compactMap { saved.items[$0] }.map(\.parent)) == parents)
        }
    }

    @Test func duplicateResolvesNamesPerParentWithoutFlatteningResults() throws {
        var catalog = DriveCatalog()
        let a = try catalog.createFolder(named: "A", parent: nil)
        let b = try catalog.createFolder(named: "B", parent: nil)
        let originals = [nil, a, b].map { parent in
            DriveItem(parent: parent, name: "Report.txt", kind: .file,
                      versions: [DriveVersion(size: 0, blocks: []), DriveVersion(size: 0, blocks: [])])
        }
        for item in originals { try catalog.insert(item) }
        _ = try catalog.createFolder(named: "REPORT (2).txt", parent: a)
        try catalog.star([originals[1].id], value: true)
        let before = catalog
        let copies = try catalog.duplicateBesideOriginals(Set(originals.map(\.id)))
        #expect(copies.count == 3)
        #expect(catalog.items.count == before.items.count + 3)
        for original in originals {
            let source = try #require(before.items[original.id])
            let copy = try #require(copies.compactMap { catalog.items[$0] }.first { $0.parent == source.parent })
            #expect(copy.name == (source.parent == a ? "Report (3).txt" : "Report (2).txt"))
            #expect(copy.id != source.id)
            #expect(copy.starred == source.starred)
            #expect(copy.versions == source.versions)
            #expect(catalog.items[source.id] == source)
        }
    }

    @Test func duplicateCopiesOverlappingSubtreesOnceAndSkipsTrash() throws {
        var catalog = DriveCatalog()
        let parent = try catalog.createFolder(named: "Projects", parent: nil)
        let work = try catalog.createFolder(named: "Work", parent: parent)
        let child = try catalog.createFolder(named: "Drafts", parent: work)
        let old = try catalog.createFolder(named: "Old", parent: work)
        _ = try catalog.createFolder(named: "Hidden", parent: old)
        try catalog.trash([old])
        let before = catalog
        #expect(throws: DriveError.missing) { try catalog.duplicateBesideOriginals([child, old]) }
        #expect(catalog == before)
        let copies = try catalog.duplicateBesideOriginals([work, child])
        #expect(copies.count == 1)
        #expect(catalog.items.count == before.items.count + 2)
        let copy = try #require(copies.first.flatMap { catalog.items[$0] })
        #expect(copy.name == "Work (2)" && copy.parent == parent)
        #expect(catalog.items.values.contains { $0.parent == copy.id && $0.name == "Drafts" && $0.id != child })
    }

    @Test func projectionResolvesCollidingNamesWithoutSharingOtherFolders() throws {
        var catalog = DriveCatalog()
        let first = try catalog.createFolder(named: "A", parent: nil)
        let second = try catalog.createFolder(named: "B", parent: nil)
        let name = String(repeating: "ü", count: 125) + ".png"
        let left = try catalog.createFolder(named: name, parent: first)
        let right = try catalog.createFolder(named: name, parent: second)
        let shared = try catalog.projection(of: [left, right])
        #expect(shared.items.count == 2)
        #expect(shared.items.values.allSatisfy { $0.name.utf8.count <= 255 && $0.parent == nil })
        #expect(shared.items.values.contains { $0.name.hasSuffix(" (2).png") })
    }

    @Test func exportRejectsAmplificationBombBeforeCreatingOutput() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let destination = folder.root.appendingPathComponent("Export", isDirectory: true)
        try DiskDriveStorage.makePrivateDirectory(destination)
        let block = Data(repeating: 0x42, count: DriveFormat.blockSize)
        let key = try await folder.disk.store(block)
        let refs = 200
        let expanded = Int64(refs) * Int64(DriveFormat.blockSize)
        var catalog = DriveCatalog()
        let item = DriveItem(
            name: "bomb.bin",
            kind: .file,
            versions: [DriveVersion(size: expanded, blocks: Array(repeating: key, count: refs))]
        )
        try catalog.insert(item)
        #expect(throws: DriveError.expansionLimitExceeded) { try catalog.validate() }
        await #expect(throws: DriveError.expansionLimitExceeded) {
            try await DriveFiles.export(catalog, from: folder.disk, to: destination)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
    }

    @Test func exportRejectsCatalogExceedingHardExpandedByteCeiling() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let destination = folder.root.appendingPathComponent("Export", isDirectory: true)
        try DiskDriveStorage.makePrivateDirectory(destination)
        let count = Int(DriveFormat.maximumExpandedBytes / Int64(DriveFormat.blockSize)) + 1
        let blocks = (0..<count).map { index -> String in
            let hex = String(index, radix: 16)
            return String(repeating: "0", count: 64 - hex.count) + hex
        }
        let expanded = Int64(count) * Int64(DriveFormat.blockSize)
        var catalog = DriveCatalog()
        let item = DriveItem(
            name: "huge.bin",
            kind: .file,
            versions: [DriveVersion(size: expanded, blocks: blocks)]
        )
        try catalog.insert(item)
        #expect(throws: DriveError.expansionLimitExceeded) { try catalog.validate() }
        await #expect(throws: DriveError.expansionLimitExceeded) {
            try await DriveFiles.export(catalog, from: folder.disk, to: destination)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
    }

    @Test func exportAllowsSmallRepeatedBlocksUnderBaselineFloor() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let destination = folder.root.appendingPathComponent("Export", isDirectory: true)
        try DiskDriveStorage.makePrivateDirectory(destination)
        let block = Data(repeating: 0x11, count: DriveFormat.blockSize)
        let key = try await folder.disk.store(block)
        let refs = 20
        let expanded = Int64(refs) * Int64(DriveFormat.blockSize)
        #expect(expanded < DriveFormat.expansionBaselineBytes)
        var catalog = DriveCatalog()
        let item = DriveItem(
            name: "padded.bin",
            kind: .file,
            versions: [DriveVersion(size: expanded, blocks: Array(repeating: key, count: refs))]
        )
        try catalog.insert(item)
        let output = try await DriveFiles.export(catalog, from: folder.disk, to: destination)
        let attributes = try FileManager.default.attributesOfItem(atPath: output.path)
        #expect((attributes[.size] as? NSNumber)?.int64Value == expanded)
    }

    @Test func exportPreflightFreeSpaceCheckRejectsBeforeCreatingStagingDirectory() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let destination = folder.root.appendingPathComponent("Export", isDirectory: true)
        try DiskDriveStorage.makePrivateDirectory(destination)
        let saved = try await DriveFiles.text("hello", named: "note.txt", parent: nil, catalog: DriveCatalog(), storage: folder.disk)
        let required = Int64(5) + DriveFormat.exportFreeSpaceHeadroomBytes
        let available = required - 1
        await #expect(throws: DriveError.insufficientDiskSpace(required: required, available: available)) {
            try await DriveFiles.export(
                saved.catalog,
                from: folder.disk,
                to: destination,
                availableSpace: { _ in available }
            )
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
    }

    @Test func thumbnailsCoalesceConcurrentReadsAndKeepWorkAliveUntilLastCallerCancels() async throws {
        let png = try Self.makePNGData(width: 120, height: 80, fill: 180)
        let key = DriveFormat.digest(png)
        let version = DriveVersion(size: Int64(png.count), blocks: [key])
        let storage = GatedDriveReadable(blocks: [key: png], gated: true)
        let loader = DriveThumbnails()

        let first = Task {
            try await loader.image(version: version, fileExtension: "png", from: storage)
        }
        await storage.waitForReadStart()

        let second = Task {
            try await loader.image(version: version, fileExtension: "png", from: storage)
        }
        try await Task.sleep(for: .milliseconds(25))
        #expect(await storage.readCount == 1)

        first.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await first.value
        }
        #expect(await storage.cancelledReads == 0)

        await storage.releaseAll()
        let rendered = try await second.value
        #expect(rendered?.width == 120)
        #expect(rendered?.height == 80)
        #expect(await storage.readCount == 1)
    }

    @Test func thumbnailsCancelUnderlyingReadWhenFinalCallerCancels() async throws {
        let png = try Self.makePNGData(width: 96, height: 64, fill: 140)
        let key = DriveFormat.digest(png)
        let version = DriveVersion(size: Int64(png.count), blocks: [key])
        let storage = GatedDriveReadable(blocks: [key: png], gated: true)
        let loader = DriveThumbnails()

        let first = Task {
            try await loader.image(version: version, fileExtension: "png", from: storage)
        }
        await storage.waitForReadStart()

        let second = Task {
            try await loader.image(version: version, fileExtension: "png", from: storage)
        }
        try await Task.sleep(for: .milliseconds(25))
        #expect(await storage.readCount == 1)

        first.cancel()
        second.cancel()

        await storage.waitForCancellation()
        await #expect(throws: CancellationError.self) {
            _ = try await first.value
        }
        await #expect(throws: CancellationError.self) {
            _ = try await second.value
        }
        #expect(await storage.cancelledReads == 1)

        // Subsequent request after full cancellation starts fresh and succeeds.
        await storage.releaseAll()
        let retry = try await loader.image(version: version, fileExtension: "png", from: storage)
        #expect(retry?.width == 96)
        #expect(retry?.height == 64)
        #expect(await storage.readCount == 2)
    }

    @Test func hasCachedImageCompletesWithoutWaitingBehindInProgressDecode() async throws {
        let pngA = try Self.makePNGData(width: 32, height: 32, fill: 64)
        let pngB = try Self.makePNGData(width: 48, height: 48, fill: 210)
        let keyA = DriveFormat.digest(pngA)
        let keyB = DriveFormat.digest(pngB)
        let versionA = DriveVersion(size: Int64(pngA.count), blocks: [keyA])
        let versionB = DriveVersion(size: Int64(pngB.count), blocks: [keyB])
        let itemA = DriveItem(parent: nil, name: "a.png", kind: .file, versions: [versionA])
        let storage = GatedDriveReadable(blocks: [keyA: pngA, keyB: pngB], gated: false)

        let decodeStarted = DispatchSemaphore(value: 0)
        let allowFinish = DispatchSemaphore(value: 0)
        let loader = DriveThumbnails(decoder: { data, maxSide in
            if data == pngB {
                decodeStarted.signal()
                _ = allowFinish.wait(timeout: .now() + .seconds(5))
            }
            return DriveThumbnails.decodeThumbnail(from: data, maxPixelSize: maxSide)
        })

        let cachedA = try await loader.image(version: versionA, fileExtension: "png", from: storage)
        #expect(cachedA != nil)
        #expect(await loader.hasCachedImage(for: itemA))

        let slowTask = Task {
            try await loader.image(version: versionB, fileExtension: "png", from: storage)
        }
        let started = await Task.detached {
            decodeStarted.wait(timeout: .now() + .seconds(5)) == .success
        }.value
        #expect(started)

        // Must complete immediately while item B is still blocked inside ImageIO decoding.
        #expect(await loader.hasCachedImage(for: itemA))

        allowFinish.signal()
        let renderedB = try await slowTask.value
        #expect(renderedB?.width == 48)
    }

    private static func makePNGData(width: Int, height: Int, fill: UInt8) throws -> Data {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let pixels = try #require(rep.bitmapData)
        pixels.update(repeating: fill, count: rep.bytesPerPlane)
        return try #require(rep.representation(using: .png, properties: [:]))
    }
}

private actor GatedDriveReadable: DriveReadable {
    private let blocks: [String: Data]
    private var gated: Bool
    private(set) var readCount = 0
    private(set) var cancelledReads = 0
    private var readStartedWaiters: [CheckedContinuation<Void, Never>] = []
    private var cancelWaiters: [CheckedContinuation<Void, Never>] = []
    private var pendingReads: [UUID: CheckedContinuation<Void, Error>] = [:]

    init(blocks: [String: Data], gated: Bool) {
        self.blocks = blocks
        self.gated = gated
    }

    func get(_ block: DriveBlock) async throws -> Data {
        readCount += 1
        let waiters = readStartedWaiters
        readStartedWaiters.removeAll()
        for waiter in waiters { waiter.resume() }

        if gated {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled {
                        recordCancellation()
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    if !gated {
                        continuation.resume()
                        return
                    }
                    pendingReads[id] = continuation
                }
            } onCancel: {
                Task { await self.cancelPendingRead(id: id) }
            }
        }

        try Task.checkCancellation()
        guard let data = blocks[block.key] else { throw DriveError.invalidBlock }
        return data
    }

    func waitForReadStart() async {
        if readCount > 0 { return }
        await withCheckedContinuation { continuation in
            readStartedWaiters.append(continuation)
        }
    }

    func waitForCancellation() async {
        if cancelledReads > 0 { return }
        await withCheckedContinuation { continuation in
            cancelWaiters.append(continuation)
        }
    }

    func releaseAll() {
        gated = false
        let pending = Array(pendingReads.values)
        pendingReads.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }

    private func cancelPendingRead(id: UUID) {
        if let continuation = pendingReads.removeValue(forKey: id) {
            recordCancellation()
            continuation.resume(throwing: CancellationError())
        }
    }

    private func recordCancellation() {
        cancelledReads += 1
        let waiters = cancelWaiters
        cancelWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}
