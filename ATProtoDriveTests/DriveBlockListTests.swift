import Foundation
import Testing
@testable import ATProtoDrive
@testable import DriveCore

/// Records which contents a commit asks for.
actor DriveRecordingSource: DriveReadable {
    private let base: any DriveReadable
    private(set) var asked: [DriveBlock] = []

    init(_ base: any DriveReadable) { self.base = base }

    func blocks(of version: DriveVersion) async throws -> [String] { try await base.blocks(of: version) }

    func get(_ block: DriveBlock) async throws -> Data {
        asked.append(block)
        return try await base.get(block)
    }
}

/// Existing tests change a drive they loaded a moment ago, with contents that are already stored.
extension DriveBlockStorage {
    func save(_ draft: DriveCatalog) async throws -> DriveCatalog {
        let before = try await load()
        return try await save(draft, replacing: before.atRevision(draft.revision), from: self)
    }
}

@Suite("Drive block lists")
struct DriveBlockListTests {
    private static let old = #"{"items":[{"created":700000000,"id":"0E7D4B3C-52C3-4A3F-9D0B-0C6F6E0A1B01","kind":"file","modified":700000000.5,"name":"Empty","starred":false,"versions":[{"blocks":[],"date":700000000,"id":"0E7D4B3C-52C3-4A3F-9D0B-0C6F6E0A1B02","size":0}]},{"created":700000001,"id":"0E7D4B3C-52C3-4A3F-9D0B-0C6F6E0A1B03","kind":"file","modified":700000001.25,"name":"Note.txt","starred":true,"versions":[{"blocks":["2c26b46b68ffc68ff99b453c1d30413413422d706483bfa0f98a5e886266e7ae"],"date":700000001,"id":"0E7D4B3C-52C3-4A3F-9D0B-0C6F6E0A1B04","size":3}]}],"revision":7,"schema":1}"#

