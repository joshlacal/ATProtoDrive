import Foundation
import Petrel
import Testing
@testable import ATProtoDrive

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

    @MainActor @Test func currentDrivesOfferExpectedDeletionSupport() async throws {
        defer { folder.cleanUp() }
        let local = await browser(folder.disk)
        #expect(local.canDelete)
        #expect(local.deletionScope == .localMac)

        let readOnlyLocal = DriveBrowser(
            storage: folder.disk,
            library: DriveLibrary(root: folder.root.appending(path: "ReadOnlyLibrary")),
            queue: .inMemory(),
            readOnly: true
        )
        await readOnlyLocal.load()
        #expect(!readOnlyLocal.canDelete)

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

        #expect(DriveDeletion.items([id]).message(for: .localMac)
            == "This also deletes its earlier versions permanently from this Mac. You can't undo this.")
        #expect(twelve.message(for: .localMac)
            == "12 items will be deleted permanently from this Mac. You can't undo this.")
        #expect(DriveDeletion.version(id, of: id).message(for: .localMac)
            == "It will be deleted permanently from this Mac. You can't undo this.")

        #expect(DriveDeletion.items([id]).message(for: .teamDrive)
            == "This also deletes its earlier versions permanently for all team members. You can't undo this.")
        #expect(twelve.message(for: .teamDrive)
            == "12 items will be deleted permanently for all team members. You can't undo this.")
        #expect(DriveDeletion.version(id, of: id).message(for: .teamDrive)
            == "It will be deleted permanently for all team members. You can't undo this.")
    }

    @MainActor @Test func localPermanentDeletionReclaimsUnreferencedBlocksOnDisk() async throws {
        defer { folder.cleanUp() }
        let disk = folder.disk
        let objectsDir = disk.root.appendingPathComponent("Objects", isDirectory: true)

        let kept = try await add("Kept.bin", 8_192, seed: 1, to: disk)
        let gone = try await add("Gone.bin", 32_768, seed: 2, to: disk)
        let shared = try await add("SharedCopy.bin", 8_192, seed: 1, to: disk)

        let initialCatalog = try await disk.load()
        let keptBlock = try #require(initialCatalog.items[kept]?.current?.blocks?.first)
        let goneBlock = try #require(initialCatalog.items[gone]?.current?.blocks?.first)
        #expect(keptBlock != goneBlock)
        #expect(FileManager.default.fileExists(atPath: objectsDir.appendingPathComponent(keptBlock).path))
        #expect(FileManager.default.fileExists(atPath: objectsDir.appendingPathComponent(goneBlock).path))
        let sizeBefore = await DriveUsage.measureLocalDiskFootprint(at: objectsDir)

        try await change(disk) { try $0.trash([gone, shared]) }
        let browser = await browser(disk)
        #expect(browser.canDelete)
        browser.emptyTrash()
        try await finish(browser)

        #expect(Array(browser.catalog.items.keys) == [kept])
        #expect(!FileManager.default.fileExists(atPath: objectsDir.appendingPathComponent(goneBlock).path))
        #expect(FileManager.default.fileExists(atPath: objectsDir.appendingPathComponent(keptBlock).path))
        let sizeAfter = await DriveUsage.measureLocalDiskFootprint(at: objectsDir)
        #expect(sizeAfter < sizeBefore)
    }

    @Test func trashExpiryPurgesOlderThan30DaysAndSkipsMissingOrRecentTimestamps() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let day = Self.day

        var catalog = DriveCatalog()
        let active = DriveItem(name: "Active.txt", kind: .file, versions: [DriveVersion(size: 0, blocks: [])])
        var expiredFile = DriveItem(name: "Expired.txt", kind: .file, versions: [DriveVersion(size: 0, blocks: [])])
        expiredFile.trashedAt = now - 31 * day
        var recentFile = DriveItem(name: "Recent.txt", kind: .file, versions: [DriveVersion(size: 0, blocks: [])])
        recentFile.trashedAt = now - 29 * day
        var expiredFolder = DriveItem(name: "OldFolder", kind: .folder)
        expiredFolder.trashedAt = now - 45 * day
        let nestedChild = DriveItem(parent: expiredFolder.id, name: "Nested.txt", kind: .file, versions: [DriveVersion(size: 0, blocks: [])])

        for item in [active, expiredFile, recentFile, expiredFolder, nestedChild] {
            try catalog.insert(item)
        }

        // Implausible clock must never purge.
        let bogusClock = Date(timeIntervalSince1970: 0)
        #expect(catalog.expiredTrashIDs(now: bogusClock).isEmpty)
        #expect(try catalog.purgeExpiredTrash(now: bogusClock).isEmpty)

        // Remaining days formatting checks.
        #expect(active.trashDaysRemaining(now: now) == nil)
        #expect(active.trashExpiryLabel(now: now) == nil)
        #expect(recentFile.trashDaysRemaining(now: now) == 1)
        #expect(recentFile.trashExpiryLabel(now: now) == "1 day left")
        #expect(expiredFile.trashDaysRemaining(now: now) == 0)
        #expect(expiredFile.trashExpiryLabel(now: now) == "Deletes soon")

        let purged = try catalog.purgeExpiredTrash(now: now)
        #expect(purged == [expiredFile.id, expiredFolder.id])
        #expect(Set(catalog.items.keys) == [active.id, recentFile.id])

        // Recent item remains restorable.
        try catalog.restore([recentFile.id])
        #expect(catalog.items[recentFile.id]?.trashedAt == nil)
    }

    @MainActor @Test func loadAutoPurgesExpiredTrashOnWritableDrivesAndReclaimsLocalBlocks() async throws {
        defer { folder.cleanUp() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let disk = folder.disk
        let objectsDir = disk.root.appendingPathComponent("Objects", isDirectory: true)

        let expiredID = try await add("Expired.bin", 16_384, seed: 7, to: disk)
        let recentID = try await add("Recent.bin", 8_192, seed: 8, to: disk)
        let beforeCatalog = try await disk.load()
        let expiredBlock = try #require(beforeCatalog.items[expiredID]?.current?.blocks?.first)

        try await change(disk) { draft in
            draft.items[expiredID]?.trashedAt = now - 31 * Self.day
            draft.items[recentID]?.trashedAt = now - 10 * Self.day
        }

        // Read-only browser must not auto-purge.
        let readOnly = DriveBrowser(
            storage: disk,
            library: DriveLibrary(root: folder.root.appending(path: "RO")),
            queue: .inMemory(),
            readOnly: true
        )
        await readOnly.load(synchronize: false, now: now)
        #expect(readOnly.catalog.items[expiredID] != nil)

        // Writable browser auto-purges expired items on load and reclaims their local blocks.
        let writable = DriveBrowser(
            storage: disk,
            library: DriveLibrary(root: folder.root.appending(path: "RW")),
            queue: .inMemory()
        )
        await writable.load(synchronize: false, now: now)
        #expect(writable.catalog.items[expiredID] == nil)
        #expect(writable.catalog.items[recentID] != nil)
        #expect(!FileManager.default.fileExists(atPath: objectsDir.appendingPathComponent(expiredBlock).path))
    }

    @Test func backgroundSyncPurgesExpiredLocalAndReplicaTrash() async throws {
        defer { folder.cleanUp() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        // 1. Local Trash maintenance via DriveBackgroundSyncRunner.syncAll
        let localDisk = folder.disk
        let localExpired = try await add("LocalExpired.bin", 16_384, seed: 9, to: localDisk)
        let localRecent = try await add("LocalRecent.bin", 8_192, seed: 10, to: localDisk)
        let localExpiredBlock = try #require(try await localDisk.load().items[localExpired]?.current?.blocks?.first)
        try await change(localDisk) { draft in
            draft.items[localExpired]?.trashedAt = now - 32 * Self.day
            draft.items[localRecent]?.trashedAt = now - 5 * Self.day
        }
        let runner = DriveBackgroundSyncRunner(
            configStore: DriveSharedConfigStore(root: folder.root.appending(path: "SyncState")),
            offlineRoot: folder.root.appending(path: "OfflineRunner"),
            locksRoot: folder.root.appending(path: "Locks"),
            libraryRoot: localDisk.root,
            vaultStore: InMemoryDriveVaultKeyStore()
        )
        _ = await runner.syncAll(force: true, now: now)
        let afterLocal = try await localDisk.load()
        #expect(afterLocal.items[localExpired] == nil)
        #expect(afterLocal.items[localRecent] != nil)
        #expect(!FileManager.default.fileExists(atPath: localDisk.root.appendingPathComponent("Objects/\(localExpiredBlock)").path))

        // 2. Cloud v3 replica sync purges expired trashed items
        let storage = try desk.storage()
        _ = try await storage.create(recoveryCode: code)
        let cloudExpired = try await add("CloudExpired.txt", 16, seed: 11, to: storage)
        let cloudRecent = try await add("CloudRecent.txt", 16, seed: 12, to: storage)
        try await change(storage) { draft in
            draft.items[cloudExpired]?.trashedAt = now - 35 * Self.day
            draft.items[cloudRecent]?.trashedAt = now - 15 * Self.day
        }
        let replica = DriveReplica(root: folder.root.appending(path: "OfflinePurge"), account: owner)
        let synced = try await replica.sync(with: storage, owner: owner, enable: true, now: now).catalog
        #expect(synced.items[cloudExpired] == nil)
        #expect(synced.items[cloudRecent] != nil)
        let remoteAfter = try await storage.load()
        #expect(remoteAfter.items[cloudExpired] == nil)
        #expect(remoteAfter.items[cloudRecent] != nil)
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
