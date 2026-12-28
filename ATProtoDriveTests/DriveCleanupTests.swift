import Foundation
import Petrel
import Testing
@testable import ATProtoDrive
@testable import DriveCore

struct DriveCleanupTests {
    private static let day: TimeInterval = 24 * 60 * 60
    private let owner = "did:plc:cleanup"
    private let host = DriveV3FakeHost()
    private let folder: DriveTestDirectory
    private let code: String
    private let desk: DriveV3Desk

    init() throws {
        folder = try DriveTestDirectory()
        code = try DriveSpaceCipher.generateRecoveryCode()
        desk = try DriveV3Desk(host, in: folder.root)
    }

    @MainActor private func browser(_ storage: any DriveStorage) async -> DriveBrowser {
        let browser = DriveBrowser(storage: storage, library: DriveLibrary(root: folder.root.appending(path: "Library")), queue: .inMemory())
        await browser.load()
        return browser
    }

    @MainActor private func finish(_ browser: DriveBrowser) async throws {
        let clock = ContinuousClock(), timeout = clock.now.advanced(by: .seconds(30))
        while browser.busy != nil && clock.now < timeout { try await Task.sleep(for: .milliseconds(5)) }
        #expect(browser.busy == nil && browser.problem == nil)
    }

    private func add(_ name: String, _ count: Int, seed: UInt8 = 1, to storage: any DriveStorage) async throws -> UUID {
        let bytes = Data((0..<count).map { UInt8(truncatingIfNeeded: $0 / 251) ^ seed })
        let change = try await DriveFiles.importItems([folder.file(name, bytes: bytes)], into: nil, catalog: storage.load(), storage: storage)
        return try #require(change.selection.first)
    }

    private func change(_ storage: any DriveStorage, _ edit: @Sendable (inout DriveCatalog) throws -> Void) async throws {
        let before = try await storage.load()
        var draft = before
        try edit(&draft)
        _ = try await storage.save(draft, replacing: before)
    }

    // MARK: Deleting

    @MainActor @Test func emptyingTrashRemovesItemsAndContents() async throws {
        defer { folder.cleanUp() }
        let storage = try desk.storage()
        _ = try await storage.create(recoveryCode: code)
        let kept = try await add("Kept.txt", 10, to: storage)
        let gone = try await add("Gone.bin", 900_000, seed: 2, to: storage)
        try await change(storage) {
            let old = try $0.createFolder(named: "Old", parent: nil)
            try $0.move([gone], into: old)
            try $0.trash([old])
        }
        let browser = await browser(storage)
        #expect(browser.canDelete && browser.trashCount == 1)
        let before = await host.batches.count
        browser.emptyTrash()
        try await finish(browser)
        #expect(Array(browser.catalog.items.keys) == [kept] && browser.trashCount == 0)
        #expect(await host.batches.count == before + 1)
        #expect(await host.stored(.item).count == 1)
        #expect(await host.stored(.content).count == 1)
    }

    @MainActor @Test func deletingOneItemLeavesTheRestOfTrash() async throws {
        defer { folder.cleanUp() }
        let storage = try desk.storage()
        _ = try await storage.create(recoveryCode: code)
        let one = try await add("One.txt", 10, to: storage), two = try await add("Two.txt", 20, to: storage)
        try await change(storage) { try $0.trash([one, two]) }
        let browser = await browser(storage)
        browser.deletePermanently([one])
        try await finish(browser)
        #expect(Array(browser.catalog.items.keys) == [two])
    }

    @MainActor @Test func oldVersionsCanGo() async throws {
        defer { folder.cleanUp() }
        let storage = try desk.storage()
        _ = try await storage.create(recoveryCode: code)
        let old = Date() - 100 * Self.day, before = try await storage.load()
        // Two old versions, a recent one and the current one.
        var draft = before
        let source = DriveMemoryBlocks(Data("older".utf8))
        let current = DriveVersion(size: 5, blocks: source.keys)
        let file = DriveItem(name: "Notes.txt", kind: .file, versions: [
            DriveVersion(date: old, size: 5, blocks: source.keys), DriveVersion(date: old + 1, size: 5, blocks: source.keys),
            DriveVersion(date: Date() - 5 * Self.day, size: 5, blocks: source.keys), current,
        ])
        let id = file.id
        try draft.insert(file)
        _ = try await storage.save(draft, replacing: before, from: source) { _, _ in }

        let browser = await browser(storage)
        #expect(browser.versions(olderThan: 90).count == 2 && browser.versions(olderThan: 90).bytes == 10)
        #expect(browser.versions(olderThan: 365).count == 0)
        browser.removeVersions(browser.versions(olderThan: 90))
        try await finish(browser)
        let left = try #require(browser.catalog.items[id]?.versions)
        #expect(left.count == 2 && left.last?.id == current.id)
        browser.removeVersions([left[0].id], of: id)
        try await finish(browser)
        #expect(browser.catalog.items[id]?.versions.map(\.id) == [current.id])
        #expect(await host.stored(.content).count == 1)
    }

