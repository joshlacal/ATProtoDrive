import Foundation
import Testing
@testable import ATProtoDrive
@testable import DriveCore

struct DriveV3CatalogTests {
    private static let date = Date(timeIntervalSince1970: 1_798_000_000)

    /// IDs in a known order.
    private static func id(_ number: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", number)) ?? UUID()
    }

    private static func ref(_ key: String) -> DriveV3ContentRef { .init(repo: nil, key: key, digest: Data(key.utf8)) }

    private static func version(_ number: Int, size: Int64 = 5, content: [String]) -> DriveV3Version {
        .init(id: id(number), date: date, size: size, content: content.map(ref))
    }

    private static func folder(_ number: Int, _ name: String, in parent: Int? = nil) -> DriveV3Item {
        .init(id: id(number), parent: parent.map(id), name: name, kind: .folder, created: date, modified: date,
              starred: false, trashedAt: nil, versions: [])
    }

    private static func file(_ number: Int, _ name: String, in parent: Int? = nil, versions: [DriveV3Version]? = nil) -> DriveV3Item {
        .init(id: id(number), parent: parent.map(id), name: name, kind: .file, created: date, modified: date,
              starred: false, trashedAt: nil, versions: versions ?? [version(number + 1_000_000, content: ["c\(number)"])])
    }

    private static func state(_ entries: [DriveV3Entry], sequence: Int = 7) -> DriveV3State {
        var found: [UUID: DriveV3Entry] = [:]
        for entry in entries { found[entry.id] = entry }
        return DriveV3State(sequence: sequence, rev: nil, entries: found, hashes: [:])
    }

    private static func state(_ items: [DriveV3Item]) -> DriveV3State { state(items.map(DriveV3Entry.item)) }

    @Test func itemsBecomeACatalog() throws {
        var file = Self.file(2, "Note.txt", in: 1, versions: [
            Self.version(20, size: 0, content: []), Self.version(21, size: 9, content: ["a", "b"]),
        ])
        file.starred = true
        file.trashedAt = Self.date.addingTimeInterval(5)
        file.modified = Self.date.addingTimeInterval(3)
        let catalog = try Self.state([Self.folder(1, "Papers"), file]).catalog()
        #expect(catalog.revision == 7)
        #expect(catalog.items.count == 2)
        let shown = try #require(catalog.items[file.id])
        #expect(shown.parent == Self.id(1) && shown.name == "Note.txt" && shown.kind == .file)
        #expect(shown.created == file.created && shown.modified == file.modified)
        #expect(shown.starred && shown.trashedAt == file.trashedAt)
        #expect(shown.versions.map(\.id) == [Self.id(20), Self.id(21)])
        #expect(shown.versions.map(\.size) == [0, 9])
        #expect(shown.versions[0].blocks == [] && shown.versions[1].blocks == nil)
    }

    @Test func eachBadShapeStillOpens() throws {
        func names(_ items: [DriveV3Item]) throws -> [Int: String] {
            let forward = try Self.state(items).catalog(), backward = try Self.state(items.reversed()).catalog()
            try forward.validate()
            #expect(forward == backward)
            #expect(forward.items.count == items.count)
            return Dictionary(uniqueKeysWithValues: items.enumerated().map { ($0, forward.items[$1.id]?.name ?? "missing") })
        }
        func parents(_ entries: [DriveV3Entry]) throws -> [UUID: UUID?] {
            let catalog = try Self.state(entries).catalog()
            try catalog.validate()
            return catalog.items.mapValues(\.parent)
        }

        let long = String(repeating: "é", count: 200)
        let named = try names([
            Self.folder(1, "a/b:c\u{7}d"), Self.folder(2, long), Self.folder(3, "  "), Self.folder(4, ".."), Self.folder(5, ""),
        ])
        #expect(named[0] == "a-b-c-d")
        #expect(named[1] == String(repeating: "é", count: 127))
        #expect(named[2] == "Untitled")
        #expect(named[3] == "Untitled (2)" && named[4] == "Untitled (3)")

        // The lower ID keeps the name, and a name that is really used isn't taken over.
        let siblings = try names([Self.file(3, "Note.txt"), Self.file(1, "NOTE.txt"), Self.file(4, "Note (2).txt"), Self.file(2, "Note", in: nil)])
        #expect(siblings == [0: "Note (3).txt", 1: "NOTE.txt", 2: "Note (2).txt", 3: "Note"])

        let unknown = DriveV3Entry.unknown(id: Self.id(9), plain: Data())
        let orphans = try parents([
            .item(Self.file(1, "Lost", in: 77)), .item(Self.file(2, "Inside a file", in: 1)),
            .item(Self.file(3, "Inside something newer", in: 9)), unknown,
        ])
        #expect(orphans.values.allSatisfy { $0 == nil })

        let loop = try parents([
            .item(Self.folder(1, "A", in: 2)), .item(Self.folder(2, "B", in: 3)), .item(Self.folder(3, "C", in: 1)),
            .item(Self.folder(4, "Hanging off the loop", in: 2)), .item(Self.folder(5, "Itself", in: 5)),
        ])
        #expect(loop[Self.id(3)] == .some(nil))
        #expect(loop[Self.id(1)] == Self.id(2) && loop[Self.id(2)] == Self.id(3) && loop[Self.id(4)] == Self.id(2))
        #expect(loop[Self.id(5)] == .some(nil))

        // 130 folders deep. The folder at the limit moves to the top and keeps what it holds.
        let deep = try parents((1...130).map { .item(Self.folder($0, "F", in: $0 == 1 ? nil : $0 - 1)) })
        #expect(deep[Self.id(128)] == .some(nil))
        #expect(deep[Self.id(127)] == Self.id(126) && deep[Self.id(129)] == Self.id(128) && deep[Self.id(130)] == Self.id(129))
    }

