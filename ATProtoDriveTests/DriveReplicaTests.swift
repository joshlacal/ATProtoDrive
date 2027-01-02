import Foundation
import Testing
@testable import ATProtoDrive
@testable import DriveCore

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
        let synced = try await mac.sync(with: server, owner: owner)
        #expect(synced.status.hasConflicts)
        #expect(synced.status.conflictItemIDs == [id])
        #expect(try await server.load() == remote.catalog)
        let resolved = try await mac.preserveAndRefresh(with: server, owner: owner, library: folder.disk)
        #expect(!resolved.status.pending)
        #expect(!resolved.status.hasConflicts)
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
        let old = blocks.appendingPathComponent(try #require(versions.first?.blocks?.first))
        let pending = blocks.appendingPathComponent(try #require(versions.last?.blocks?.first))
        try Data("damaged!".utf8).write(to: old)
        let before = try await mac.snapshot()
        await #expect(throws: DriveError.invalidBlock) { try await mac.get(try #require(versions[0].blocks?[0])) }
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
        let leftChild = try left.createFolder(named: "Added offline", parent: folder)
        var right = base
        _ = try right.createFolder(named: "ADDED OFFLINE", parent: folder)
        let duplicateResult = try DriveCatalog.mergeWithConflicts(base: base, local: left, remote: right.nextRevision())
        #expect(duplicateResult.hasConflicts)
        #expect(duplicateResult.conflicts.contains(where: { $0.id == leftChild && $0.reason == .nameCollision }))

        var deleted = base
        try deleted.trash([folder])
        let remoteTrashResult = try DriveCatalog.mergeWithConflicts(base: base, local: left, remote: deleted.nextRevision())
        #expect(remoteTrashResult.hasConflicts)
        #expect(remoteTrashResult.conflicts.contains(where: { $0.reason == .trashVersusEdit }))

        let localTrashResult = try DriveCatalog.mergeWithConflicts(base: base, local: deleted, remote: left.nextRevision())
        #expect(localTrashResult.hasConflicts)
        #expect(localTrashResult.conflicts.contains(where: { $0.reason == .trashVersusEdit }))

        #expect(throws: DriveError.offlineConflict) {
            _ = try DriveCatalog.mergeWithConflicts(base: base.nextRevision(), local: left, remote: base)
        }
    }

    @Test func perFileConflictResolutionAppliesKeepLocalKeepRemoteAndKeepBothWithoutDuplicatingUntouchedFiles() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let server = DriveTestSpace().drive()
        let a = try await DriveFiles.text("base-a", named: "Alpha.md", parent: nil, catalog: DriveCatalog(), storage: server)
        let aID = try #require(a.selection.first)
        let b = try await DriveFiles.text("base-b", named: "Beta.md", parent: nil, catalog: a.catalog, storage: server)
        let bID = try #require(b.selection.first)
        let c = try await DriveFiles.text("base-c", named: "Gamma.md", parent: nil, catalog: b.catalog, storage: server)
        let cID = try #require(c.selection.first)
        let untouched = try await DriveFiles.text("steady", named: "Untouched.txt", parent: nil, catalog: c.catalog, storage: server)
        let untouchedID = try #require(untouched.selection.first)

        let mac = DriveReplica(root: folder.root, account: owner)
        let initial = try await mac.sync(with: server, owner: owner, enable: true)

        // Edit Alpha, Beta, Gamma on both sides
        let l1 = try await DriveFiles.text("local-a", named: "Alpha.md", parent: nil, catalog: initial.catalog, storage: mac, replacing: aID)
        let l2 = try await DriveFiles.text("local-b", named: "Beta.md", parent: nil, catalog: l1.catalog, storage: mac, replacing: bID)
        _ = try await DriveFiles.text("local-c", named: "Gamma.md", parent: nil, catalog: l2.catalog, storage: mac, replacing: cID)

        let r1 = try await DriveFiles.text("remote-a", named: "Alpha.md", parent: nil, catalog: untouched.catalog, storage: server, replacing: aID)
        let r2 = try await DriveFiles.text("remote-b", named: "Beta.md", parent: nil, catalog: r1.catalog, storage: server, replacing: bID)
        _ = try await DriveFiles.text("remote-c", named: "Gamma.md", parent: nil, catalog: r2.catalog, storage: server, replacing: cID)

        let synced = try await mac.sync(with: server, owner: owner)
        #expect(synced.status.hasConflicts)
        #expect(synced.status.conflictItemIDs == Set([aID, bID, cID]))
        #expect(synced.status.conflicts.allSatisfy { $0.reason == .concurrentEdit })

        let resolved = try await mac.resolveConflicts([
            aID: .keepLocal,
            bID: .keepRemote,
            cID: .keepBoth
        ], with: server, owner: owner)
        #expect(!resolved.status.pending)
        #expect(!resolved.status.hasConflicts)

        // Untouched file is never duplicated
        #expect(resolved.catalog.items.values.filter { $0.name == "Untouched.txt" }.count == 1)
        #expect(resolved.catalog.items[untouchedID] != nil)

        // Alpha kept local as current while preserving remote version in history
        let alphaCurrent = try #require(resolved.catalog.items[aID]?.current)
        #expect(try await DriveFiles.read(alphaCurrent, from: mac, maximum: 32) == Data("local-a".utf8))
        #expect((resolved.catalog.items[aID]?.versions.count ?? 0) >= 3)

        // Beta kept remote
        let betaCurrent = try #require(resolved.catalog.items[bID]?.current)
        #expect(try await DriveFiles.read(betaCurrent, from: mac, maximum: 32) == Data("remote-b".utf8))

        // Gamma kept both: original ID has remote, copy has local
        let gammaRemote = try #require(resolved.catalog.items[cID]?.current)
        #expect(try await DriveFiles.read(gammaRemote, from: mac, maximum: 32) == Data("remote-c".utf8))
        let gammaCopy = try #require(resolved.catalog.items.values.first { $0.id != cID && $0.name.hasPrefix("Gamma") })
        let gammaCopyCurrent = try #require(gammaCopy.current)
        #expect(try await DriveFiles.read(gammaCopyCurrent, from: mac, maximum: 32) == Data("local-c".utf8))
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

    @Test func mergeWithConflictsIsolatesAllConflictReasonsWhileMergingCleanEdits() throws {
        var base = DriveCatalog()
        let folderA = try base.createFolder(named: "FolderA", parent: nil)
        let folderB = try base.createFolder(named: "FolderB", parent: nil)
        let cleanID = UUID()
        let sharedID = UUID()
        let v1 = DriveVersion(size: 0, blocks: [])
        try base.insert(DriveItem(id: cleanID, parent: folderA, name: "Clean.txt", kind: .file, versions: [v1]))
        try base.insert(DriveItem(id: sharedID, parent: folderA, name: "Shared.md", kind: .file, versions: [v1]))

        // 1. Concurrent edit + clean sibling edit
        var local = base
        try local.rename(cleanID, to: "Clean-edited.txt")
        try local.rename(sharedID, to: "Shared-local.md")
        var remote = base
        try remote.rename(sharedID, to: "Shared-remote.md")

        let concurrent = try DriveCatalog.mergeWithConflicts(base: base, local: local, remote: remote.nextRevision())
        #expect(concurrent.catalog.items[cleanID]?.name == "Clean-edited.txt")
        #expect(concurrent.catalog.items[sharedID]?.name == "Shared-remote.md")
        #expect(concurrent.conflicts.count == 1)
        #expect(concurrent.conflicts[0].id == sharedID)
        #expect(concurrent.conflicts[0].reason == .concurrentEdit)
        #expect(concurrent.conflicts[0].localItem?.name == "Shared-local.md")
        #expect(concurrent.conflicts[0].remoteItem?.name == "Shared-remote.md")

        // 2. Case-insensitive name collision
        var localCollision = base
        let localNewID = try localCollision.createFolder(named: "Added offline", parent: folderA)
        var remoteCollision = base
        let remoteNewID = try remoteCollision.createFolder(named: "ADDED OFFLINE", parent: folderA)

        let nameConflict = try DriveCatalog.mergeWithConflicts(base: base, local: localCollision, remote: remoteCollision.nextRevision())
        #expect(nameConflict.catalog.items[remoteNewID] != nil)
        #expect(nameConflict.catalog.items[localNewID] == nil)
        #expect(nameConflict.conflicts.count == 1)
        #expect(nameConflict.conflicts[0].id == localNewID)
        #expect(nameConflict.conflicts[0].reason == .nameCollision)
        #expect(nameConflict.conflicts[0].remoteItem?.id == remoteNewID)

        // 3. Invalid location (folder cycle: local moves A into B, remote moves B into A)
        var localCycle = base
        try localCycle.move([folderA], into: folderB)
        var remoteCycle = base
        try remoteCycle.move([folderB], into: folderA)

        let cycleConflict = try DriveCatalog.mergeWithConflicts(base: base, local: localCycle, remote: remoteCycle.nextRevision())
        try cycleConflict.catalog.validate()
        #expect(cycleConflict.conflicts.count == 1)
        #expect(cycleConflict.conflicts[0].id == folderA)
        #expect(cycleConflict.conflicts[0].reason == .invalidLocation)

        // 4. Trash-versus-edit (both directions)
        var localAddChild = base
        let childID = try localAddChild.createFolder(named: "Child", parent: folderA)
        var remoteTrashFolder = base
        try remoteTrashFolder.trash([folderA])

        let remoteTrashConflict = try DriveCatalog.mergeWithConflicts(base: base, local: localAddChild, remote: remoteTrashFolder.nextRevision())
        #expect(remoteTrashConflict.conflicts.count == 1)
        #expect(remoteTrashConflict.conflicts[0].id == childID)
        #expect(remoteTrashConflict.conflicts[0].reason == .trashVersusEdit)

        let localTrashConflict = try DriveCatalog.mergeWithConflicts(base: base, local: remoteTrashFolder, remote: localAddChild.nextRevision())
        #expect(localTrashConflict.conflicts.count == 1)
        #expect(localTrashConflict.conflicts[0].id == folderA)
        #expect(localTrashConflict.conflicts[0].reason == .trashVersusEdit)
    }

    @Test func partialSyncPublishesCleanEditsAndPerItemResolutionResolvesWithoutFullCopy() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let server = DriveTestSpace().drive()

        var seedCatalog = DriveCatalog()
        let docsID = try seedCatalog.createFolder(named: "Docs", parent: nil)
        seedCatalog = try await server.save(seedCatalog)
        let seedClean = try await DriveFiles.text("clean v1", named: "Clean.txt", parent: docsID, catalog: seedCatalog, storage: server)
        let cleanID = try #require(seedClean.selection.first)
        let seedShared = try await DriveFiles.text("shared v1", named: "Shared.md", parent: docsID, catalog: seedClean.catalog, storage: server)
        let sharedID = try #require(seedShared.selection.first)

        let mac = DriveReplica(root: folder.root, account: owner)
        let pinned = try await mac.sync(with: server, owner: owner, enable: true)

        // Offline edits to BOTH Clean.txt and Shared.md
        let localClean = try await DriveFiles.text("clean v2 local", named: "Clean.txt", parent: docsID, catalog: pinned.catalog, storage: mac, replacing: cleanID)
        _ = try await DriveFiles.text("shared v2 local", named: "Shared.md", parent: docsID, catalog: localClean.catalog, storage: mac, replacing: sharedID)

        // Server edit to ONLY Shared.md
        _ = try await DriveFiles.text("shared v2 remote", named: "Shared.md", parent: docsID, catalog: seedShared.catalog, storage: server, replacing: sharedID)

        // Sync publishes Clean.txt immediately while isolating ONLY Shared.md
        let synced = try await mac.sync(with: server, owner: owner)
        #expect(!synced.status.pending)
        #expect(synced.status.conflicts.count == 1)
        #expect(synced.status.conflicts[0].id == sharedID)
        #expect(synced.status.conflicts[0].relativePath == "Docs/Shared.md")
        #expect(synced.status.conflicts[0].reason == .concurrentEdit)

        let serverAfterSync = try await server.load()
        let serverCleanVer = try #require(serverAfterSync.items[cleanID]?.current)
        #expect(try await DriveFiles.read(serverCleanVer, from: server, maximum: 64) == Data("clean v2 local".utf8))
        let serverSharedVer = try #require(serverAfterSync.items[sharedID]?.current)
        #expect(try await DriveFiles.read(serverSharedVer, from: server, maximum: 64) == Data("shared v2 remote".utf8))

        // Local conflict block is still intact on disk and replica cannot be trashed while unresolved
        await #expect(throws: DriveError.pendingChanges) { try await mac.moveToTrash() }

        // Resolve Shared.md with Keep Both: creates sibling conflicted copy inside My Drive / Docs
        let resolved = try await mac.resolveConflict(sharedID, resolution: .keepBoth, with: server, owner: owner)
        #expect(!resolved.status.hasConflicts)
        #expect(!resolved.status.pending)

        let finalServer = try await server.load()
        let conflictedCopy = try #require(finalServer.items.values.first {
            $0.parent == docsID && $0.name == "Shared (Conflicted Copy).md"
        })
        let copyVer = try #require(conflictedCopy.current)
        #expect(try await DriveFiles.read(copyVer, from: server, maximum: 64) == Data("shared v2 local".utf8))
        let keptServerVer = try #require(finalServer.items[sharedID]?.current)
        #expect(try await DriveFiles.read(keptServerVer, from: server, maximum: 64) == Data("shared v2 remote".utf8))

        // On My Mac remains untouched (empty)
        #expect(try await folder.disk.load().items.isEmpty)
    }

    @Test func perItemKeepLocalKeepRemoteAndBulkResolution() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let server = DriveTestSpace().drive()

        let f1 = try await DriveFiles.text("a1", named: "Alpha.txt", parent: nil, catalog: DriveCatalog(), storage: server)
        let alphaID = try #require(f1.selection.first)
        let f2 = try await DriveFiles.text("b1", named: "Beta.txt", parent: nil, catalog: f1.catalog, storage: server)
        let betaID = try #require(f2.selection.first)

        let mac = DriveReplica(root: folder.root, account: owner)
        let pinned = try await mac.sync(with: server, owner: owner, enable: true)

        let l1 = try await DriveFiles.text("a-local", named: "Alpha.txt", parent: nil, catalog: pinned.catalog, storage: mac, replacing: alphaID)
        _ = try await DriveFiles.text("b-local", named: "Beta.txt", parent: nil, catalog: l1.catalog, storage: mac, replacing: betaID)
        let r1 = try await DriveFiles.text("a-remote", named: "Alpha.txt", parent: nil, catalog: f2.catalog, storage: server, replacing: alphaID)
        _ = try await DriveFiles.text("b-remote", named: "Beta.txt", parent: nil, catalog: r1.catalog, storage: server, replacing: betaID)

        let synced = try await mac.sync(with: server, owner: owner)
        #expect(synced.status.conflictItemIDs == [alphaID, betaID])

        // Resolve Alpha with keepLocal and Beta with keepRemote in one atomic batch
        let resolved = try await mac.resolveConflicts(
            [alphaID: .keepLocal, betaID: .keepRemote],
            with: server,
            owner: owner
        )
        #expect(!resolved.status.hasConflicts)

        let cloud = try await server.load()
        let alphaVer = try #require(cloud.items[alphaID]?.current)
        let betaVer = try #require(cloud.items[betaID]?.current)
        #expect(try await DriveFiles.read(alphaVer, from: server, maximum: 64) == Data("a-local".utf8))
        #expect(try await DriveFiles.read(betaVer, from: server, maximum: 64) == Data("b-remote".utf8))
    }

    @Test func cacheBlockAfterPurgeDoesNotResurrectPlaintextObjects() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let remote = DriveTestSpace().drive()
        let change = try await DriveFiles.text("secret", named: "Private.txt", parent: nil, catalog: DriveCatalog(), storage: remote)
        let blockKey = try #require(change.catalog.items.values.first?.current?.blocks?.first)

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

    @Test func verifyOfflineFilesRepairsConcurrentlyWithSingleCatalogLoadAndCancellation() async throws {
        final class ProgressRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [Int64] = []
            func record(_ value: Int64) { lock.withLock { values.append(value) } }
            var recorded: [Int64] { lock.withLock { values } }
        }

        actor TrackedVerifyStorage: DriveBlockStorage {
            private let inner: SpaceDriveStorage
            private var delay: Duration = .milliseconds(25)
            private var loadCalls = 0
            private var activeGets = 0
            private var peakGets = 0
            private var startedGets = 0
            private var waitTarget = 0
            private var waitContinuation: CheckedContinuation<Void, Never>?

            init(inner: SpaceDriveStorage) { self.inner = inner }

            func setDelay(_ delay: Duration) { self.delay = delay }
            func resetStats() { loadCalls = 0; activeGets = 0; peakGets = 0; startedGets = 0 }
            func stats() -> (loads: Int, peakGets: Int, startedGets: Int) { (loadCalls, peakGets, startedGets) }

            func waitForStarted(_ target: Int) async {
                if startedGets >= target { return }
                waitTarget = target
                await withCheckedContinuation { continuation in
                    if startedGets >= target {
                        continuation.resume()
                    } else {
                        waitContinuation = continuation
                    }
                }
            }

            func load() async throws -> DriveCatalog {
                loadCalls += 1
                return try await inner.load()
            }

            func holds(_ key: String) async -> Bool { await inner.holds(key) }
            func put(_ data: Data, key: String) async throws { try await inner.put(data, key: key) }
            func commit(_ catalog: DriveCatalog, replacing before: DriveCatalog, from source: any DriveReadable,
                        progress: @escaping DriveProgress) async throws -> DriveCatalog {
                try await inner.commit(catalog, replacing: before, from: source, progress: progress)
            }

            func get(_ key: String) async throws -> Data {
                startedGets += 1
                activeGets += 1
                peakGets = max(peakGets, activeGets)
                if waitTarget > 0, startedGets >= waitTarget, let continuation = waitContinuation {
                    waitContinuation = nil
                    waitTarget = 0
                    continuation.resume()
                }
                defer { activeGets -= 1 }
                try await Task.sleep(for: delay)
                return try await inner.get(key)
            }
        }

        let harness = try DriveTestDirectory()
        defer { harness.cleanUp() }
        let server = DriveTestSpace().drive()
        var payload = Data(capacity: 6 * DriveFormat.blockSize + 77)
        for index in 0..<6 {
            payload.append(Data(repeating: UInt8(index + 11), count: DriveFormat.blockSize))
        }
        payload.append(Data(repeating: 0x7A, count: 77))
        let fileURL = try harness.file("MultiBlock.bin", bytes: payload)
        let uploaded = try await DriveFiles.importItems([fileURL], into: nil, catalog: DriveCatalog(), storage: server)
        let id = try #require(uploaded.selection.first)
        let version = try #require(uploaded.catalog.items[id]?.current)
        let keys = try #require(version.blocks)
        #expect(keys.count == 7)

        let mac = DriveReplica(root: harness.root, account: owner)
        _ = try await mac.sync(with: server, owner: owner, enable: true)

        let hash = DriveFormat.digest(Data(owner.utf8))
        let objectsDir = harness.root.appendingPathComponent(hash).appendingPathComponent("Objects")
        for key in keys {
            try Data("corrupt".utf8).write(to: objectsDir.appendingPathComponent(key))
        }

        let tracked = TrackedVerifyStorage(inner: server)
        let progress = ProgressRecorder()
        let repaired = try await mac.verifyOfflineFiles(with: tracked, owner: owner) { done, _ in
            progress.record(done)
        }
        let repairStats = await tracked.stats()
        #expect(repaired == keys.count)
        #expect(repairStats.loads == 1)
        #expect(repairStats.peakGets > 1)
        #expect(repairStats.peakGets <= DriveBlockRunner.defaultMaxConcurrency)
        #expect(progress.recorded.last == Int64(payload.count))
        #expect(zip(progress.recorded, progress.recorded.dropFirst()).allSatisfy { $0 <= $1 })
        #expect(try await DriveFiles.read(version, from: mac, maximum: payload.count) == payload)

        // When all blocks are intact, remote.load() is never called.
        #expect(try await mac.verifyOfflineFiles(with: tracked, owner: owner) == 0)
        #expect(await tracked.stats().loads == 1)

        // Cancellation stops queued repairs promptly.
        for key in keys {
            try Data("corrupt-again".utf8).write(to: objectsDir.appendingPathComponent(key))
        }
        await tracked.resetStats()
        await tracked.setDelay(.seconds(5))
        let task = Task {
            try await mac.verifyOfflineFiles(with: tracked, owner: owner)
        }
        await tracked.waitForStarted(2)
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // Expected cancellation propagation.
        }
        #expect(await tracked.stats().startedGets <= DriveBlockRunner.defaultMaxConcurrency)
    }

    @Test func statValidatedCacheReusesDecodedStateAndInvalidatesAcrossInstances() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let server = DriveTestSpace().drive()
        let initial = try await DriveFiles.text("one", named: "Note.txt", parent: nil, catalog: DriveCatalog(), storage: server)
        let id = try #require(initial.selection.first)

        let writer = DriveReplica(root: folder.root, account: owner)
        let pinned = try await writer.sync(with: server, owner: owner, enable: true)

        // Fresh reader decodes state.json once across back-to-back accessor calls.
        let reader = DriveReplica(root: folder.root, account: owner)
        #expect(await reader.stateDecodeCount == 0)
        let snap = try await reader.snapshot()
        let pending = try await reader.pendingItemIDs()
        let baseRev = try await reader.baseRevision()
        let mode = try await reader.syncMode()
        let combined = try await reader.readState()

        #expect(await reader.stateDecodeCount == 1)
        #expect(snap?.catalog == pinned.catalog)
        #expect(pending.isEmpty)
        #expect(baseRev == initial.catalog.revision)
        #expect(mode == .fullOffline)
        #expect(combined?.snapshot.catalog == pinned.catalog)
        #expect(combined?.pendingItemIDs.isEmpty == true)
        #expect(combined?.baseRevision == initial.catalog.revision)
        #expect(combined?.syncMode == .fullOffline)

        // Another process / instance atomically replaces state.json -> reader invalidates cache on next read.
        let edited = try await DriveFiles.text("two", named: "Note.txt", parent: nil, catalog: pinned.catalog, storage: writer, replacing: id)
        let updated = try await reader.readState()
        #expect(await reader.stateDecodeCount == 2)
        #expect(updated?.snapshot.catalog == edited.catalog)
        #expect(updated?.pendingItemIDs == [id])

        // Subsequent reads on the same updated file hit the cache again.
        _ = try await reader.snapshot()
        _ = try await reader.baseRevision()
        #expect(await reader.stateDecodeCount == 2)

        // Removing state.json clears the in-memory cache rather than returning stale data.
        let key = DriveFormat.digest(Data(owner.utf8))
        let stateURL = folder.root.appendingPathComponent(key, isDirectory: true).appendingPathComponent("state.json")
        try FileManager.default.removeItem(at: stateURL)
        #expect(try await reader.snapshot() == nil)
        #expect(try await reader.readState() == nil)
    }

    @Test func commitStillValidatesCatalogWithoutDoubleEncoding() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let server = DriveTestSpace().drive()
        let initial = try await DriveFiles.text("one", named: "Note.txt", parent: nil, catalog: DriveCatalog(), storage: server)

        let replica = DriveReplica(root: folder.root, account: owner)
        let pinned = try await replica.sync(with: server, owner: owner, enable: true)

        // Unlisted version on schema 1 replica must still be rejected.
        let unlistedVersion = DriveVersion(size: 5, blocks: nil)
        let unlistedItem = DriveItem(parent: nil, name: "Unlisted.txt", kind: .file, versions: [unlistedVersion])
        var unlistedItems = pinned.catalog.items
        unlistedItems[unlistedItem.id] = unlistedItem
        let unlistedCatalog = DriveCatalog(revision: pinned.catalog.revision + 1, items: unlistedItems)
        await #expect(throws: DriveError.invalidData) {
            try await replica.commit(unlistedCatalog, replacing: pinned.catalog.revision, waitForLock: .seconds(5))
        }

        // Invalid item name must still be rejected by DriveCatalog.validate().
        let badItem = DriveItem(parent: nil, name: "bad/name.txt", kind: .file, versions: [DriveVersion(size: 0, blocks: [])])
        var badItems = pinned.catalog.items
        badItems[badItem.id] = badItem
        let badCatalog = DriveCatalog(revision: pinned.catalog.revision + 1, items: badItems)
        await #expect(throws: DriveError.invalidName) {
            try await replica.commit(badCatalog, replacing: pinned.catalog.revision, waitForLock: .seconds(5))
        }

        #expect(try await replica.snapshot()?.catalog.items == initial.catalog.items)
    }

    @Test func localSnapshotAndBlockAvailabilityDetectCachedAndCloudOnlyFiles() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let remote = DriveTestSpace().drive()
        let first = try await DriveFiles.text("cached body", named: "Cached.txt", parent: nil, catalog: DriveCatalog(), storage: remote)
        let cachedID = try #require(first.selection.first)
        let second = try await DriveFiles.text("cloud only body", named: "Uncached.txt", parent: nil, catalog: first.catalog, storage: remote)
        let uncachedID = try #require(second.selection.first)

        let replica = DriveReplica(root: folder.root, account: owner)
        #expect(!DriveReplica.hasLocalSnapshot(root: folder.root, account: owner))
        #expect(!replica.hasLocalSnapshot)

        let synced = try await replica.sync(with: remote, owner: owner, enable: true)
        #expect(DriveReplica.hasLocalSnapshot(root: folder.root, account: owner))
        #expect(replica.hasLocalSnapshot)

        let allAvailable = await replica.localBlockAvailability(for: synced.catalog)
        #expect(allAvailable == Set([cachedID, uncachedID]))

        let uncachedVersion = try #require(synced.catalog.items[uncachedID]?.current)
        let missingKey = try #require(uncachedVersion.blocks?.first)
        let hash = DriveFormat.digest(Data(owner.utf8))
        let blockURL = folder.root
            .appendingPathComponent(hash, isDirectory: true)
            .appendingPathComponent("Objects", isDirectory: true)
            .appendingPathComponent(missingKey)
        try FileManager.default.removeItem(at: blockURL)

        let cachedVersion = try #require(synced.catalog.items[cachedID]?.current)
        #expect(await replica.hasAllBlocksLocally(for: cachedVersion))
        #expect(!(await replica.hasAllBlocksLocally(for: uncachedVersion)))

        let partialAvailability = await replica.localBlockAvailability(for: synced.catalog)
        #expect(partialAvailability.contains(cachedID))
        #expect(!partialAvailability.contains(uncachedID))

        await #expect(throws: DriveError.offline) {
            _ = try await replica.get(missingKey)
        }
    }

    @Test func catalogLevelConflictPersistsAcrossInstancesBlocksRemovalAndClearsOnSync() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let account = "did:plc:catconflict-\(UUID().uuidString.lowercased())"
        let server = DriveTestSpace().drive()
        let initial = try await DriveFiles.text("one", named: "Note.txt", parent: nil, catalog: DriveCatalog(), storage: server)

        let writer = DriveReplica(root: folder.root, account: account)
        _ = try await writer.sync(with: server, owner: account, enable: true)

        // Persist catalog-level conflict flag and verify it survives across a fresh DriveReplica instance.
        let flagged = try #require(try await writer.setCatalogLevelConflict(true))
        #expect(flagged.status.catalogLevelConflict == true)
        #expect(flagged.status.hasConflicts == true)

        let reader = DriveReplica(root: folder.root, account: account)
        let persisted = try #require(try await reader.snapshot())
        #expect(persisted.status.catalogLevelConflict == true)
        #expect(persisted.status.hasConflicts == true)

        // moveToTrash and non-discarding purgePermanently refuse removal while catalogLevelConflict is active.
        await #expect(throws: DriveError.pendingChanges) {
            try await reader.moveToTrash()
        }
        await #expect(throws: DriveError.pendingChanges) {
            try await reader.purgePermanently(discardingPendingEdits: false)
        }

        // Local edits preserve the catalogLevelConflict flag until reconciled.
        let edited = try await DriveFiles.text("two", named: "Note.txt", parent: nil, catalog: persisted.catalog, storage: writer, replacing: try #require(initial.selection.first))
        #expect(edited.catalog.items.count == 1)
        let afterEdit = try #require(try await reader.snapshot())
        #expect(afterEdit.status.catalogLevelConflict == true)

        // Successful sync clears catalogLevelConflict.
        let synced = try await writer.sync(with: server, owner: account)
        #expect(synced.status.catalogLevelConflict == false)
        #expect(synced.status.hasConflicts == false)

        // preserveAndRefresh also clears catalogLevelConflict.
        _ = try await writer.setCatalogLevelConflict(true)
        let refreshed = try await writer.preserveAndRefresh(with: server, owner: account, library: folder.disk)
        #expect(refreshed.status.catalogLevelConflict == false)
        #expect(refreshed.status.hasConflicts == false)
    }

    @Test func legacyStateJSONWithoutCatalogLevelConflictDecodesCleanly() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let account = "did:plc:legacyjson-\(UUID().uuidString.lowercased())"
        let server = DriveTestSpace().drive()
        _ = try await DriveFiles.text("legacy", named: "Legacy.txt", parent: nil, catalog: DriveCatalog(), storage: server)

        let replica = DriveReplica(root: folder.root, account: account)
        _ = try await replica.sync(with: server, owner: account, enable: true)
        _ = try await replica.setCatalogLevelConflict(true)

        // Strip catalogLevelConflict from state.json to simulate a pre-change on-disk state file.
        let key = DriveFormat.digest(Data(account.utf8))
        let stateURL = folder.root.appendingPathComponent(key, isDirectory: true).appendingPathComponent("state.json")
        let raw = try Data(contentsOf: stateURL)
        var json = try #require(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        #expect(json.removeValue(forKey: "catalogLevelConflict") != nil)
        try JSONSerialization.data(withJSONObject: json).write(to: stateURL, options: .atomic)

        let fresh = DriveReplica(root: folder.root, account: account)
        let snapshot = try #require(try await fresh.snapshot())
        #expect(snapshot.status.catalogLevelConflict == false)
        #expect(snapshot.status.hasConflicts == false)
    }

    @Test func guardedSetCatalogLevelConflictDoesNotClobberNewerSync() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let account = "did:plc:guardedretry-\(UUID().uuidString.lowercased())"
        let server = DriveTestSpace().drive()
        _ = try await DriveFiles.text("initial", named: "Guarded.txt", parent: nil, catalog: DriveCatalog(), storage: server)

        let replica = DriveReplica(root: folder.root, account: account)
        _ = try await replica.sync(with: server, owner: account, enable: true)
        let beforeState = try #require(try await replica.readState())

        // A newer sync completes before a delayed retry runs.
        try await Task.sleep(for: .milliseconds(5))
        let newer = try await replica.sync(with: server, owner: account)
        #expect(newer.status.catalogLevelConflict == false)

        let skipped = try #require(try await replica.setCatalogLevelConflict(
            true,
            onlyIfLastSyncEquals: beforeState.snapshot.status.lastSync,
            onlyIfBaseRevisionEquals: beforeState.baseRevision
        ))
        #expect(skipped.status.catalogLevelConflict == false)
        #expect(try await replica.snapshot()?.status.catalogLevelConflict == false)

        // When the baseline still matches, the guarded write persists normally.
        let currentState = try #require(try await replica.readState())
        let applied = try #require(try await replica.setCatalogLevelConflict(
            true,
            onlyIfLastSyncEquals: currentState.snapshot.status.lastSync,
            onlyIfBaseRevisionEquals: currentState.baseRevision
        ))
        #expect(applied.status.catalogLevelConflict == true)
        #expect(try await replica.snapshot()?.status.catalogLevelConflict == true)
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

private struct GatedDriveStorage: DriveBlockStorage {
    let base: any DriveBlockStorage
    let onLoad: @Sendable () async -> Void

    init(wrapping base: any DriveBlockStorage, onLoad: @escaping @Sendable () async -> Void) {
        self.base = base
        self.onLoad = onLoad
    }

    func load() async throws -> DriveCatalog {
        await onLoad()
        return try await base.load()
    }

    func get(_ key: String) async throws -> Data { try await base.get(key) }
    func put(_ data: Data, key: String) async throws { try await base.put(data, key: key) }
    func holds(_ key: String) async -> Bool { await base.holds(key) }
    func commit(_ catalog: DriveCatalog, replacing before: DriveCatalog, from source: any DriveReadable,
                progress: @escaping DriveProgress) async throws -> DriveCatalog {
        try await base.commit(catalog, replacing: before, from: source, progress: progress)
    }
}
