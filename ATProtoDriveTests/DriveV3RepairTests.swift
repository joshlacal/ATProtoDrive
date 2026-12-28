import Foundation
import Petrel
import Testing
@testable import ATProtoDrive
@testable import DriveCore

/// The server was restored from a backup, so it has an older copy than this Mac has seen.
struct DriveV3RepairTests {
    private let owner = "did:plc:repair"
    private let host = DriveV3FakeHost()
    private let folder: DriveTestDirectory
    private let code: String
    private let other: DriveV3Desk
    private let here: DriveV3Desk

    init() throws {
        folder = try DriveTestDirectory()
        code = try DriveSpaceCipher.generateRecoveryCode()
        other = try DriveV3Desk(host, in: folder.root)
        here = try DriveV3Desk(host, in: folder.root, code: code)
    }

    private func replica(_ name: String = "Offline") -> DriveReplica {
        DriveReplica(root: folder.root.appending(path: name), account: owner)
    }

    private static func bytes(_ count: Int, seed: UInt8) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 / 251) ^ seed })
    }

    private func add(_ name: String, _ count: Int, seed: UInt8 = 1, to storage: any DriveStorage) async throws -> UUID {
        let file = try folder.file(name, bytes: Self.bytes(count, seed: seed))
        let change = try await DriveFiles.importItems([file], into: nil, catalog: storage.load(), storage: storage)
        return try #require(change.selection.first)
    }

    private func change(_ storage: any DriveStorage, _ edit: @Sendable (inout DriveCatalog) throws -> Void) async throws {
        let before = try await storage.load()
        var draft = before
        try edit(&draft)
        _ = try await storage.save(draft, replacing: before)
    }

    /// A restored server doesn't have the newer blobs either.
    private func restore(_ snapshot: DriveV3FakeHost.Snapshot, blobs: Set<String>) async {
        await host.rollBack(to: snapshot)
        for cid in await host.blobs.keys where !blobs.contains(cid) { await host.forgetBlob(cid) }
    }

    private func mark(_ desk: DriveV3Desk) throws -> DriveV3Mark { try #require(try desk.mac.marks.mark(for: DriveV3Mac.space)) }

    private func contents(_ id: UUID, _ storage: any DriveStorage) async throws -> Data {
        let version = try #require(try await storage.load().items[id]?.current)
        return try await DriveFiles.read(version, from: storage, maximum: 4 << 20)
    }

    private struct Scene {
        let named, edited, added: UUID
        let snapshot: DriveV3FakeHost.Snapshot
        let blobs: Set<String>
    }

    /// After the backup: one file renamed, one edited and a large one added.
    private func scene() async throws -> Scene {
        let storage = try other.storage()
        _ = try await storage.create(recoveryCode: code)
        let named = try await add("Before.txt", 10, to: storage), edited = try await add("Notes.txt", 20, to: storage)
        let snapshot = await host.snapshot(), blobs = await Set(host.blobs.keys)
        try await change(storage) { try $0.rename(named, to: "After.txt") }
        _ = try await DriveFiles.text("newer", named: "Notes.txt", parent: nil, catalog: storage.load(), storage: storage, replacing: edited)
        let added = try await add("Added.bin", 900_000, seed: 3, to: storage)
        return Scene(named: named, edited: edited, added: added, snapshot: snapshot, blobs: blobs)
    }

    @Test func aRestoredServerIsRepaired() async throws {
        defer { folder.cleanUp() }
        let scene = try await scene()
        let mine = replica(), third = replica("Third")
        let thirdDesk = try DriveV3Desk(host, in: folder.root, code: code)
        _ = try await mine.sync(with: here.storage(), owner: owner, enable: true)
        _ = try await third.sync(with: thirdDesk.storage(), owner: owner, enable: true)
        let seen = try mark(here).sequence
        await restore(scene.snapshot, blobs: scene.blobs)
        let storage = try here.storage()
        await #expect(throws: DriveError.rolledBack) { try await mine.sync(with: storage, owner: owner) }

        let plan = try await storage.planRepair(from: mine)
        #expect(Set(plan.missing.map(\.id)) == [scene.named, scene.edited, scene.added] && plan.lost.isEmpty)
        let repaired = try await storage.repair(plan, from: mine) { _, _ in }
        #expect(repaired.revision > seen)
        #expect(repaired.items[scene.named]?.name == "After.txt")
        #expect(repaired.items[scene.edited]?.versions.count == 2)
        #expect(try await mine.snapshot()?.status.pending == false)

        let synced = try await third.sync(with: thirdDesk.storage(), owner: owner).catalog
        #expect(synced.items == repaired.items)
        let fresh = try DriveV3Desk(host, in: folder.root, code: code).storage()
        #expect(try await contents(scene.edited, fresh) == Data("newer".utf8))
        #expect(try await contents(scene.added, fresh) == Self.bytes(900_000, seed: 3))
    }

    @Test func anInterruptedRepairLosesNothing() async throws {
        defer { folder.cleanUp() }
        let scene = try await scene()
        let mine = replica()
        _ = try await mine.sync(with: here.storage(), owner: owner, enable: true)
        await restore(scene.snapshot, blobs: scene.blobs)
        let storage = try here.storage(), plan = try await storage.planRepair(from: mine)
        await host.setUploadsLeft(0)
        await #expect(throws: (any Error).self) { try await storage.repair(plan, from: mine) { _, _ in } }
        // The server already counts as current, but this Mac still knows what is left to send.
        #expect(try await mine.load().items[scene.added] != nil)
        #expect(try await mine.snapshot()?.status.pending == true)

        await host.setUploadsLeft(.max)
        let synced = try await mine.sync(with: here.storage(), owner: owner).catalog
        #expect(synced.items[scene.added] != nil && synced.items[scene.named]?.name == "After.txt")
        let fresh = try DriveV3Desk(host, in: folder.root, code: code).storage()
        #expect(try await contents(scene.added, fresh) == Self.bytes(900_000, seed: 3))
    }

    @Test func editsWaitingHereAreKept() async throws {
        defer { folder.cleanUp() }
        let scene = try await scene()
        let mine = replica()
        _ = try await mine.sync(with: here.storage(), owner: owner, enable: true)
        await restore(scene.snapshot, blobs: scene.blobs)
        let waiting = try await add("Waiting.txt", 30, seed: 5, to: mine)
        let storage = try here.storage(), plan = try await storage.planRepair(from: mine)
        #expect(plan.missing.contains { $0.id == waiting })
        #expect(try await storage.repair(plan, from: mine) { _, _ in }.items[waiting] != nil)
    }

    @Test func whatThisMacLacksIsListed() async throws {
        defer { folder.cleanUp() }
        let scene = try await scene()
        let mine = replica()
        // As in Finder, which downloads a file when it is opened.
        _ = try await mine.sync(with: here.storage(), owner: owner, enable: true, downloadAllBlocks: false)
        await restore(scene.snapshot, blobs: scene.blobs)
        let storage = try here.storage(), plan = try await storage.planRepair(from: mine)
        #expect(plan.lost.map(\.name) == ["Added.bin"])
        #expect(plan.missing.map(\.id) == [scene.named])
        let repaired = try await storage.repair(plan, from: mine) { _, _ in }
        #expect(repaired.items[scene.named]?.name == "After.txt" && repaired.items[scene.added] == nil)
        // The server's older version is better than nothing.
        #expect(repaired.items[scene.edited]?.versions.count == 1)
        #expect(try await mine.syncMode() == .onDemand)
    }

    // MARK: Other Macs after a repair

    /// `mine` has everything but Extra.bin, which `third` has too.
    private func repairedWithoutExtra() async throws -> (scene: Scene, extra: UUID, mine: DriveReplica, third: DriveReplica, desk: DriveV3Desk) {
        let scene = try await scene(), mine = replica(), third = replica("Third")
        let desk = try DriveV3Desk(host, in: folder.root, code: code)
        _ = try await mine.sync(with: here.storage(), owner: owner, enable: true)
        let extra = try await add("Extra.bin", 900_000, seed: 9, to: other.storage())
        _ = try await third.sync(with: desk.storage(), owner: owner, enable: true)
        await restore(scene.snapshot, blobs: scene.blobs)
        let storage = try here.storage()
        _ = try await storage.repair(storage.planRepair(from: mine), from: mine) { _, _ in }
        return (scene, extra, mine, third, desk)
    }

    @Test func anotherMacsNewerFilesSurviveARepair() async throws {
        defer { folder.cleanUp() }
        let (_, extra, mine, third, desk) = try await repairedWithoutExtra()
        let synced = try await third.sync(with: desk.storage(), owner: owner)
        #expect(synced.catalog.items[extra]?.name == "Extra.bin" && synced.dropped.isEmpty)
        #expect(synced.catalog.items.count == 4)
        let fresh = try DriveV3Desk(host, in: folder.root, code: code).storage()
        #expect(try await contents(extra, fresh) == Self.bytes(900_000, seed: 9))

        // From then on a deletion is a deletion again.
        _ = try await mine.sync(with: here.storage(), owner: owner)
        try await change(here.storage()) {
            try $0.trash([extra])
            try $0.deletePermanently([extra])
        }
        #expect(try await third.sync(with: desk.storage(), owner: owner).catalog.items[extra] == nil)
    }

    @Test func workDoneAfterARepairCounts() async throws {
        defer { folder.cleanUp() }
        let (scene, extra, _, third, desk) = try await repairedWithoutExtra()
        let storage = try here.storage()
        _ = try await DriveFiles.text("newest", named: "Notes.txt", parent: nil, catalog: storage.load(), storage: storage, replacing: scene.edited)
        try await change(storage) { try $0.rename(scene.named, to: "Latest.txt") }
        let synced = try await third.sync(with: desk.storage(), owner: owner).catalog
        #expect(synced.items[scene.edited]?.versions.count == 3 && synced.items[scene.named]?.name == "Latest.txt")
        #expect(try await contents(scene.edited, desk.storage()) == Data("newest".utf8))
        #expect(synced.items[extra] != nil)
    }

    @Test func aMacThatNeverSawTheNewerFilesDoesNotDeleteThem() async throws {
        defer { folder.cleanUp() }
        let scene = try await scene(), mine = replica()
        _ = try await mine.sync(with: here.storage(), owner: owner, enable: true)
        let seen = try mark(here).sequence
        await restore(scene.snapshot, blobs: scene.blobs)
        // To this one nothing looks wrong, and it carries on until its numbers pass what the other Mac saw.
        let late = try DriveV3Desk(host, in: folder.root, code: code).storage()
        while try await late.latestRevision() <= seen {
            try await change(late) { _ = try $0.createFolder(named: UUID().uuidString, parent: nil) }
        }
        let synced = try await mine.sync(with: here.storage(), owner: owner).catalog
        #expect(synced.items[scene.added] != nil && synced.items[scene.edited]?.versions.count == 2)
        let there = try await late.load()
        #expect(synced.items == there.items)
    }

    @Test func anOlderVersionIsPutBack() async throws {
        defer { folder.cleanUp() }
        let storage = try other.storage(), full = replica(), half = replica("Half")
        _ = try await storage.create(recoveryCode: code)
        let snapshot = await host.snapshot(), blobs = await Set(host.blobs.keys)
        let draft = try await DriveFiles.text("first", named: "Draft.txt", parent: nil, catalog: storage.load(), storage: storage)
        let id = try #require(draft.selection.first), version = try #require(draft.catalog.items[id]?.current)
        _ = try await full.sync(with: here.storage(), owner: owner, enable: true)
        // As in Finder, where the first version was opened and the second one never was.
        _ = try await half.sync(with: here.storage(), owner: owner, enable: true, downloadAllBlocks: false)
        let blocks = try await full.blocks(of: version)
        try await half.cacheBlock(Data("first".utf8), key: blocks[0])
        try await half.remember(blocks, of: version)
        _ = try await DriveFiles.text("second", named: "Draft.txt", parent: nil, catalog: storage.load(), storage: storage, replacing: id)
        _ = try await half.sync(with: here.storage(), owner: owner, downloadAllBlocks: false)
        await restore(snapshot, blobs: blobs)

        let drive = try here.storage(), plan = try await drive.planRepair(from: half)
        #expect(plan.lost.isEmpty && plan.summary.contains("earlier version"))
        let repaired = try await drive.repair(plan, from: half) { _, _ in }
        #expect(repaired.items[id]?.versions.count == 1)
        #expect(try await contents(id, drive) == Data("first".utf8))
    }

    @Test func withoutAnOfflineCopyTheDriveStillOpens() async throws {
        defer { folder.cleanUp() }
        let scene = try await scene()
        _ = try await here.storage().load()
        let seen = try mark(here).sequence
        await restore(scene.snapshot, blobs: scene.blobs)
        let storage = try here.storage()
        await #expect(throws: DriveError.rolledBack) { try await storage.load() }
        let plan = try await storage.planRepair(from: nil)
        #expect(plan.missing.isEmpty && plan.lost.isEmpty && !plan.comparesFiles)
        let repaired = try await storage.repair(plan, from: nil) { _, _ in }
        #expect(repaired.revision == seen + 1)
        #expect(repaired.items[scene.named]?.name == "Before.txt" && repaired.items.count == 2)
        #expect(try await here.storage().load() == repaired)
        #expect(try await other.storage().load() == repaired)
    }

    @Test func nothingHappensWithoutConfirming() async throws {
        defer { folder.cleanUp() }
        let scene = try await scene()
        let mine = replica()
        let before = try await mine.sync(with: here.storage(), owner: owner, enable: true).catalog
        let seen = try mark(here)
        await restore(scene.snapshot, blobs: scene.blobs)
        let writes = await host.batches.count
        _ = try await here.storage().planRepair(from: mine)
        #expect(await host.batches.count == writes)
        #expect(try mark(here) == seen)
        #expect(try await mine.load() == before)
    }

    @Test func aDamagedCopyIsNotRepaired() async throws {
        defer { folder.cleanUp() }
        let scene = try await scene()
        _ = try await here.storage().load()
        await restore(scene.snapshot, blobs: scene.blobs)
        try await host.omitItem(#require(host.stored(.item).keys.first))
        let storage = try here.storage()
        await #expect(throws: DriveError.invalidData) { try await storage.planRepair(from: nil) }
    }

    @Test func repairNeverDeletes() async throws {
        defer { folder.cleanUp() }
        let storage = try other.storage()
        _ = try await storage.create(recoveryCode: code)
        let old = try await add("Same.txt", 10, to: storage)
        let snapshot = await host.snapshot(), blobs = await Set(host.blobs.keys)
        try await change(storage) { try $0.trash([old]) }
        try await change(storage) { try $0.deletePermanently([old]) }
        let new = try await add("Same.txt", 20, seed: 2, to: storage)
        let mine = replica()
        _ = try await mine.sync(with: here.storage(), owner: owner, enable: true)
        await restore(snapshot, blobs: blobs)
        let drive = try here.storage()
        let repaired = try await drive.repair(drive.planRepair(from: mine), from: mine) { _, _ in }
        #expect(repaired.items[new]?.name == "Same.txt")
        // Two files can't have one name.
        #expect(repaired.items[old]?.name == "Same (2).txt")
    }

    @Test func aStalePlanChangesNothing() async throws {
        defer { folder.cleanUp() }
        let scene = try await scene()
        let mine = replica()
        _ = try await mine.sync(with: here.storage(), owner: owner, enable: true)
        let storage = try here.storage()
        // Nothing to repair.
        await #expect(throws: DriveError.conflict) { try await storage.planRepair(from: mine) }

        await restore(scene.snapshot, blobs: scene.blobs)
        let plan = try await storage.planRepair(from: mine)
        // A Mac that hadn't seen anything newer saves meanwhile.
        let late = try DriveV3Desk(host, in: folder.root, code: code).storage()
        let lateFile = try await add("Late.txt", 40, seed: 7, to: late)
        await #expect(throws: DriveError.conflict) { try await storage.repair(plan, from: mine) { _, _ in } }
        let repaired = try await storage.repair(storage.planRepair(from: mine), from: mine) { _, _ in }
        #expect(repaired.items[lateFile] != nil && repaired.items[scene.added] != nil)
    }

    @MainActor @Test func theAppOffersARepair() async throws {
        defer { folder.cleanUp() }
        let scene = try await scene()
        _ = try await here.storage().load()
        await restore(scene.snapshot, blobs: scene.blobs)
        let browser = DriveBrowser(storage: try here.storage(), library: DriveLibrary(root: folder.root.appending(path: "Library")), queue: .inMemory())
        await browser.load()
        #expect(browser.rolledBack && !browser.loaded && browser.problem == nil)
        browser.planRepair()
        try await finish(browser)
        #expect(browser.rolledBack && browser.repairPlan?.missing.isEmpty == true)
        browser.repair()
        try await finish(browser)
        // It reads the drive again once the repair is done.
        for _ in 0..<2_000 where !browser.loaded { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!browser.rolledBack && browser.loaded && browser.catalog.items.count == 2)
    }

    @Test func theScreenSaysWhatHappens() {
        func file(_ name: String) -> DriveItem { DriveItem(name: name, kind: .file) }
        func plan(_ missing: Int, _ lost: Int, compares: Bool = true) -> DriveRepair {
            DriveRepair(missing: (0..<missing).map { file("\($0)") }, lost: (0..<lost).map { file("\($0)") }, catalog: DriveCatalog(),
                        server: DriveV3State(sequence: 1, rev: nil, entries: [:], hashes: [:]), localRevision: compares ? 1 : nil)
        }
        #expect(plan(14, 1).summary == "Repair from This Mac puts back 14 items. 1 item can't be recovered.")
        #expect(plan(1, 0).summary == "Repair from This Mac puts back 1 item.")
        #expect(plan(0, 0).summary == "Nothing on this Mac is missing from the server's copy.")
        #expect(plan(0, 2).summary == "2 items can't be recovered.")
        #expect(plan(0, 0, compares: false).summary.contains("can't tell what is missing"))
    }

    @MainActor private func finish(_ browser: DriveBrowser) async throws {
        let clock = ContinuousClock(), timeout = clock.now.advanced(by: .seconds(30))
        while browser.busy != nil && clock.now < timeout { try await Task.sleep(for: .milliseconds(5)) }
        #expect(browser.busy == nil && browser.problem == nil)
    }
}
