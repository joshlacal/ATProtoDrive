import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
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

    @Test func thumbnailSupportIncludesPDFVideoAndOfficeAndRendersPDFAndVideo() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }

        let sampleVersion = DriveVersion(size: 1024, blocks: [])
        #expect(DriveThumbnails.supports(version: sampleVersion, fileExtension: "pdf"))
        #expect(DriveThumbnails.supports(version: sampleVersion, fileExtension: "mp4"))
        #expect(DriveThumbnails.supports(version: sampleVersion, fileExtension: "mov"))
        #expect(DriveThumbnails.supports(version: sampleVersion, fileExtension: "docx"))
        #expect(DriveThumbnails.supports(version: sampleVersion, fileExtension: "xlsx"))
        #expect(DriveThumbnails.supports(version: sampleVersion, fileExtension: "pptx"))
        #expect(DriveThumbnails.supports(version: sampleVersion, fileExtension: "pages"))
        #expect(DriveThumbnails.supports(version: sampleVersion, fileExtension: "numbers"))
        #expect(DriveThumbnails.supports(version: sampleVersion, fileExtension: "key"))
        #expect(!DriveThumbnails.supports(version: sampleVersion, fileExtension: "svg"))
        #expect(!DriveThumbnails.supports(version: DriveVersion(size: 17 * 1024 * 1024, blocks: []), fileExtension: "pdf"))

        let pdfData = try Self.makeTestPDFData(width: 400, height: 200)
        let pdfURL = try folder.file("report.pdf", bytes: pdfData)
        let pdfImported = try await DriveFiles.importItems([pdfURL], into: nil, catalog: DriveCatalog(), storage: folder.disk)
        let pdfItem = try #require(pdfImported.catalog.items.values.first)

        let loader = DriveThumbnails()
        let pdfThumb = try await loader.image(pdfItem, from: folder.disk)
        #expect(pdfThumb != nil)
        #expect((pdfThumb?.width ?? 0) == 320)
        #expect((pdfThumb?.height ?? 0) == 160)
        #expect(await loader.hasCachedImage(for: pdfItem))

        // Corrupted PDF must return nil cleanly without throwing.
        let badPDFURL = try folder.file("broken.pdf", bytes: Data("not-a-pdf".utf8))
        let badImported = try await DriveFiles.importItems([badPDFURL], into: nil, catalog: DriveCatalog(), storage: folder.disk)
        let badItem = try #require(badImported.catalog.items.values.first)
        #expect(try await loader.image(badItem, from: folder.disk) == nil)

        // Video poster frame generation.
        let mp4Data = try await Self.makeTestMP4Data(in: folder.root)
        let mp4URL = try folder.file("clip.mp4", bytes: mp4Data)
        let mp4Imported = try await DriveFiles.importItems([mp4URL], into: nil, catalog: DriveCatalog(), storage: folder.disk)
        let mp4Item = try #require(mp4Imported.catalog.items.values.first)
        let videoThumb = try await loader.image(mp4Item, from: folder.disk)
        #expect(videoThumb != nil)
        #expect((videoThumb?.width ?? 0) > 0)
        #expect((videoThumb?.height ?? 0) > 0)
    }

    @Test func onlineOnlyThumbnailsDeduplicateCacheBoundConcurrencyAndCancelCleanly() async throws {
        let storage = OnlineOnlyThumbnailStorage(delay: .milliseconds(40))
        let pdfData = try Self.makeTestPDFData(width: 320, height: 240)
        let key = DriveFormat.digest(pdfData)
        await storage.seed(key: key, data: pdfData)

        let versionA = DriveVersion(size: Int64(pdfData.count), blocks: [key])
        let versionB = DriveVersion(size: Int64(pdfData.count), blocks: [key])
        let itemA = DriveItem(name: "first.pdf", kind: .file, versions: [versionA])
        let itemB = DriveItem(name: "copy.pdf", kind: .file, versions: [versionB])

        let loader = DriveThumbnails(maxConcurrentFetches: 2)

        // Concurrent requests for identical blocks deduplicate to a single storage read.
        async let firstThumb = loader.image(itemA, from: storage)
        async let secondThumb = loader.image(itemB, from: storage)
        let (a, b) = try await (firstThumb, secondThumb)
        #expect(a != nil && b != nil)
        #expect(await storage.readCount == 1)

        // Subsequent request hits the in-memory cache with zero additional storage reads.
        let cached = try await loader.image(itemA, from: storage)
        #expect(cached != nil)
        #expect(await storage.readCount == 1)

        // Bounded concurrency across 5 distinct versions never exceeds maxConcurrentFetches (2).
        var distinctItems: [DriveItem] = []
        for idx in 0..<5 {
            let data = try Self.makeTestPDFData(width: CGFloat(200 + idx * 10), height: 150)
            let blockKey = DriveFormat.digest(data)
            await storage.seed(key: blockKey, data: data)
            let ver = DriveVersion(size: Int64(data.count), blocks: [blockKey])
            distinctItems.append(DriveItem(name: "doc-\(idx).pdf", kind: .file, versions: [ver]))
        }
        await storage.resetMetrics()
        try await withThrowingTaskGroup(of: CGImage?.self) { group in
            for item in distinctItems {
                group.addTask { try await loader.image(item, from: storage) }
            }
            var renderedCount = 0
            for try await img in group where img != nil {
                renderedCount += 1
            }
            #expect(renderedCount == distinctItems.count)
        }
        #expect(await storage.maxConcurrent <= 2)

        // Cancelling an in-flight request throws CancellationError and leaves slots healthy.
        let slowStorage = OnlineOnlyThumbnailStorage(delay: .milliseconds(300))
        let slowData = try Self.makeTestPDFData(width: 260, height: 180)
        let slowKey = DriveFormat.digest(slowData)
        await slowStorage.seed(key: slowKey, data: slowData)
        let slowItem = DriveItem(name: "slow.pdf", kind: .file, versions: [DriveVersion(size: Int64(slowData.count), blocks: [slowKey])])
        let cancelLoader = DriveThumbnails(maxConcurrentFetches: 1)
        let cancelledTask = Task { try await cancelLoader.image(slowItem, from: slowStorage) }
        try await Task.sleep(for: .milliseconds(25))
        cancelledTask.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await cancelledTask.value
        }

        // After cancellation, a fresh request succeeds immediately without deadlocking the slot.
        let recovered = try await cancelLoader.image(itemA, from: storage)
        #expect(recovered != nil)
    }

    @MainActor @Test func browsingRemoteFolderDoesNotDownloadPayloadsUntilUserOptsIntoPreviews() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let library = DriveLibrary(root: directory.root, isSample: false)

        let storage = OnlineOnlyThumbnailStorage()
        let pdfData = try Self.makeTestPDFData(width: 320, height: 240)
        let pdfKey = DriveFormat.digest(pdfData)
        await storage.seed(key: pdfKey, data: pdfData)

        var catalog = DriveCatalog()
        let folderID = try catalog.createFolder(named: "Remote Photos", parent: nil)
        let version = DriveVersion(size: Int64(pdfData.count), blocks: [pdfKey])
        let remoteFile = DriveItem(parent: folderID, name: "brochure.pdf", kind: .file, versions: [version])
        catalog.items[remoteFile.id] = remoteFile
        await storage.setCatalog(catalog)

        let browser = DriveBrowser(storage: storage, library: library, queue: .inMemory())
        await browser.load()
        browser.navigate(to: folderID, section: .files)

        // Browsing a remote folder defaults to not downloading file payloads for thumbnails.
        #expect(browser.isRemoteOnlyStorage)
        #expect(!browser.fetchRemoteThumbnails)
        #expect(!browser.allowsAutomaticThumbnails)
        #expect(browser.visible.map(\.id) == [remoteFile.id])
        #expect(await browser.thumbnails.memoryCostLimit == DriveThumbnails.cacheTotalCostLimit)
        #expect(await browser.thumbnails.entryCountLimit == DriveThumbnails.cacheCountLimit)

        for item in browser.visible {
            let preview = try await browser.thumbnailImage(for: item)
            #expect(preview == nil)
        }
        #expect(await storage.readCount == 0)

        // Explicitly choosing to fetch previews allows bounded, cached thumbnail loading.
        browser.fetchRemoteThumbnails = true
        #expect(browser.allowsAutomaticThumbnails)
        let rendered = try await browser.thumbnailImage(for: remoteFile)
        #expect(rendered != nil)
        #expect(await storage.readCount == 1)

        // Subsequent thumbnail request hits the in-memory cache without re-downloading.
        let cached = try await browser.thumbnailImage(for: remoteFile)
        #expect(cached != nil)
        #expect(await storage.readCount == 1)

        // Locked vaults never fetch thumbnails even when remote previews are enabled.
        browser.vaultLocked = true
        #expect(!browser.allowsAutomaticThumbnails)
        #expect(try await browser.thumbnailImage(for: remoteFile) == nil)
        #expect(await storage.readCount == 1)
        browser.vaultLocked = false

        // Opting back out stops remote thumbnail fetches again.
        browser.fetchRemoteThumbnails = false
        #expect(!browser.allowsAutomaticThumbnails)
        #expect(try await browser.thumbnailImage(for: remoteFile) == nil)
        #expect(await storage.readCount == 1)

        // Local disk storage continues to allow automatic thumbnails without remote opt-in.
        let localBrowser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        #expect(!localBrowser.isRemoteOnlyStorage)
        #expect(localBrowser.allowsAutomaticThumbnails)
    }

    private static func makeTestPDFData(width: CGFloat = 400, height: CGFloat = 200) throws -> Data {
        let data = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: width, height: height)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw DriveError.invalidData
        }
        context.beginPDFPage(nil)
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 20, y: 20, width: max(1, width - 40), height: max(1, height - 40)))
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }

    private static func makePixelBuffer(width: Int, height: Int, attributes: [String: Any]) throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height,
            kCVPixelFormatType_32BGRA, attributes as CFDictionary, &pixelBuffer
        )
        guard status == kCVReturnSuccess, let buffer = pixelBuffer else { throw DriveError.invalidData }
        CVPixelBufferLockBaseAddress(buffer, [])
        if let base = CVPixelBufferGetBaseAddress(buffer) {
            memset(base, 0x80, CVPixelBufferGetBytesPerRow(buffer) * height)
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }

    private static func makeTestMP4Data(in directory: URL, width: Int = 160, height: Int = 90) async throws -> Data {
        let url = directory.appendingPathComponent("fixture-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: attributes
        )
        guard writer.canAdd(input) else { throw DriveError.invalidData }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? DriveError.invalidData }
        writer.startSession(atSourceTime: .zero)

        for frame in 0..<2 {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(5))
            }
            let buffer = try makePixelBuffer(width: width, height: height, attributes: attributes)
            let time = CMTime(value: CMTimeValue(frame), timescale: 2)
            guard adaptor.append(buffer, withPresentationTime: time) else {
                throw writer.error ?? DriveError.invalidData
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? DriveError.invalidData }
        return try Data(contentsOf: url)
    }
}