    @MainActor @Test func onlyWhatWasConfirmedIsDeleted() async throws {
        defer { folder.cleanUp() }
        let storage = try desk.storage()
        _ = try await storage.create(recoveryCode: code)
        let one = try await add("One.txt", 10, to: storage), two = try await add("Two.txt", 20, to: storage)
        let restored = try await add("Restored.txt", 30, to: storage)
        try await change(storage) { try $0.trash([one, restored]) }
        let browser = await browser(storage)
        let question = browser.trashDeletion
        // Another window, or a sync, changes Trash while the question is open.
        try await change(storage) {
            try $0.restore([restored])
            try $0.trash([two])
        }
        await browser.load()
        #expect(browser.trashCount == 2)
        browser.confirm(question)
        try await finish(browser)
        #expect(Set(browser.catalog.items.keys) == [two, restored])
    }

    @MainActor @Test func currentDrivesOfferNoDeletion() async throws {
        defer { folder.cleanUp() }
        #expect(await !browser(folder.disk).canDelete)
        #expect(await !browser(DriveTestSpace().drive()).canDelete)
    }

    @Test func theQuestionSaysWhatGoes() {
        let id = UUID()
        #expect(DriveDeletion.items([id, UUID(), UUID()]).title == "Delete 3 items permanently?")
        #expect(DriveDeletion.items([id]).title == "Delete 1 item permanently?")
        #expect(DriveDeletion.items([id]).message
            == "This also deletes its earlier versions, on this server and on your other Macs. You can't undo this.")
        #expect(DriveDeletion.items([id, UUID(), UUID()]).message
            == "This also deletes their earlier versions, on this server and on your other Macs. You can't undo this.")
        let twelve = DriveDeletion.trash(Set((0..<12).map { _ in UUID() }), holding: [])
        #expect(twelve.title == "Empty Trash?")
        #expect(twelve.message
            == "12 items will be deleted permanently, on this server and on your other Macs. You can't undo this.")
    }

    @Test func anotherMacStillEditingWins() async throws {
        defer { folder.cleanUp() }
        let other = try desk.storage()
        _ = try await other.create(recoveryCode: code)
        let edited = try await add("Edited.txt", 10, to: other), idle = try await add("Idle.txt", 20, to: other)
        try await change(other) { try $0.trash([edited, idle]) }

        let here = try DriveV3Desk(host, in: folder.root, code: code).storage()
        let replica = DriveReplica(root: folder.root.appending(path: "Offline"), account: owner)
        _ = try await replica.sync(with: here, owner: owner, enable: true)
        try await change(replica) { try $0.deletePermanently([edited, idle]) }
        try await change(other) { try $0.restore([edited]) }
        _ = try await DriveFiles.text("still writing", named: "Edited.txt", parent: nil, catalog: other.load(), storage: other, replacing: edited)

        let merged = try await replica.sync(with: here, owner: owner).catalog
        #expect(Array(merged.items.keys) == [edited])
        let version = try #require(merged.items[edited]?.current)
        #expect(try await DriveFiles.read(version, from: replica, maximum: 64) == Data("still writing".utf8))
    }

    // MARK: Space on this Mac

    private func object(_ key: String) -> URL {
        folder.root.appending(path: "Offline/\(DriveFormat.digest(Data(owner.utf8)))/Objects/\(key)")
    }

    @Test func freeingSpaceKeepsWhatIsNeeded() async throws {
        defer { folder.cleanUp() }
        let other = try desk.storage()
        _ = try await other.create(recoveryCode: code)
        let gone = try await add("Gone.bin", 900_000, to: other), kept = try await add("Kept.bin", 500_000, seed: 2, to: other)
        let here = try DriveV3Desk(host, in: folder.root, code: code).storage()
        let replica = DriveReplica(root: folder.root.appending(path: "Offline"), account: owner)
        _ = try await replica.sync(with: here, owner: owner, enable: true)
        try await change(other) {
            try $0.trash([gone])
            try $0.deletePermanently([gone])
        }
        let synced = try await replica.sync(with: here, owner: owner).catalog
        let edit = try await add("Edit.bin", 600_000, seed: 3, to: replica)
        let base = try #require(synced.items[kept]?.current)
        let mine = try #require(try await replica.load().items[edit]?.current)

        // Everything was written today.
        #expect(try await replica.freeSpace(now: Date()) == 0)
        #expect(try await replica.freeSpace(now: Date() + 1.1 * Self.day) == 900_000)
        #expect(try await replica.freeSpace(now: Date() + 1.1 * Self.day) == 0)
        for version in [base, mine] {
            #expect(await replica.contains(version))
            for part in try await replica.parts(of: version) { _ = try await replica.verified(part) }
        }

        // Finder stores blocks before it saves the catalog. Storing one again makes it new.
        let first = Data("first".utf8), second = Data("second".utf8)
        for bytes in [first, second] {
            let key = try await replica.store(bytes)
            try FileManager.default.setAttributes([.modificationDate: Date() - 3 * Self.day], ofItemAtPath: object(key).path)
        }
        _ = try await replica.store(second)
        #expect(try await replica.freeSpace(now: Date()) == 5)
        #expect(await !replica.holds(DriveFormat.digest(first)))
        #expect(await replica.holds(DriveFormat.digest(second)))
    }

    @Test func aDamagedListStopsFreeing() async throws {
        defer { folder.cleanUp() }
        let other = try desk.storage()
        _ = try await other.create(recoveryCode: code)
        let id = try await add("Kept.bin", 500_000, to: other)
        let here = try DriveV3Desk(host, in: folder.root, code: code).storage()
        let replica = DriveReplica(root: folder.root.appending(path: "Offline"), account: owner)
        let version = try #require(try await replica.sync(with: here, owner: owner, enable: true).catalog.items[id]?.current)
        let lists = object("x").deletingLastPathComponent().deletingLastPathComponent().appending(path: "Lists")
        try Data("[".utf8).write(to: lists.appending(path: "\(version.id.uuidString).json"))
        // Nobody can say which blocks that file needs.
        #expect(try await replica.freeSpace(now: Date() + 2 * Self.day) == 0)
        #expect(try await replica.verifyOfflineFiles(with: here, owner: owner) == 1)
    }

    // MARK: Space on the server

    @Test func unusedContentsGoAfterAWeek() async throws {
        defer { folder.cleanUp() }
        let storage = try desk.storage()
        _ = try await storage.create(recoveryCode: code)
        let one = try await add("One.txt", 10, to: storage), two = try await add("Two.txt", 20, seed: 2, to: storage)
        let used = try await add("Used.txt", 30, seed: 3, to: storage)
        let store = desk.mac.store(host)
        let full = try await store.sync(from: nil)
        guard case .item(let back) = full.entries[two] else { throw DriveError.missing }
        let records = await host.stored(.content)
        try await change(storage) {
            try $0.trash([one, two])
            try $0.deletePermanently([one, two])
        }
        let dropped = await Set(records.keys).subtracting(host.stored(.content).keys)
        #expect(dropped.count == 2)
        // As an upload that was never finished leaves them.
        for key in dropped { try await host.apply([.create(.content, key: key, #require(records[key]))]) }

        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var seen: [String: Date] = [:]
        var state = try await store.sync(from: full)
        state = try await store.removeUnused(on: state, seen: &seen, now: start)
        #expect(Set(seen.keys) == dropped)
        state = try await store.removeUnused(on: state, seen: &seen, now: start + 6.9 * Self.day)
        #expect(await host.stored(.content).count == 3)

        try await DriveV3Author(host, code: code).put([back])
        state = try await store.sync(from: state)
        let author = try await DriveV3Author(host, code: code), newer = UUID()
        try await author.put([DriveV3Entry.unknown(id: newer, plain: Data(#"{"id":"\#(newer.uuidString)","kind":"link"}"#.utf8))])
        state = try await store.sync(from: state)
        #expect(state.newerItems == 1)
        state = try await store.removeUnused(on: state, seen: &seen, now: start + 8 * Self.day)
        #expect(await host.stored(.content).count == 3)

        try await author.put([DriveV3Entry](), remove: [newer])
        state = try await store.sync(from: state)
        state = try await store.removeUnused(on: state, seen: &seen, now: start + 8 * Self.day)
        #expect(await host.stored(.content).count == 2)
        #expect(seen.isEmpty)
        let left = try await storage.load()
        #expect(Set(left.items.keys) == [two, used])
        for version in left.items.values.compactMap(\.current) {
            for part in try await storage.parts(of: version) { _ = try await storage.verified(part) }
        }
    }

    @Test func syncingLooksForUnusedContentsOnceADay() async throws {
        defer { folder.cleanUp() }
        let other = try desk.storage()
        _ = try await other.create(recoveryCode: code)
        _ = try await add("One.txt", 10, to: other)
        let here = try DriveV3Desk(host, in: folder.root, code: code).storage()
        let replica = DriveReplica(root: folder.root.appending(path: "Offline"), account: owner)
        await host.clearRequests()
        _ = try await replica.sync(with: here, owner: owner, enable: true)
        _ = try await add("Two.txt", 20, to: other)
        #expect(try await replica.sync(with: here, owner: owner).catalog.items.count == 2)
        #expect(await host.requests.filter { $0 == "list content" }.count == 1)
    }
}
