import Foundation
import Testing
@testable import ATProtoDrive

@Suite("Drive workspace inline lenses & selective repair")
struct DriveWorkspaceLensTests {
    @MainActor @Test func inlineLensSwitchingPreservesFolderAndSelection() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root)
        let disk = library.disk

        var catalog = DriveCatalog()
        let docsID = try catalog.createFolder(named: "Docs", parent: nil)
        _ = try await disk.save(catalog)
        let saved = try await DriveFiles.text("Hello", named: "Plan.txt", parent: docsID, catalog: disk.load(), storage: disk)
        let fileID = try #require(saved.selection.first)

        let model = DriveBrowser(storage: disk, library: library, queue: .inMemory())
        await model.load()
        model.navigate(to: docsID, section: .files, selecting: fileID)

        #expect(model.activeLens == nil)
        #expect(!model.isShowingStorageLens)
        #expect(!model.supportsSyncAndVaultLenses)

        model.openLens(.storage)
        #expect(model.activeLens == .storage)
        #expect(model.isShowingStorageLens)
        #expect(model.dialog == nil)
        #expect(model.query.folder == docsID)
        #expect(model.selection == [fileID])

        model.closeLens()
        #expect(model.activeLens == nil)
        #expect(!model.isShowingStorageLens)
        #expect(model.query.folder == docsID)
        #expect(model.selection == [fileID])
    }

    @MainActor @Test func sessionLensRequestTargetsAccountDriveAndIncrementsToken() {
        let session = BrowserSession()
        let beforeToken = session.requestedDriveLensToken
        session.requestDriveLens(.offlineSync, for: "did:plc:alice")

        #expect(session.selectedSource == .accountDrive(accountDID: "did:plc:alice"))
        #expect(session.requestedDriveLens == .offlineSync)
        #expect(session.requestedDriveLensToken == beforeToken + 1)

        session.requestDriveLens(.vault, for: "did:plc:alice")
        #expect(session.requestedDriveLens == .vault)
        #expect(session.requestedDriveLensToken == beforeToken + 2)
    }

    @Test func selectiveRollbackRepairRestoresOnlyChosenItemsAndAncestors() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let host = DriveV3FakeHost()
        let owner = "did:plc:selective"
        let code = try DriveSpaceCipher.generateRecoveryCode()
        let desk = try DriveV3Desk(host, in: folder.root, code: code)
        let storage = try desk.storage()
        _ = try await storage.create(recoveryCode: code)

        let keptFile = try await DriveFiles.text("base", named: "Base.txt", parent: nil, catalog: storage.load(), storage: storage)
        let baseID = try #require(keptFile.selection.first)
        let snapshot = await host.snapshot()
        let blobs = await Set(host.blobs.keys)

        // Create a nested folder + two missing files after the snapshot.
        let before = try await storage.load()
        var draft = before
        let nestedID = try draft.createFolder(named: "Nested", parent: nil)
        _ = try await storage.save(draft, replacing: before)

        let alpha = try await DriveFiles.text("alpha content", named: "Alpha.txt", parent: nestedID, catalog: storage.load(), storage: storage)
        let alphaID = try #require(alpha.selection.first)
        let beta = try await DriveFiles.text("beta content", named: "Beta.txt", parent: nil, catalog: storage.load(), storage: storage)
        let betaID = try #require(beta.selection.first)

        let replica = DriveReplica(root: folder.root.appending(path: "Offline"), account: owner)
        _ = try await replica.sync(with: storage, owner: owner, enable: true)

        // Roll server back to the earlier snapshot.
        await host.rollBack(to: snapshot)
        for cid in await host.blobs.keys where !blobs.contains(cid) {
            await host.forgetBlob(cid)
        }

        let plan = try await storage.planRepair(from: replica)
        #expect(plan.selectableIDs.contains(alphaID))
        #expect(plan.selectableIDs.contains(betaID))
        #expect(plan.localCatalog?.items[alphaID] != nil)

        // Select only Alpha.txt; its ancestor folder Nested must be included, while Beta.txt is excluded.
        let filtered = try plan.selecting([alphaID])
        #expect(filtered.missing.map(\.id).contains(alphaID))
        #expect(!filtered.missing.map(\.id).contains(betaID))
        #expect(filtered.catalog.items[baseID] != nil)
        #expect(filtered.catalog.items[nestedID] != nil)
        #expect(filtered.catalog.items[alphaID] != nil)
        #expect(filtered.catalog.items[betaID] == nil)
    }

    @Test func replicaPinAndEvictTracksAvailabilityAndBlocksPendingEdits() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let host = DriveV3FakeHost()
        let owner = "did:plc:pinning"
        let code = try DriveSpaceCipher.generateRecoveryCode()
        let desk = try DriveV3Desk(host, in: folder.root, code: code)
        let storage = try desk.storage()
        _ = try await storage.create(recoveryCode: code)

        let added = try await DriveFiles.text("offline payload", named: "Spec.txt", parent: nil, catalog: storage.load(), storage: storage)
        let itemID = try #require(added.selection.first)

        let replica = DriveReplica(root: folder.root.appending(path: "Offline"), account: owner)
        _ = try await replica.sync(with: storage, owner: owner, enable: true)

        let catalog = try await replica.load()
        let item = try #require(catalog.items[itemID])
        let initialPinned = await replica.offlineItemAvailability(for: catalog)
        #expect(initialPinned.contains(itemID))

        // Evict the synced file from local cache.
        _ = try await replica.evictItem(item, in: catalog)
        let afterEvict = await replica.offlineItemAvailability(for: catalog)
        #expect(!afterEvict.contains(itemID))

        // Pin it back from remote storage.
        try await replica.pinItem(item, in: catalog, from: storage)
        let afterPin = await replica.offlineItemAvailability(for: catalog)
        #expect(afterPin.contains(itemID))

        // Make a pending local edit and verify eviction is refused with pendingChanges.
        _ = try await DriveFiles.text("unsynced edit", named: "Spec.txt", parent: nil, catalog: replica.load(), storage: replica, replacing: itemID)
        let dirtyCatalog = try await replica.load()
        let dirtyItem = try #require(dirtyCatalog.items[itemID])
        await #expect(throws: DriveError.pendingChanges) {
            _ = try await replica.evictItem(dirtyItem, in: dirtyCatalog)
        }
    }

    @Test func offlineItemAvailabilityHandlesZeroByteUncachedAndMixedFolders() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let host = DriveV3FakeHost()
        let owner = "did:plc:availability"
        let code = try DriveSpaceCipher.generateRecoveryCode()
        let desk = try DriveV3Desk(host, in: folder.root, code: code)
        let storage = try desk.storage()
        _ = try await storage.create(recoveryCode: code)

        // Create two folders: one with only a zero-byte file, and one with both zero-byte and non-empty files.
        let before = try await storage.load()
        var draft = before
        let zeroOnlyFolderID = try draft.createFolder(named: "ZeroOnly", parent: nil)
        let mixedFolderID = try draft.createFolder(named: "Mixed", parent: nil)
        _ = try await storage.save(draft, replacing: before)

        let emptyRoot = try await DriveFiles.text("", named: "Empty.txt", parent: nil, catalog: storage.load(), storage: storage)
        let emptyRootID = try #require(emptyRoot.selection.first)
        let uncachedRoot = try await DriveFiles.text("remote payload", named: "RemoteOnly.txt", parent: nil, catalog: storage.load(), storage: storage)
        let uncachedRootID = try #require(uncachedRoot.selection.first)

        let placeholder = try await DriveFiles.text("", named: "Placeholder.txt", parent: zeroOnlyFolderID, catalog: storage.load(), storage: storage)
        let placeholderID = try #require(placeholder.selection.first)

        let zeroInMixed = try await DriveFiles.text("", named: "Zero.txt", parent: mixedFolderID, catalog: storage.load(), storage: storage)
        let zeroInMixedID = try #require(zeroInMixed.selection.first)
        let payloadInMixed = try await DriveFiles.text("mixed payload", named: "Payload.txt", parent: mixedFolderID, catalog: storage.load(), storage: storage)
        let payloadInMixedID = try #require(payloadInMixed.selection.first)

        let replica = DriveReplica(root: folder.root.appending(path: "Offline"), account: owner)
        _ = try await replica.sync(with: storage, owner: owner, enable: true)

        let catalog = try await replica.load()
        let uncachedRootItem = try #require(catalog.items[uncachedRootID])
        let payloadInMixedItem = try #require(catalog.items[payloadInMixedID])
        let mixedFolderItem = try #require(catalog.items[mixedFolderID])

        // Initially all synced items (including zero-byte files and folders) are available offline.
        let initial = await replica.offlineItemAvailability(for: catalog)
        #expect(initial.contains(emptyRootID))
        #expect(initial.contains(uncachedRootID))
        #expect(initial.contains(placeholderID))
        #expect(initial.contains(zeroOnlyFolderID))
        #expect(initial.contains(zeroInMixedID))
        #expect(initial.contains(payloadInMixedID))
        #expect(initial.contains(mixedFolderID))

        // Evict the non-empty root file and the non-empty file inside Mixed.
        _ = try await replica.evictItem(uncachedRootItem, in: catalog)
        _ = try await replica.evictItem(payloadInMixedItem, in: catalog)

        let afterEvict = await replica.offlineItemAvailability(for: catalog)
        // Zero-byte files remain available without local blocks.
        #expect(afterEvict.contains(emptyRootID))
        #expect(afterEvict.contains(placeholderID))
        #expect(afterEvict.contains(zeroInMixedID))
        // Uncached non-empty files are no longer available.
        #expect(!afterEvict.contains(uncachedRootID))
        #expect(!afterEvict.contains(payloadInMixedID))
        // Folder with only zero-byte files stays available; mixed folder is unavailable while a child is uncached.
        #expect(afterEvict.contains(zeroOnlyFolderID))
        #expect(!afterEvict.contains(mixedFolderID))

        // Pinning the mixed folder restores availability for the folder and its uncached child, leaving RemoteOnly.txt uncached.
        try await replica.pinItem(mixedFolderItem, in: catalog, from: storage)
        let afterPinMixed = await replica.offlineItemAvailability(for: catalog)
        #expect(afterPinMixed.contains(mixedFolderID))
        #expect(afterPinMixed.contains(payloadInMixedID))
        #expect(afterPinMixed.contains(zeroInMixedID))
        #expect(!afterPinMixed.contains(uncachedRootID))
    }
}