    @Test func aRepairIsNotWritten() throws {
        let state = Self.state([Self.file(1, "Same"), Self.file(2, "Same"), Self.file(3, "a/b", in: 77)])
        let shown = try state.catalog()
        let none = try DriveV3Changes(from: shown, to: shown, state: state)
        #expect(none.folders.isEmpty && none.items.isEmpty && none.uploads.isEmpty && none.remove.isEmpty && none.dropContents.isEmpty)
        var draft = shown
        try draft.star([Self.id(2)], value: true)
        let one = try DriveV3Changes(from: shown, to: draft, state: state)
        #expect(one.items.map(\.id) == [Self.id(2)])
        #expect(one.items.first?.name == "Same (2)")
        #expect(one.folders.isEmpty && one.uploads.isEmpty && one.remove.isEmpty && one.dropContents.isEmpty)
    }

    @Test func storedFormIsStable() throws {
        let start = Date(timeIntervalSince1970: 1_798_000_000.123_456)
        let versions = (0..<501).map { DriveVersion(date: start.addingTimeInterval(Double($0)), size: 3, blocks: [String(repeating: "a", count: 64)]) }
        var catalog = DriveCatalog()
        let item = DriveItem(name: "Busy", kind: .file, date: start, versions: versions)
        try catalog.insert(item)
        let once = catalog.storedForm()
        #expect(once.storedForm() == once)
        let stored = try #require(once.items[item.id])
        #expect(stored.versions.map(\.id) == versions.dropFirst().map(\.id))
        #expect(stored.versions.allSatisfy { $0.blocks == nil })
        #expect(stored.created == Date(timeIntervalSince1970: 1_798_000_000.123))

        // The same rounding as a record.
        let keys = DriveV3Keys.generate(space: DriveV3Mac.space)
        var record = Self.folder(1, "Folder")
        record.modified = start
        let sealed = try DriveV3Codec.seal(.item(record), keys)
        guard case .item(let read) = try DriveV3Codec.entry(sealed.record, key: sealed.key, keys).0 else { throw DriveError.missing }
        #expect(stored.created == read.modified)
    }

    @Test func sharedContentsAreKept() throws {
        let version = Self.version(50, content: ["shared"])
        let state = Self.state([Self.file(1, "One", versions: [version]), Self.file(2, "Two", versions: [version])])
        let shown = try state.catalog()
        func without(_ numbers: [Int]) throws -> DriveV3Changes {
            let gone = Set(numbers.map(Self.id))
            let left = DriveCatalog(revision: shown.revision, items: shown.items.filter { !gone.contains($0.key) })
            return try DriveV3Changes(from: shown, to: left, state: state)
        }
        let one = try without([1]), both = try without([1, 2])
        #expect(one.remove == [Self.id(1)] && one.dropContents.isEmpty)
        #expect(both.remove == [Self.id(1), Self.id(2)] && both.dropContents == ["shared"])
    }

    @Test func aRestoredVersionNeedsNoUpload() throws {
        let state = Self.state([Self.file(1, "Note", versions: [Self.version(10, content: ["old"]), Self.version(11, content: ["new"])])])
        let shown = try state.catalog()
        var draft = shown
        try draft.restoreVersion(Self.id(10), of: Self.id(1))
        let restored = try DriveV3Changes(from: shown, to: draft, state: state)
        #expect(restored.items.map(\.id) == [Self.id(1)] && restored.uploads.isEmpty && restored.dropContents.isEmpty)

        // The old version may go in the same save, because the new one still uses its contents.
        var item = try #require(draft.items[Self.id(1)])
        item.versions.removeFirst()
        let trimmed = DriveCatalog(revision: 7, items: [item.id: item])
        #expect(try DriveV3Changes(from: shown, to: trimmed, state: state).dropContents.isEmpty)

        try draft.addVersion(DriveVersion(size: 4, blocks: [String(repeating: "a", count: 64)]), to: Self.id(1))
        let added = try DriveV3Changes(from: shown, to: draft, state: state)
        #expect(added.items.isEmpty && added.uploads.count == 1)
        #expect(added.uploads.first?.new.map(\.size) == [4])

        // An empty file has no contents to send.
        try draft.insert(DriveItem(name: "Empty", kind: .file, versions: [DriveVersion(size: 0, blocks: [])]))
        #expect(try DriveV3Changes(from: shown, to: draft, state: state).items.map(\.name) == ["Empty"])
    }

    @Test func parentsComeFirst() throws {
        var draft = DriveCatalog()
        var parent: UUID?
        for number in 0..<20 { parent = try draft.createFolder(named: "Folder \(number)", parent: parent) }
        let changes = try DriveV3Changes(from: DriveCatalog(), to: draft, state: Self.state([DriveV3Item]()))
        #expect(changes.folders.map(\.name) == (0..<20).map { "Folder \($0)" })
    }

    @Test func itemsFromANewerAppStay() throws {
        let unreadable = Self.file(3, "No versions", versions: [])
        let state = Self.state([
            .unknown(id: Self.id(1), plain: Data()), .item(Self.file(2, "Plain")), .item(unreadable),
        ])
        #expect(state.newerItems == 2)
        let shown = try state.catalog()
        #expect(Array(shown.items.keys) == [Self.id(2)])
        let empty = try DriveV3Changes(from: shown, to: DriveCatalog(revision: 7, items: [:]), state: state)
        #expect(empty.remove == [Self.id(2)])
        #expect(empty.dropContents.isEmpty)
    }
}