private actor OnlineOnlyThumbnailStorage: DriveStorage {
    private var blocksByKey: [String: Data] = [:]
    private var storedCatalog = DriveCatalog()
    private let delay: Duration
    private(set) var readCount = 0
    private var activeReads = 0
    private(set) var maxConcurrent = 0

    init(delay: Duration = .zero) {
        self.delay = delay
    }

    func seed(key: String, data: Data) {
        blocksByKey[key] = data
    }

    func setCatalog(_ catalog: DriveCatalog) {
        storedCatalog = catalog
    }

    func resetMetrics() {
        readCount = 0
        activeReads = 0
        maxConcurrent = 0
    }

    func get(_ block: DriveBlock) async throws -> Data {
        try Task.checkCancellation()
        readCount += 1
        activeReads += 1
        maxConcurrent = max(maxConcurrent, activeReads)
        defer { activeReads -= 1 }
        if delay > .zero {
            try await Task.sleep(for: delay)
        }
        try Task.checkCancellation()
        guard let data = blocksByKey[block.key] else { throw DriveError.invalidBlock }
        return data
    }

    func load() async throws -> DriveCatalog { storedCatalog }

    func commit(_ catalog: DriveCatalog, replacing before: DriveCatalog, from source: any DriveReadable,
                progress: @escaping DriveProgress) async throws -> DriveCatalog {
        catalog
    }
}
