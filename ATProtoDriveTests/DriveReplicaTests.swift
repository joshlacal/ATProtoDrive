import Foundation
import Testing
@testable import ATProtoDrive

@Suite("Offline My Drive")
struct DriveReplicaTests {
    private let owner = "did:plc:abcdefghijklmnopqrstuvwx"

    @Test func offlineEditSurvivesRestartAndRetryMergesIndependentRemoteChanges() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let space = DriveTestSpace()
        let remote = space.drive()
        let initial = try await DriveFiles.text("one", named: "Note.txt", parent: nil, catalog: DriveCatalog(), storage: remote)
        let id = try #require(initial.selection.first)
        let mac = DriveReplica(root: folder.root, account: owner)
        #expect(try await mac.snapshot() == nil)
        await #expect(throws: DriveError.offline) { try await mac.sync(with: remote, owner: owner) }
        let pinned = try await mac.sync(with: remote, owner: owner, enable: true)
        #expect(!pinned.status.pending)
        #expect(pinned.catalog.items == initial.catalog.items)
        await space.refuseWrites(after: 0)
        let edited = try await DriveFiles.text("offline", named: "Note.txt", parent: nil, catalog: pinned.catalog, storage: mac, replacing: id)
        await #expect(throws: DriveError.unsupportedServer) { try await mac.sync(with: remote, owner: owner) }
        let relaunched = DriveReplica(root: folder.root, account: owner)
        let snapshot = try await relaunched.snapshot()
        #expect(snapshot?.status.pending == true)
        #expect(snapshot?.catalog == edited.catalog)
        let latest = try #require(snapshot?.catalog.items[id]?.current)
        #expect(try await DriveFiles.read(latest, from: relaunched, maximum: 20) == Data("offline".utf8))
        await #expect(throws: DriveError.pendingChanges) { try await relaunched.moveToTrash() }
        await #expect(throws: DriveError.conflict) { try await mac.save(pinned.catalog) }
        await space.refuseWrites(after: nil)
        let other = try await DriveFiles.text("other device", named: "Other.txt", parent: nil,
                                              catalog: initial.catalog, storage: remote)
        let synchronized = try await relaunched.sync(with: remote, owner: owner)
        #expect(!synchronized.status.pending)
        #expect(synchronized.catalog.items.count == 2)
        #expect(synchronized.catalog.items[id]?.versions.count == 2)
        let newID = try #require(other.selection.first)
        let downloaded = try #require(synchronized.catalog.items[newID]?.current)
        #expect(try await DriveFiles.read(downloaded, from: mac, maximum: 20) == Data("other device".utf8))
        let cloud = try await remote.load()
        #expect(cloud.items == synchronized.catalog.items)
        #expect(try await DriveFiles.read(latest, from: remote, maximum: 20) == Data("offline".utf8))
        let unchanged = try await mac.sync(with: remote, owner: owner)
        #expect(unchanged.catalog == synchronized.catalog)
        #expect(try await remote.load() == cloud)
    }

    @Test func sameFileConflictSavesLocalVersionsBeforeTakingTheServerVersion() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let server = DriveTestSpace().drive()
        let start = try await DriveFiles.text("base", named: "Plan.md", parent: nil, catalog: DriveCatalog(), storage: server)
        let id = try #require(start.selection.first)
        let mac = DriveReplica(root: folder.root, account: owner)
        let initial = try await mac.sync(with: server, owner: owner, enable: true)
        let local = try await DriveFiles.text("local", named: "Plan.md", parent: nil, catalog: initial.catalog, storage: mac, replacing: id)
        let remote = try await DriveFiles.text("cloud", named: "Plan.md", parent: nil, catalog: start.catalog, storage: server, replacing: id)
        await #expect(throws: DriveError.offlineConflict) { try await mac.sync(with: server, owner: owner) }
        #expect(try await server.load() == remote.catalog)
        #expect(try await mac.load() == local.catalog)
        let resolved = try await mac.preserveAndRefresh(with: server, owner: owner, library: folder.disk)
        #expect(!resolved.status.pending)
        #expect(resolved.catalog.items == remote.catalog.items)
        #expect(try await server.load() == remote.catalog)
        let saved = try await folder.disk.load()
        let note = try #require(saved.items.values.first { $0.name == "Plan.md" })
        #expect(saved.ancestors(of: note).map(\.name) == ["Offline copy"])
        #expect(note.versions.count == 2)
        #expect(try await DriveFiles.read(note.versions[1], from: folder.disk, maximum: 20) == Data("local".utf8))
        let current = try #require(resolved.catalog.items[id]?.current)
        #expect(try await DriveFiles.read(current, from: mac, maximum: 20) == Data("cloud".utf8))
    }

    @Test func integrityCheckRepairsHistoryButNeverReplacesPendingWork() async throws {
        let harness = try DriveTestDirectory()
        defer { harness.cleanUp() }
        let server = DriveTestSpace().drive()
        let start = try await DriveFiles.text("original", named: "Plan.txt", parent: nil, catalog: DriveCatalog(), storage: server)
        let id = try #require(start.selection.first)
        let mac = DriveReplica(root: harness.root, account: owner)
        let pinned = try await mac.sync(with: server, owner: owner, enable: true)
        let edit = try await DriveFiles.text("local work", named: "Plan.txt", parent: nil, catalog: pinned.catalog, storage: mac, replacing: id)
        let versions = try #require(edit.catalog.items[id]?.versions)
        let hash = DriveFormat.digest(Data(owner.utf8))
        let blocks = harness.root.appendingPathComponent(hash).appendingPathComponent("Objects")
        let old = blocks.appendingPathComponent(try #require(versions.first?.blocks.first))
        let pending = blocks.appendingPathComponent(try #require(versions.last?.blocks.first))
        try Data("damaged!".utf8).write(to: old)
        let before = try await mac.snapshot()
        await #expect(throws: DriveError.invalidBlock) { try await mac.get(versions[0].blocks[0]) }
        #expect(try await mac.verifyOfflineFiles(with: server, owner: owner) == 1)
        #expect(try await mac.verifyOfflineFiles(with: server, owner: owner) == 0)
        #expect(try await mac.snapshot()?.status == before?.status)
        #expect(try await mac.load() == edit.catalog)
        #expect(try await server.load() == start.catalog)
        #expect(try Data(contentsOf: old) == Data("original".utf8))
        #expect(try Data(contentsOf: pending) == Data("local work".utf8))
        try Data("lost".utf8).write(to: pending)
        await #expect(throws: DriveError.invalidBlock) { try await mac.verifyOfflineFiles(with: server, owner: owner) }
        #expect(try await mac.snapshot()?.status.pending == true)
        #expect(try await mac.load() == edit.catalog)
        #expect(try await server.load() == start.catalog)
    }

    @Test func emptyNewerCatalogCannotSilentlyReplaceAnOfflineLibrary() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let server = DriveTestSpace().drive()
        let start = try await DriveFiles.text("original", named: "Plan.txt", parent: nil, catalog: DriveCatalog(), storage: server)
        let mac = DriveReplica(root: folder.root, account: owner)
        let pinned = try await mac.sync(with: server, owner: owner, enable: true)
        _ = try await server.save(DriveCatalog().atRevision(start.catalog.revision))
        await #expect(throws: DriveError.offlineConflict) { try await mac.sync(with: server, owner: owner) }
        #expect(try await mac.load() == pinned.catalog)
    }

    @Test func noCrossAccountStorageOrSync() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let other = "did:plc:bcdefghijklmnopqrstuvwxy"
        let alice = DriveReplica(root: dir.root, account: owner)
        let bob = DriveReplica(root: dir.root, account: other)
        let server = DriveTestSpace().drive()
        _ = try await alice.sync(with: server, owner: owner, enable: true)
        #expect(try await bob.snapshot() == nil)
        await #expect(throws: DriveError.accountChanged) { try await alice.sync(with: server, owner: other) }
        await #expect(throws: DriveError.accountChanged) { try await bob.sync(with: server, owner: owner, enable: true) }
    }

    @Test func sameNameAndDeletedParentConflictsDoNotHideOfflineWork() throws {
        var base = DriveCatalog()
        let folder = try base.createFolder(named: "Archive", parent: nil)
        var left = base
        _ = try left.createFolder(named: "Added offline", parent: folder)
        var right = base
        _ = try right.createFolder(named: "ADDED OFFLINE", parent: folder)
        #expect(throws: DriveError.offlineConflict) {
            try DriveCatalog.merge(base: base, local: left, remote: right.nextRevision())
        }
        var deleted = base
        try deleted.trash([folder])
        #expect(throws: DriveError.offlineConflict) {
            try DriveCatalog.merge(base: base, local: left, remote: deleted.nextRevision())
        }
        #expect(throws: DriveError.offlineConflict) {
            try DriveCatalog.merge(base: base, local: deleted, remote: left.nextRevision())
        }
        #expect(throws: DriveError.offlineConflict) {
            try DriveCatalog.merge(base: base.nextRevision(), local: left, remote: base)
        }
    }

    @Test func replicaStateAndDirectoryArePrivateAndExcludedFromBackup() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let remote = DriveTestSpace().drive()
        _ = try await DriveFiles.text("secret", named: "Private.txt", parent: nil, catalog: DriveCatalog(), storage: remote)
        let replica = DriveReplica(root: folder.root, account: owner)
        _ = try await replica.sync(with: remote, owner: owner, enable: true)

        let key = DriveFormat.digest(Data(owner.utf8))
        let replicaDir = folder.root.appendingPathComponent(key, isDirectory: true)
        let stateURL = replicaDir.appendingPathComponent("state.json")

        let dirMode = try FileManager.default.attributesOfItem(atPath: replicaDir.path)[.posixPermissions] as? Int
        let fileMode = try FileManager.default.attributesOfItem(atPath: stateURL.path)[.posixPermissions] as? Int
        let dirExcluded = try replicaDir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        let fileExcluded = try stateURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup

        #expect(dirMode == 0o700)
        #expect(fileMode == 0o600)
        #expect(dirExcluded == true)
        #expect(fileExcluded == true)
    }

    @Test func cacheBlockAfterPurgeDoesNotResurrectPlaintextObjects() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let remote = DriveTestSpace().drive()
        let change = try await DriveFiles.text("secret", named: "Private.txt", parent: nil, catalog: DriveCatalog(), storage: remote)
        let blockKey = try #require(change.catalog.items.values.first?.current?.blocks.first)

        let replica = DriveReplica(root: folder.root, account: owner)
        _ = try await replica.sync(with: remote, owner: owner, enable: true)
        try await replica.purgePermanently(discardingPendingEdits: true)

        let key = DriveFormat.digest(Data(owner.utf8))
        let replicaDir = folder.root.appendingPathComponent(key, isDirectory: true)
        #expect(!FileManager.default.fileExists(atPath: replicaDir.path))

        await #expect(throws: DriveError.offline) {
            try await replica.cacheBlock(Data("secret".utf8), key: blockKey)
        }
        #expect(!FileManager.default.fileExists(atPath: replicaDir.path))
    }

    @Test func purgePermanentlyWaitsForInFlightSyncLockBeforeRemovingReplica() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let baseRemote = DriveTestSpace().drive()
        _ = try await DriveFiles.text("initial", named: "Doc.txt", parent: nil, catalog: DriveCatalog(), storage: baseRemote)

        let replica = DriveReplica(root: folder.root, account: owner)
        _ = try await replica.sync(with: baseRemote, owner: owner, enable: true)

        // Update remote while holding a slow load so sync holds syncLockURL across network I/O.
        let entered = AsyncSignal()
        let release = AsyncSignal()
        let slowRemote = GatedDriveStorage(wrapping: baseRemote, onLoad: {
            await entered.signal()
            await release.wait()
        })

        let syncTask = Task {
            try await replica.sync(with: slowRemote, owner: owner, enable: false)
        }
        await entered.wait()

        // Without waiting, purgePermanently must see syncLockURL held and throw syncInProgress.
        await #expect(throws: DriveError.syncInProgress) {
            try await replica.purgePermanently(discardingPendingEdits: true, waitForLock: nil)
        }

        // With waitForLock, purgePermanently waits until sync finishes, then removes everything cleanly.
        let purgeTask = Task {
            try await replica.purgePermanently(discardingPendingEdits: true, waitForLock: .seconds(5))
        }
        await release.signal()
        _ = try await syncTask.value
        try await purgeTask.value

        let key = DriveFormat.digest(Data(owner.utf8))
        let replicaDir = folder.root.appendingPathComponent(key, isDirectory: true)
        #expect(!FileManager.default.fileExists(atPath: replicaDir.path))
    }
}

private actor AsyncSignal {
    private var signaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        signaled = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }

    func wait() async {
        if signaled { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

private struct GatedDriveStorage: DriveStorage {
    let base: any DriveStorage
    let onLoad: @Sendable () async -> Void

    init(wrapping base: any DriveStorage, onLoad: @escaping @Sendable () async -> Void) {
        self.base = base
        self.onLoad = onLoad
    }

    func load() async throws -> DriveCatalog {
        await onLoad()
        return try await base.load()
    }

    func get(_ key: String) async throws -> Data { try await base.get(key) }
    func put(_ data: Data, key: String) async throws { try await base.put(data, key: key) }
    func commit(_ catalog: DriveCatalog, replacing revision: Int) async throws {
        try await base.commit(catalog, replacing: revision)
    }
}