    private func bytes(_ count: Int, seed: UInt8 = 1) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 / DriveFormat.blockSize) &+ seed })
    }

    @Test func anOldCatalogKeepsItsExactBytes() throws {
        let catalog = try DriveCatalog.decode(Data(Self.old.utf8))
        #expect(catalog.items.count == 2)
        #expect(String(decoding: try catalog.encoded(), as: UTF8.self) == Self.old)
    }

    @Test func aCatalogWithoutListsCannotBeWritten() throws {
        var catalog = DriveCatalog()
        try catalog.insert(DriveItem(name: "Empty", kind: .file, versions: [DriveVersion(size: 0, blocks: nil)]))
        #expect(String(decoding: try catalog.encoded(), as: UTF8.self).contains(#""blocks":[]"#))
        try catalog.insert(DriveItem(name: "Three", kind: .file, versions: [DriveVersion(size: 3, blocks: nil)]))
        try catalog.validate()
        #expect(throws: DriveError.invalidData) { try catalog.encoded() }
        #expect(throws: DriveError.invalidData) { try catalog.blocks() }
        // Nor can one be read back from a format that promises them.
        let missing = Self.old.replacingOccurrences(of: #""blocks":["2c26b46b68ffc68ff99b453c1d30413413422d706483bfa0f98a5e886266e7ae"],"#, with: "")
        #expect(throws: DriveError.invalidData) { try DriveCatalog.decode(Data(missing.utf8)) }
    }

    @Test func listsAreReadFromTheStorageThatKeepsThem() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let saved = try await DriveFiles.text("contents", named: "Note", parent: nil, catalog: DriveCatalog(), storage: folder.disk)
        let unlisted = saved.catalog.unlisted()
        #expect(unlisted.items.values.first?.current?.blocks == nil)
        await #expect(throws: DriveError.invalidBlock) { try await folder.disk.listed(unlisted) }
        struct Lister: DriveReadable {
            let lists: [UUID: [String]]
            func blocks(of version: DriveVersion) async throws -> [String] {
                guard let list = version.blocks ?? lists[version.id] else { throw DriveError.invalidBlock }
                return list
            }
            func get(_ block: DriveBlock) async throws -> Data { throw DriveError.invalidBlock }
        }
        let versions = saved.catalog.items.values.flatMap(\.versions)
        let lister = Lister(lists: Dictionary(uniqueKeysWithValues: versions.map { ($0.id, $0.blocks ?? []) }))
        #expect(try await lister.listed(unlisted) == saved.catalog)
    }

    @Test func aCommitStoresOnlyNewContents() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let url = try folder.file("Big.bin", bytes: bytes(DriveFormat.blockSize + 10))
        let first = try await DriveFiles.importItems([url], into: nil, catalog: DriveCatalog(), storage: folder.disk)
        let id = try #require(first.selection.first)

        try bytes(DriveFormat.blockSize + 10, seed: 9).write(to: url)
        let comparison = try await DriveFiles.finderSnapshot([url])
        let changed = try #require(comparison.0.items.values.first?.current)
        var draft = first.catalog
        try draft.addVersion(changed, to: id)
        let source = DriveRecordingSource(comparison.1)
        let second = try await folder.disk.save(draft, replacing: first.catalog, from: source)
        // The block runner schedules reads concurrently. Require every new block
        // exactly once, and verify the stored order independently.
        let requests = await source.asked.sorted { $0.index < $1.index }
        #expect(requests.map(\.index) == [0, 1])
        #expect(requests.map(\.key) == changed.blocks)
        let stored = try #require(second.items[id]?.current)
        let bytesRead = try await DriveFiles.read(stored, from: folder.disk, maximum: DriveFormat.blockSize + 10)
        #expect(bytesRead == bytes(DriveFormat.blockSize + 10, seed: 9))

        var renamed = second
        try renamed.rename(id, to: "Renamed.bin")
        let quiet = DriveRecordingSource(DriveNoContents())
        _ = try await folder.disk.save(renamed, replacing: second, from: quiet)
        #expect(await quiet.asked.isEmpty)
    }

    @Test func aCommitReturnsWhatLoadReturns() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let url = try folder.file("Notes/One.txt", bytes: Data("one".utf8))
        let remote = DriveTestSpace().drive()
        for storage in [folder.disk, remote] as [any DriveStorage] {
            let start = try await storage.load()
            let saved = try await DriveFiles.importItems([url.deletingLastPathComponent()], into: nil, catalog: start, storage: storage)
            #expect(saved.catalog.revision == 1)
            #expect(try await storage.load() == saved.catalog)
            var draft = saved.catalog
            try draft.star(saved.selection, value: true)
            let starred = try await storage.save(draft, replacing: saved.catalog)
            #expect(try await storage.load() == starred)
            await #expect(throws: DriveError.conflict) { try await storage.save(draft, replacing: saved.catalog) }
        }
    }

    @Test func aFileChangedDuringImportIsRefused() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let url = try folder.file("Report", bytes: Data("before".utf8))
        let disk = folder.disk
        // Hashed first, then read again when the storage asks for it. This is what an import does.
        let (catalog, content) = try await DriveFiles.finderSnapshot([url])
        try Data("after!".utf8).write(to: url, options: .atomic)
        await #expect(throws: DriveError.fileChanged) {
            try await disk.save(catalog, replacing: DriveCatalog(), from: content)
        }
        #expect(try await disk.load() == DriveCatalog())
    }

    @Test func importingAgainRepairsDamagedContents() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let url = try folder.file("Note", bytes: Data("contents".utf8))
        let first = try await DriveFiles.importItems([url], into: nil, catalog: DriveCatalog(), storage: folder.disk)
        let version = try #require(first.catalog.items.values.first?.current)
        let key = try #require(version.blocks?.first)
        try Data("damaged".utf8).write(to: folder.root.appendingPathComponent("Library/Objects/\(key)"))
        await #expect(throws: DriveError.invalidBlock) { try await DriveFiles.read(version, from: folder.disk, maximum: 100) }
        _ = try await DriveFiles.importItems([url], into: nil, catalog: first.catalog, storage: folder.disk)
        #expect(try await DriveFiles.read(version, from: folder.disk, maximum: 100) == Data("contents".utf8))
    }

    @Test func restoringAnUnlistedVersionRemembersItsSource() throws {
        let key = DriveFormat.digest(Data("foo".utf8))
        for list in [nil, [key]] {
            let old = DriveVersion(size: 3, blocks: list), current = DriveVersion(size: 0, blocks: [])
            let item = DriveItem(name: "Note", kind: .file, versions: [old, current])
            var catalog = DriveCatalog()
            try catalog.insert(item)
            try catalog.restoreVersion(old.id, of: item.id)
            let restored = try #require(catalog.items[item.id]?.current)
            #expect(restored.id != old.id)
            #expect(restored.size == 3)
            #expect(restored.blocks == list)
            #expect(restored.copyOf == (list == nil ? old.id : nil))

            try catalog.restoreVersion(current.id, of: item.id)
            try catalog.restoreVersion(restored.id, of: item.id)
            let repeated = try #require(catalog.items[item.id]?.current)
            #expect(repeated.id != restored.id)
            #expect(repeated.blocks == list)
            #expect(repeated.copyOf == (list == nil ? old.id : nil))
        }
    }

    @Test func restoringAnOlderChainFindsItsOriginalAndRejectsCycles() throws {
        let original = DriveVersion(size: 1, blocks: nil)
        let first = DriveVersion(size: 1, blocks: nil, copyOf: original.id)
        let second = DriveVersion(size: 1, blocks: nil, copyOf: first.id)
        let third = DriveVersion(size: 1, blocks: nil, copyOf: second.id)
        let item = DriveItem(name: "Note", kind: .file, versions: [original, first, second, third])
        var catalog = DriveCatalog()
        try catalog.insert(item)
        try catalog.restoreVersion(third.id, of: item.id)
        #expect(catalog.items[item.id]?.current?.copyOf == original.id)

        for target in [first.id, third.id] {
            let cycle = DriveVersion(id: first.id, size: 1, blocks: nil, copyOf: target)
            let broken = DriveItem(name: "Broken", kind: .file, versions: [cycle, second, third])
            var damaged = DriveCatalog()
            try damaged.insert(broken)
            #expect(throws: DriveError.invalidData) { try damaged.restoreVersion(third.id, of: broken.id) }
            #expect(damaged.items[broken.id]?.versions.count == 3)
        }
    }

    @Test func aSourceHintIsNotPartOfAVersion() {
        let id = UUID(), date = Date()
        let plain = DriveVersion(id: id, date: date, size: 3, blocks: nil)
        let copied = DriveVersion(id: id, date: date, size: 3, blocks: nil, copyOf: UUID())
        #expect(plain == copied)
        #expect(plain.hashValue == copied.hashValue)
    }

    @Test func finderItemVersionsStayTheSame() throws {
        let id = UUID()
        let size = Int64(DriveFormat.blockSize + 1)
        let keys = [DriveFormat.digest(Data([1])), DriveFormat.digest(Data([2]))]
        for list in [nil, keys] {
            let item = DriveItem(name: "Two", kind: .file, versions: [DriveVersion(id: id, size: size, blocks: list)])
            var catalog = DriveCatalog()
            try catalog.insert(item)
            let shown = DriveFileProviderItem(item: item, catalog: catalog, isPendingUpload: false)
            #expect(shown.itemVersion.contentVersion == Data("\(id.uuidString.lowercased()):\(size):2".utf8))
        }
    }
}
