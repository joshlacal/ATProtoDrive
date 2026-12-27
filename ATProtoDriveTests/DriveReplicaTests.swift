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
        let leftChild = try left.createFolder(named: "Added offline", parent: folder)
        var right = base
        _ = try right.createFolder(named: "ADDED OFFLINE", parent: folder)
        let duplicateResult = try DriveCatalog.merge(base: base, local: left, remote: right.nextRevision())
        #expect(duplicateResult.hasConflicts)
        #expect(duplicateResult.conflicts.contains(where: { $0.id == leftChild && $0.reason == .duplicateName }))

        var deleted = base
        try deleted.trash([folder])
        let remoteTrashResult = try DriveCatalog.merge(base: base, local: left, remote: deleted.nextRevision())
        #expect(remoteTrashResult.hasConflicts)
        #expect(remoteTrashResult.conflicts.contains(where: { $0.reason == .trashMismatch }))

        let localTrashResult = try DriveCatalog.merge(base: base, local: deleted, remote: left.nextRevision())
        #expect(localTrashResult.hasConflicts)
        #expect(localTrashResult.conflicts.contains(where: { $0.reason == .trashMismatch }))

        let rollbackResult = try DriveCatalog.merge(base: base.nextRevision(), local: left, remote: base)
        #expect(rollbackResult.hasConflicts)
        #expect(rollbackResult.conflicts.contains(where: { $0.reason == .revisionRollback }))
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

        await #expect(throws: DriveError.offlineConflict) { try await mac.sync(with: server, owner: owner) }
        let manifest = try #require(await mac.conflictManifest())
        #expect(Set(manifest.records.map(\.id)) == Set([aID, bID, cID]))
        #expect(manifest.records.allSatisfy { $0.reason == .divergentEdit })

        let resolved = try await mac.resolveConflicts(with: server, owner: owner, resolutions: [
            aID: .keepLocal,
            bID: .keepRemote,
            cID: .keepBoth
        ])
        #expect(!resolved.status.pending)
        #expect(await mac.conflictManifest() == nil)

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
}
