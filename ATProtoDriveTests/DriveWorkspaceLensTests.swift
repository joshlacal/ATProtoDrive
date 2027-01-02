import DriveCore
import Foundation
import Petrel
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

    @MainActor @Test func sessionLensRequestTargetsSyncAndVaultDestinationAndRecordsHistory() {
        let did = "did:plc:alice"
        let session = BrowserSession(selectedSource: .account(did: did, destination: .drive))
        let beforeToken = session.requestedDriveLensToken

        session.requestDriveLens(.offlineSync, for: did)
        #expect(session.selectedSource == .account(did: did, destination: .syncAndVault))
        #expect(session.path?.resolvedSyncAndVaultLens == .offlineSync)
        #expect(session.requestedDriveLens == .offlineSync)
        #expect(session.requestedDriveLensToken == beforeToken + 1)
        #expect(session.canGoBack)

        session.requestDriveLens(.vault, for: did)
        #expect(session.selectedSource == .account(did: did, destination: .syncAndVault))
        #expect(session.path?.driveLens == DriveWorkspaceLens.vault.rawValue)
        #expect(session.path?.resolvedSyncAndVaultLens == .vault)
        #expect(session.requestedDriveLens == .vault)
        #expect(session.requestedDriveLensToken == beforeToken + 2)

        session.goBack()
        #expect(session.selectedSource == .account(did: did, destination: .syncAndVault))
        #expect(session.path?.resolvedSyncAndVaultLens == .offlineSync)

        session.goBack()
        #expect(session.selectedSource == .account(did: did, destination: .drive))
        #expect(session.path?.resolvedSyncAndVaultLens == nil)

        session.goForward()
        #expect(session.selectedSource == .account(did: did, destination: .syncAndVault))
        #expect(session.path?.resolvedSyncAndVaultLens == .offlineSync)

        session.goForward()
        #expect(session.selectedSource == .account(did: did, destination: .syncAndVault))
        #expect(session.path?.resolvedSyncAndVaultLens == .vault)
    }

    @Test func browserPathDriveLensPreservesCodableBackwardsCompatibility() throws {
        let did = "did:plc:alice"
        let basePath = BrowserPath(source: .account(did: did, destination: .drive))
        let encodedBase = try JSONEncoder().encode(basePath)
        var jsonObject = try #require(try JSONSerialization.jsonObject(with: encodedBase) as? [String: Any])
        jsonObject.removeValue(forKey: "driveLens")
        let legacyJSON = try JSONSerialization.data(withJSONObject: jsonObject)

        let decodedLegacy = try JSONDecoder().decode(BrowserPath.self, from: legacyJSON)
        #expect(decodedLegacy.source == .account(did: did, destination: .drive))
        #expect(decodedLegacy.driveLens == nil)
        #expect(decodedLegacy.resolvedSyncAndVaultLens == nil)

        var vaultPath = BrowserPath(source: .account(did: did, destination: .syncAndVault))
        vaultPath.driveLens = DriveWorkspaceLens.vault.rawValue
        let encoded = try JSONEncoder().encode(vaultPath)
        let decodedVault = try JSONDecoder().decode(BrowserPath.self, from: encoded)
        #expect(decodedVault == vaultPath)
        #expect(decodedVault.driveLens == DriveWorkspaceLens.vault.rawValue)
        #expect(decodedVault.resolvedSyncAndVaultLens == .vault)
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

    @Test func evictItemPreservesUnrelatedRecentlyStagedBytesAndHonorsStagingGracePeriod() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let host = DriveV3FakeHost()
        let owner = "did:plc:evict-staged"
        let code = try DriveSpaceCipher.generateRecoveryCode()
        let desk = try DriveV3Desk(host, in: folder.root, code: code)
        let storage = try desk.storage()
        _ = try await storage.create(recoveryCode: code)

        let payload = Data("evictable synced payload".utf8)
        let added = try await DriveFiles.text("evictable synced payload", named: "EvictMe.txt", parent: nil, catalog: storage.load(), storage: storage)
        let itemID = try #require(added.selection.first)

        let replicaRoot = folder.root.appending(path: "Offline")
        let replica = DriveReplica(root: replicaRoot, account: owner)
        _ = try await replica.sync(with: storage, owner: owner, enable: true)

        let catalog = try await replica.load()
        let item = try #require(catalog.items[itemID])
        let version = try #require(item.current)
        let evictedKey = try #require(try await replica.blocks(of: version).first)

        // Backdate the synced file's block past the 24h staging grace period so it is eligible for immediate removal.
        let replicaDir = replicaRoot.appending(path: DriveFormat.digest(Data(owner.utf8)), directoryHint: .isDirectory)
        let objectsDir = replicaDir.appending(path: "Objects", directoryHint: .isDirectory)
        let day: TimeInterval = 24 * 60 * 60
        try FileManager.default.setAttributes(
            [.modificationDate: Date() - 2 * day],
            ofItemAtPath: objectsDir.appending(path: evictedKey).path
        )

        // Finder stages an unrelated block right before committing a new file (not yet referenced by any list).
        let stagedBytes = Data("finder staged uncommitted bytes".utf8)
        let stagedKey = try await replica.store(stagedBytes)
        // Also stage an older unrelated block to verify eviction stays scoped to the selected version's blocks.
        let olderUnrelatedBytes = Data("older unrelated block".utf8)
        let olderUnrelatedKey = try await replica.store(olderUnrelatedBytes)
        try FileManager.default.setAttributes(
            [.modificationDate: Date() - 3 * day],
            ofItemAtPath: objectsDir.appending(path: olderUnrelatedKey).path
        )

        let freed = try await replica.evictItem(item, in: catalog, now: Date())
        #expect(freed == Int64(payload.count))
        #expect(await !replica.contains(version))
        #expect(await !replica.holds(evictedKey))
        #expect(await replica.holds(stagedKey))
        #expect(await replica.holds(olderUnrelatedKey))

        // Re-pin the file and verify a freshly stored block is NOT deleted within the staging grace period.
        try await replica.pinItem(item, in: catalog, from: storage)
        #expect(await replica.holds(evictedKey))
        let freedWithinGrace = try await replica.evictItem(item, in: catalog, now: Date())
        #expect(freedWithinGrace == 0)
        #expect(await !replica.contains(version))
        #expect(await replica.holds(evictedKey))
        #expect(await replica.holds(stagedKey))
    }

    @Test func evictItemStopsBeforeDeletionWhenRemainingListIsDamaged() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let host = DriveV3FakeHost()
        let owner = "did:plc:evict-damaged"
        let code = try DriveSpaceCipher.generateRecoveryCode()
        let desk = try DriveV3Desk(host, in: folder.root, code: code)
        let storage = try desk.storage()
        _ = try await storage.create(recoveryCode: code)

        let first = try await DriveFiles.text("first file payload", named: "First.txt", parent: nil, catalog: storage.load(), storage: storage)
        let firstID = try #require(first.selection.first)
        let second = try await DriveFiles.text("second file payload", named: "Second.txt", parent: nil, catalog: storage.load(), storage: storage)
        let secondID = try #require(second.selection.first)

        let replicaRoot = folder.root.appending(path: "Offline")
        let replica = DriveReplica(root: replicaRoot, account: owner)
        _ = try await replica.sync(with: storage, owner: owner, enable: true)

        let catalog = try await replica.load()
        let firstItem = try #require(catalog.items[firstID])
        let firstVersion = try #require(firstItem.current)
        let secondVersion = try #require(catalog.items[secondID]?.current)
        let firstKey = try #require(try await replica.blocks(of: firstVersion).first)
        let secondKey = try #require(try await replica.blocks(of: secondVersion).first)

        // Corrupt the remaining list for Second.txt.
        let replicaDir = replicaRoot.appending(path: DriveFormat.digest(Data(owner.utf8)), directoryHint: .isDirectory)
        let listsDir = replicaDir.appending(path: "Lists", directoryHint: .isDirectory)
        try Data("[".utf8).write(to: listsDir.appending(path: "\(secondVersion.id.uuidString).json"))

        // Even well past the staging grace period, eviction must stop before deleting any list or block.
        let day: TimeInterval = 24 * 60 * 60
        let freed = try await replica.evictItem(firstItem, in: catalog, now: Date() + 2 * day)
        #expect(freed == 0)
        #expect(await replica.contains(firstVersion))
        #expect(await replica.holds(firstKey))
        #expect(await replica.holds(secondKey))
        #expect(try await replica.verifyOfflineFiles(with: storage, owner: owner) == 1)
    }

    @Test func evictItemPreservesSourceListForPendingDuplicateRelyingOnOriginal() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let host = DriveV3FakeHost()
        let owner = "did:plc:evict-duplicate"
        let code = try DriveSpaceCipher.generateRecoveryCode()
        let desk = try DriveV3Desk(host, in: folder.root, code: code)
        let storage = try desk.storage()
        _ = try await storage.create(recoveryCode: code)

        let copySourceAdded = try await DriveFiles.text("copyOf source payload", named: "OriginalCopyRef.txt", parent: nil, catalog: storage.load(), storage: storage)
        let copySourceID = try #require(copySourceAdded.selection.first)
        let sharedSourceAdded = try await DriveFiles.text("shared version payload", named: "OriginalShared.txt", parent: nil, catalog: storage.load(), storage: storage)
        let sharedSourceID = try #require(sharedSourceAdded.selection.first)

        let replicaRoot = folder.root.appending(path: "Offline")
        let replica = DriveReplica(root: replicaRoot, account: owner)
        let syncedCatalog = try await replica.sync(with: storage, owner: owner, enable: true).catalog
        let copySourceVersion = try #require(syncedCatalog.items[copySourceID]?.current)
        let sharedSourceVersion = try #require(syncedCatalog.items[sharedSourceID]?.current)
        let copySourceKey = try #require(try await replica.blocks(of: copySourceVersion).first)
        let sharedSourceKey = try #require(try await replica.blocks(of: sharedSourceVersion).first)

        // Create two independent pending duplicates offline:
        // 1) `CopyRef.txt` relies strictly on `OriginalCopyRef.txt`'s list via `copyOf` (no own list file).
        // 2) A `duplicateBesideOriginals` copy shares `OriginalShared.txt`'s `version.id`.
        var draft = syncedCatalog
        let copyVersion = DriveVersion(size: copySourceVersion.size, blocks: nil, copyOf: copySourceVersion.id)
        let copyItem = DriveItem(parent: nil, name: "CopyRef.txt", kind: .file, versions: [copyVersion])
        try draft.insert(copyItem)
        let sharedDuplicateIDs = try draft.duplicateBesideOriginals([sharedSourceID])
        let sharedDuplicateID = try #require(sharedDuplicateIDs.first)

        try await replica.commit(draft.atRevision(syncedCatalog.revision).nextRevision(), replacing: syncedCatalog.revision, waitForLock: nil)
        let pendingCatalog = try await replica.load()

        let replicaDir = replicaRoot.appending(path: DriveFormat.digest(Data(owner.utf8)), directoryHint: .isDirectory)
        let listsDir = replicaDir.appending(path: "Lists", directoryHint: .isDirectory)
        let savedCopyRef = try #require(pendingCatalog.items[copyItem.id]?.current)
        let savedSharedDuplicate = try #require(pendingCatalog.items[sharedDuplicateID]?.current)
        #expect(!FileManager.default.fileExists(atPath: listsDir.appending(path: "\(savedCopyRef.id.uuidString).json").path))
        #expect(FileManager.default.fileExists(atPath: listsDir.appending(path: "\(copySourceVersion.id.uuidString).json").path))

        let copySourceItem = try #require(pendingCatalog.items[copySourceID])
        let sharedSourceItem = try #require(pendingCatalog.items[sharedSourceID])
        let day: TimeInterval = 24 * 60 * 60

        // Evicting either original must preserve its source list and block while the pending duplicate relies on it.
        #expect(try await replica.evictItem(copySourceItem, in: pendingCatalog, now: Date() + 2 * day) == 0)
        #expect(try await replica.evictItem(sharedSourceItem, in: pendingCatalog, now: Date() + 2 * day) == 0)
        #expect(await replica.holds(copySourceKey))
        #expect(await replica.holds(sharedSourceKey))
        #expect(await replica.contains(savedCopyRef))
        #expect(await replica.contains(savedSharedDuplicate))
        #expect(try await DriveFiles.read(savedCopyRef, from: replica, maximum: 128) == Data("copyOf source payload".utf8))
        #expect(try await DriveFiles.read(savedSharedDuplicate, from: replica, maximum: 128) == Data("shared version payload".utf8))

        // Syncing still uploads both pending duplicates cleanly with no dropped files.
        let afterSync = try await replica.sync(with: storage, owner: owner)
        #expect(afterSync.dropped.isEmpty)
        #expect(afterSync.catalog.items[copyItem.id] != nil)
        #expect(afterSync.catalog.items[sharedDuplicateID] != nil)
    }

    @Test func offlineLensFolderSizesAndFiltersRemainExact() throws {
        var catalog = DriveCatalog()
        let rootFolder = try catalog.createFolder(named: "Design", parent: nil)
        let nestedFolder = try catalog.createFolder(named: "Sketches", parent: rootFolder)

        let pinnedFile = DriveItem(
            parent: nestedFolder,
            name: "Wireframe.txt",
            kind: .file,
            versions: [DriveVersion(size: 1_200, blocks: ["a"])]
        )
        let cloudFile = DriveItem(
            parent: rootFolder,
            name: "Spec.md",
            kind: .file,
            versions: [DriveVersion(size: 800, blocks: ["b"])]
        )
        var trashedFile = DriveItem(
            parent: rootFolder,
            name: "Old.txt",
            kind: .file,
            versions: [DriveVersion(size: 5_000, blocks: ["c"])]
        )
        trashedFile.trashedAt = Date()

        try catalog.insert(pinnedFile)
        try catalog.insert(cloudFile)
        try catalog.insert(trashedFile)

        let folderSizes = DriveOfflineSyncLensView.folderLogicalSizes(in: catalog)
        #expect(folderSizes[nestedFolder] == 1_200)
        #expect(folderSizes[rootFolder] == 2_000)

        let allItems = catalog.items.values.filter { !catalog.isTrashed($0) }
        let pinnedIDs: Set<UUID> = [pinnedFile.id, nestedFolder]
        let onlyPinned = DriveOfflineSyncLensView.filterItems(allItems, pinnedIDs: pinnedIDs, availability: .pinned, query: "")
        let onlyCloud = DriveOfflineSyncLensView.filterItems(allItems, pinnedIDs: pinnedIDs, availability: .cloudOnly, query: "")
        let queryMatch = DriveOfflineSyncLensView.filterItems(allItems, pinnedIDs: pinnedIDs, availability: .all, query: "wire")

        #expect(onlyPinned.count == 2)
        #expect(onlyCloud.count == 2)
        #expect(queryMatch.map(\.id) == [pinnedFile.id])

        // Cached unpinned items are separated from both pinned and cloud-only filters.
        let cachedIDs: Set<UUID> = [pinnedFile.id, cloudFile.id]
        let onlyCached = DriveOfflineSyncLensView.filterItems(
            allItems,
            pinnedIDs: pinnedIDs,
            cachedIDs: cachedIDs,
            availability: .cached,
            query: ""
        )
        let onlyCloudWithCache = DriveOfflineSyncLensView.filterItems(
            allItems,
            pinnedIDs: pinnedIDs,
            cachedIDs: cachedIDs,
            availability: .cloudOnly,
            query: ""
        )
        #expect(onlyCached.map(\.id) == [cloudFile.id])
        #expect(onlyCloudWithCache.map(\.id) == [rootFolder])
    }

    @MainActor @Test func browserUnifiesPinStateWithDomainStateStoreAndSupportsBatchOfflineActions() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }

        let owner = "did:plc:unifiedpin"
        let host = DriveV3FakeHost()
        let code = try DriveSpaceCipher.generateRecoveryCode()
        let desk = try DriveV3Desk(host, in: folder.root, code: code)
        let storage = try desk.storage()
        _ = try await storage.create(recoveryCode: code)

        let firstImport = try await DriveFiles.text("alpha body", named: "Alpha.txt", parent: nil, catalog: storage.load(), storage: storage)
        let firstID = try #require(firstImport.selection.first)
        let secondImport = try await DriveFiles.text("beta body", named: "Beta.txt", parent: nil, catalog: storage.load(), storage: storage)
        let secondID = try #require(secondImport.selection.first)

        let library = DriveLibrary(root: folder.root.appending(path: "Library", directoryHint: .isDirectory))
        let replica = library.replica(for: owner)
        _ = try await replica.sync(with: storage, owner: owner, enable: true, downloadAllBlocks: true)

        let baseURL = try #require(URL(string: "https://example.com"))
        let client = await ATProtoClient(baseURL: baseURL)
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: client))
        let creds = SpaceCredentialManager(client: client, resolver: resolver)
        let account = AccountStore.Account(id: owner, handle: "unified.test", client: client, credentials: creds, authMode: .cab)

        let locksRoot = folder.root.appending(path: "Locks", directoryHint: .isDirectory)
        let syncStateRoot = folder.root.appending(path: "SyncState", directoryHint: .isDirectory)
        let domainID = DriveDomainDescriptor.domainRawID(forAccountDID: owner)
        let stateStore = DriveDomainStateStore(domainID: domainID, root: syncStateRoot)

        let browser = DriveBrowser(
            storage: storage,
            library: library,
            account: account,
            queue: .inMemory(),
            locksRoot: locksRoot,
            syncStateRoot: syncStateRoot,
            vaultKeyStore: InMemoryDriveVaultKeyStore()
        )
        var signaledAccounts: [String?] = []
        var evictedFinderBatches: [Set<UUID>] = []
        browser.onLocalChange = { accountID in
            signaledAccounts.append(accountID)
        }
        browser.onEvictFinderItems = { itemIDs in
            evictedFinderBatches.append(itemIDs)
        }

        await browser.load(synchronize: false)
        // Wait briefly for initial async refreshOfflineAvailability to populate cachedOfflineItemIDs.
        for _ in 0..<40 where browser.cachedOfflineItemIDs.isEmpty {
            try await Task.sleep(for: .milliseconds(25))
        }

        #expect(browser.supportsOfflinePinning)
        let firstItem = try #require(browser.catalog.items[firstID])
        let secondItem = try #require(browser.catalog.items[secondID])

        // Initially blocks are cached locally, but neither item is explicitly pinned.
        #expect(browser.pinnedOfflineItemIDs.isEmpty)
        #expect(browser.cachedOfflineItemIDs.contains(firstID))
        #expect(browser.offlineAvailability(for: firstItem) == .cached)
        #expect(browser.offlineAvailability(for: secondItem) == .cached)

        // Batch pin both items from the browser; DriveDomainStateStore and Finder signal must update.
        browser.setOfflinePinned(true, for: [firstID, secondID])
        for _ in 0..<80 where !browser.togglingOfflineItemIDs.isEmpty || browser.pinnedOfflineItemIDs.count < 2 {
            try await Task.sleep(for: .milliseconds(25))
        }

        #expect(browser.pinnedOfflineItemIDs == [firstID, secondID])
        #expect(await stateStore.pinnedItemIDs() == [firstID, secondID])
        #expect(browser.offlineAvailability(for: firstItem) == .pinned)
        #expect(signaledAccounts.last == owner)

        // Free up space on firstItem; pin is removed, Finder eviction runs, and blocks are evicted.
        browser.setOfflinePinned(false, for: firstItem)
        for _ in 0..<80 where !browser.togglingOfflineItemIDs.isEmpty || browser.pinnedOfflineItemIDs.contains(firstID) {
            try await Task.sleep(for: .milliseconds(25))
        }

        #expect(browser.pinnedOfflineItemIDs == [secondID])
        #expect(await stateStore.pinnedItemIDs() == [secondID])
        #expect(browser.offlineAvailability(for: firstItem) == .cloudOnly)
        #expect(evictedFinderBatches.contains([firstID]))

        // Finder-initiated pin written directly to DriveDomainStateStore propagates on refreshOfflineAvailability.
        _ = try await stateStore.setPinned([firstID], pinned: true)
        browser.refreshOfflineAvailability()
        for _ in 0..<40 where !browser.pinnedOfflineItemIDs.contains(firstID) {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(browser.pinnedOfflineItemIDs == [firstID, secondID])

        // Local-only and read-only browsers must never expose cloud offline pinning.
        let localBrowser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        #expect(!localBrowser.supportsOfflinePinning)
        let readOnlyBrowser = DriveBrowser(storage: storage, library: library, account: account, queue: .inMemory(), readOnly: true)
        #expect(!readOnlyBrowser.supportsOfflinePinning)
    }

    @Test func offlineLensIndexedFolderSizesAndSubtitlePathsMatchCatalog() throws {
        var catalog = DriveCatalog()
        let rootFolder = try catalog.createFolder(named: "Design", parent: nil)
        let nestedFolder = try catalog.createFolder(named: "Sketches", parent: rootFolder)
        let trashedFolder = try catalog.createFolder(named: "Archive", parent: nil)

        let rootFile = DriveItem(
            parent: nil,
            name: "README.md",
            kind: .file,
            versions: [DriveVersion(size: 400, blocks: ["r"])]
        )
        let nestedFile = DriveItem(
            parent: nestedFolder,
            name: "Wireframe.txt",
            kind: .file,
            versions: [DriveVersion(size: 1_200, blocks: ["a"])]
        )
        let zeroByteFile = DriveItem(
            parent: nestedFolder,
            name: "Empty.txt",
            kind: .file,
            versions: [DriveVersion(size: 0, blocks: [])]
        )
        let directChildFile = DriveItem(
            parent: rootFolder,
            name: "Spec.md",
            kind: .file,
            versions: [DriveVersion(size: 800, blocks: ["b"])]
        )
        let fileInTrashedFolder = DriveItem(
            parent: trashedFolder,
            name: "Legacy.txt",
            kind: .file,
            versions: [DriveVersion(size: 9_000, blocks: ["t"])]
        )

        try catalog.insert(rootFile)
        try catalog.insert(nestedFile)
        try catalog.insert(zeroByteFile)
        try catalog.insert(directChildFile)
        try catalog.insert(fileInTrashedFolder)
        try catalog.trash([trashedFolder])

        let index = DriveCatalogIndex(catalog: catalog)
        #expect(DriveOfflineSyncLensView.folderLogicalSizes(in: index) == DriveOfflineSyncLensView.folderLogicalSizes(in: catalog))
        #expect(DriveOfflineSyncLensView.folderLogicalSizes(in: index)[nestedFolder] == 1_200)
        #expect(DriveOfflineSyncLensView.folderLogicalSizes(in: index)[rootFolder] == 2_000)
        #expect(DriveOfflineSyncLensView.folderLogicalSizes(in: index)[trashedFolder] == nil)

        #expect(DriveOfflineSyncRowView.subtitlePath(for: rootFile, in: index) == nil)
        #expect(DriveOfflineSyncRowView.subtitlePath(for: directChildFile, in: index) == "Design")
        #expect(DriveOfflineSyncRowView.subtitlePath(for: nestedFile, in: index) == "Design › Sketches")
    }

    @Test func offlineLensDerivedStateCachesAcrossFiltersPinsAndCatalogMutations() throws {
        var catalog = DriveCatalog()
        let rootFolder = try catalog.createFolder(named: "Design", parent: nil)
        let nestedFolder = try catalog.createFolder(named: "Sketches", parent: rootFolder)
        let alphaFile = DriveItem(
            parent: nestedFolder,
            name: "Alpha.txt",
            kind: .file,
            versions: [DriveVersion(size: 1_000, blocks: ["a"])]
        )
        let betaFile = DriveItem(
            parent: rootFolder,
            name: "Beta.md",
            kind: .file,
            versions: [DriveVersion(size: 500, blocks: ["b"])]
        )
        try catalog.insert(alphaFile)
        try catalog.insert(betaFile)

        let indexV1 = DriveCatalogIndex(catalog: catalog)
        var state = DriveOfflineSyncLensView.DerivedState()

        // Initial catalog sync populates sorted active items (folders first, then files), folder sizes, and counts.
        let initialRebuilt = state.syncCatalog(
            version: 1,
            index: indexV1,
            pinnedIDs: [alphaFile.id],
            availability: .all,
            query: ""
        )
        #expect(initialRebuilt)
        #expect(state.loadedCatalogVersion == 1)
        #expect(state.sortedActiveItems.map(\.name) == ["Design", "Sketches", "Alpha.txt", "Beta.md"])
        #expect(state.folderSizes[nestedFolder] == 1_000)
        #expect(state.folderSizes[rootFolder] == 1_500)
        #expect(state.visibleItems.count == 4)
        #expect(state.totalPinnedCount == 1)
        #expect(state.totalCloudOnlyCount == 3)

        // Calling syncCatalog with the same version does not rebuild the base list.
        let duplicateSyncRebuilt = state.syncCatalog(
            version: 1,
            index: indexV1,
            pinnedIDs: [alphaFile.id],
            availability: .all,
            query: ""
        )
        #expect(!duplicateSyncRebuilt)

        // Typing a filter query reuses cached sorted items and folder sizes.
        let queryUpdated = state.syncFilter(pinnedIDs: [alphaFile.id], availability: .all, query: "beta")
        #expect(queryUpdated)
        #expect(state.visibleItems.map(\.id) == [betaFile.id])
        #expect(state.totalPinnedCount == 1)
        #expect(state.totalCloudOnlyCount == 3)
        #expect(state.loadedCatalogVersion == 1)

        // Switching availability pills and toggling pins updates visible items and summary counts without re-sorting.
        // Pinning nestedFolder also effectively pins its child alphaFile; unpinned cached items appear under `.cached`.
        let pinnedIDsAfterToggle: Set<UUID> = [nestedFolder]
        let cachedIDsAfterToggle: Set<UUID> = [alphaFile.id, betaFile.id]
        let pillUpdated = state.syncFilter(
            pinnedIDs: pinnedIDsAfterToggle,
            cachedIDs: cachedIDsAfterToggle,
            availability: .pinned,
            query: ""
        )
        #expect(pillUpdated)
        #expect(state.effectivePinnedIDs == [nestedFolder, alphaFile.id])
        #expect(state.visibleItems.map(\.id) == [nestedFolder, alphaFile.id])
        #expect(state.totalPinnedCount == 2)
        #expect(state.totalCachedCount == 1)
        #expect(state.totalCloudOnlyCount == 1)

        let cachedPillUpdated = state.syncFilter(
            pinnedIDs: pinnedIDsAfterToggle,
            cachedIDs: cachedIDsAfterToggle,
            availability: .cached,
            query: ""
        )
        #expect(cachedPillUpdated)
        #expect(state.visibleItems.map(\.id) == [betaFile.id])

        // Redundant syncFilter call with identical inputs is a no-op.
        let redundantFilter = state.syncFilter(
            pinnedIDs: pinnedIDsAfterToggle,
            cachedIDs: cachedIDsAfterToggle,
            availability: .cached,
            query: ""
        )
        #expect(!redundantFilter)

        // Mutating the catalog while keeping item count and catalog revision identical still refreshes when catalogVersion increments.
        try catalog.rename(betaFile.id, to: "Aardvark.md")
        let indexV2 = DriveCatalogIndex(catalog: catalog)
        #expect(indexV2.revision == indexV1.revision)
        #expect(indexV2.activeItems.count == indexV1.activeItems.count)

        let renameRebuilt = state.syncCatalog(
            version: 2,
            index: indexV2,
            pinnedIDs: pinnedIDsAfterToggle,
            cachedIDs: cachedIDsAfterToggle,
            availability: .all,
            query: ""
        )
        #expect(renameRebuilt)
        #expect(state.loadedCatalogVersion == 2)
        #expect(state.sortedActiveItems.map(\.name) == ["Design", "Sketches", "Aardvark.md", "Alpha.txt"])
        #expect(state.visibleItems.map(\.name) == ["Design", "Sketches", "Aardvark.md", "Alpha.txt"])

        // Clearing when offline sync is disabled releases cached state and short-circuits subsequent filter calls.
        state.clear()
        #expect(state.loadedCatalogVersion == nil)
        #expect(state.sortedActiveItems.isEmpty)
        #expect(state.folderSizes.isEmpty)
        #expect(state.effectivePinnedIDs.isEmpty)
        #expect(state.visibleItems.isEmpty)
        #expect(state.totalPinnedCount == 0)
        #expect(state.totalCachedCount == 0)
        #expect(state.totalCloudOnlyCount == 0)
        #expect(!state.syncFilter(pinnedIDs: pinnedIDsAfterToggle, cachedIDs: cachedIDsAfterToggle, availability: .all, query: "a"))
    }

    @MainActor @Test func finderUpdateReviewModelTracksCategoriesBreadcrumbsAndHiddenSelections() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root.appendingPathComponent("Drive"), isSample: true)
        try await DriveSample.seed(library.disk)
        let snapshot = try await library.disk.load()

        let updatedNote = try folder.file("Design/Color reference.txt", bytes: Data("Updated palette".utf8))
        _ = try folder.file("Design/Sketches/Proposal.txt", bytes: Data("New proposal".utf8))
        let olderFile = try folder.file("Design/Site outline.md", bytes: Data("Older outline".utf8))
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_500_000_000)],
            ofItemAtPath: olderFile.path
        )
        let blockedFile = try folder.file("Receipts", bytes: Data("Type collision".utf8))

        let plan = try await DriveFinderUpdate.compare(
            [updatedNote.deletingLastPathComponent(), blockedFile],
            into: nil,
            catalog: snapshot,
            storage: library.disk
        )

        let counts = DriveFinderUpdateReviewModel.categoryCounts(in: plan.rows)
        #expect(counts.new >= 1)
        #expect(counts.modified >= 1)
        #expect(counts.olderCopy >= 1)
        #expect(counts.blocked == 1)
        #expect(counts.all == plan.rows.count)

        let split = DriveFinderUpdateReviewModel.splitBreadcrumb(path: "Design / Sketches / Proposal.txt")
        #expect(split.name == "Proposal.txt")
        #expect(split.parentBreadcrumb == "Design › Sketches")
        let rootSplit = DriveFinderUpdateReviewModel.splitBreadcrumb(path: "Receipts")
        #expect(rootSplit.name == "Receipts")
        #expect(rootSplit.parentBreadcrumb == nil)

        // Select all applicable rows, then filter down to only `.new` rows; hiddenSelected must reflect modified + olderCopy selections.
        let visibleNewOnly = DriveFinderUpdateReviewModel.filteredRows(in: plan, category: .new, query: "")
        let summary = DriveFinderUpdateReviewModel.selectionSummary(
            in: plan,
            visibleRows: visibleNewOnly,
            selected: plan.selectable
        )
        #expect(summary.totalSelected == plan.selectable.count)
        #expect(summary.visibleSelected == visibleNewOnly.count)
        #expect(summary.hiddenSelected == plan.selectable.count - visibleNewOnly.count)
        #expect(summary.hiddenSelected > 0)
        #expect(summary.selectedIncomingBytes > 0)
    }

    @Test func conflictCopyPreviewNameAndRepairBreadcrumbFormatting() throws {
        #expect(DriveOfflineSheet.conflictedCopyPreviewName(for: "Notes.md") == "Notes (Conflicted Copy).md")
        #expect(DriveOfflineSheet.conflictedCopyPreviewName(for: "README") == "README (Conflicted Copy)")

        let veryLong = String(repeating: "a", count: 250) + ".txt"
        let shortened = DriveOfflineSheet.conflictedCopyPreviewName(for: veryLong)
        #expect(shortened.utf8.count <= 255)
        #expect(shortened.hasSuffix(" (Conflicted Copy).txt"))

        var catalog = DriveCatalog()
        let projects = try catalog.createFolder(named: "Projects", parent: nil)
        let alpha = try catalog.createFolder(named: "Alpha", parent: projects)
        let doc = DriveItem(parent: alpha, name: "Plan.md", kind: .file, versions: [DriveVersion(size: 12, blocks: ["k"])])
        try catalog.insert(doc)

        #expect(DriveRepairView.parentBreadcrumb(for: doc, in: catalog) == "Projects › Alpha")
        #expect(DriveRepairView.parentBreadcrumb(for: DriveItem(parent: nil, name: "Root.txt", kind: .file, versions: []), in: catalog) == nil)
    }

    @Test func offlineItemAvailabilityMatchesNestedEmptyTrashedAndCopyOfAndCachesListDecodes() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let host = DriveV3FakeHost()
        let owner = "did:plc:availability-cache"
        let code = try DriveSpaceCipher.generateRecoveryCode()
        let desk = try DriveV3Desk(host, in: folder.root, code: code)
        let storage = try desk.storage()
        _ = try await storage.create(recoveryCode: code)

        let before = try await storage.load()
        var draft = before
        let rootFolderID = try draft.createFolder(named: "RootFolder", parent: nil)
        let nestedFolderID = try draft.createFolder(named: "Nested", parent: rootFolderID)
        let siblingFolderID = try draft.createFolder(named: "Sibling", parent: rootFolderID)
        let emptyFolderID = try draft.createFolder(named: "EmptyFolder", parent: nil)
        let trashedFolderID = try draft.createFolder(named: "TrashedFolder", parent: nil)
        _ = try await storage.save(draft, replacing: before)

        let nestedFile = try await DriveFiles.text("nested payload", named: "Nested.txt", parent: nestedFolderID, catalog: storage.load(), storage: storage)
        let nestedFileID = try #require(nestedFile.selection.first)
        let siblingFile = try await DriveFiles.text("sibling payload", named: "Sibling.txt", parent: siblingFolderID, catalog: storage.load(), storage: storage)
        let siblingFileID = try #require(siblingFile.selection.first)
        let zeroFile = try await DriveFiles.text("", named: "Zero.txt", parent: nestedFolderID, catalog: storage.load(), storage: storage)
        let zeroFileID = try #require(zeroFile.selection.first)
        let trashedChild = try await DriveFiles.text("trashed payload", named: "Trashed.txt", parent: trashedFolderID, catalog: storage.load(), storage: storage)
        let trashedChildID = try #require(trashedChild.selection.first)

        let beforeTrash = try await storage.load()
        var trashDraft = beforeTrash
        try trashDraft.trash([trashedFolderID])
        _ = try await storage.save(trashDraft, replacing: beforeTrash)

        let replicaRoot = folder.root.appending(path: "Offline")
        let replica = DriveReplica(root: replicaRoot, account: owner)
        _ = try await replica.sync(with: storage, owner: owner, enable: true)

        // Add a pending `copyOf` file relying on siblingFile's list without its own list file.
        let syncedCatalog = try await replica.load()
        let siblingVersion = try #require(syncedCatalog.items[siblingFileID]?.current)
        var copyDraft = syncedCatalog
        let copyVersion = DriveVersion(size: siblingVersion.size, blocks: nil, copyOf: siblingVersion.id)
        let copyItem = DriveItem(parent: siblingFolderID, name: "SiblingCopy.txt", kind: .file, versions: [copyVersion])
        try copyDraft.insert(copyItem)
        try await replica.commit(copyDraft.atRevision(syncedCatalog.revision).nextRevision(), replacing: syncedCatalog.revision, waitForLock: nil)

        let catalog = try await replica.load()
        let initial = await replica.offlineItemAvailability(for: catalog)
        #expect(initial.contains(rootFolderID))
        #expect(initial.contains(nestedFolderID))
        #expect(initial.contains(siblingFolderID))
        #expect(initial.contains(emptyFolderID))
        #expect(initial.contains(nestedFileID))
        #expect(initial.contains(siblingFileID))
        #expect(initial.contains(zeroFileID))
        #expect(initial.contains(copyItem.id))
        #expect(!initial.contains(trashedFolderID))
        #expect(!initial.contains(trashedChildID))

        // Repeated call on unchanged replica must hit the validated Lists/ cache with zero additional decodes.
        let decodesAfterFirst = await replica.listDecodeCount
        let repeated = await replica.offlineItemAvailability(for: catalog)
        #expect(repeated == initial)
        #expect(await replica.listDecodeCount == decodesAfterFirst)

        // Evict nestedFile and verify nestedFolder + rootFolder become unavailable while siblingFolder + emptyFolder stay available.
        let nestedItem = try #require(catalog.items[nestedFileID])
        _ = try await replica.evictItem(nestedItem, in: catalog)
        let afterEvict = await replica.offlineItemAvailability(for: catalog)
        #expect(!afterEvict.contains(nestedFileID))
        #expect(!afterEvict.contains(nestedFolderID))
        #expect(!afterEvict.contains(rootFolderID))
        #expect(afterEvict.contains(siblingFolderID))
        #expect(afterEvict.contains(siblingFileID))
        #expect(afterEvict.contains(copyItem.id))
        #expect(afterEvict.contains(zeroFileID))
        #expect(afterEvict.contains(emptyFolderID))

        // In-place corruption of a list file must invalidate the FileStatFingerprint cache.
        let replicaDir = replicaRoot.appending(path: DriveFormat.digest(Data(owner.utf8)), directoryHint: .isDirectory)
        let listsDir = replicaDir.appending(path: "Lists", directoryHint: .isDirectory)
        try Data("[".utf8).write(to: listsDir.appending(path: "\(siblingVersion.id.uuidString).json"))
        let afterCorrupt = await replica.offlineItemAvailability(for: catalog)
        #expect(!afterCorrupt.contains(siblingFileID))
        #expect(!afterCorrupt.contains(copyItem.id))
        #expect(!afterCorrupt.contains(siblingFolderID))
    }

    @Test func evictItemsBatchAcquiresSingleLockAndDecodesEachListOnce() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let host = DriveV3FakeHost()
        let owner = "did:plc:batch-evict"
        let code = try DriveSpaceCipher.generateRecoveryCode()
        let desk = try DriveV3Desk(host, in: folder.root, code: code)
        let storage = try desk.storage()
        _ = try await storage.create(recoveryCode: code)

        var syncedIDs: [UUID] = []
        for idx in 1...5 {
            let added = try await DriveFiles.text("batch payload \(idx)", named: "File-\(idx).txt", parent: nil, catalog: storage.load(), storage: storage)
            syncedIDs.append(try #require(added.selection.first))
        }
        let sharedAdded = try await DriveFiles.text("shared payload", named: "SharedSource.txt", parent: nil, catalog: storage.load(), storage: storage)
        let sharedID = try #require(sharedAdded.selection.first)

        let replicaRoot = folder.root.appending(path: "Offline")
        let replica = DriveReplica(root: replicaRoot, account: owner)
        _ = try await replica.sync(with: storage, owner: owner, enable: true)

        // Add a pending local file and a pending duplicate relying on SharedSource.txt.
        let syncedCatalog = try await replica.load()
        let sharedVersion = try #require(syncedCatalog.items[sharedID]?.current)
        var draft = syncedCatalog
        let copyVersion = DriveVersion(size: sharedVersion.size, blocks: nil, copyOf: sharedVersion.id)
        let copyItem = DriveItem(parent: nil, name: "SharedCopy.txt", kind: .file, versions: [copyVersion])
        try draft.insert(copyItem)
        try await replica.commit(draft.atRevision(syncedCatalog.revision).nextRevision(), replacing: syncedCatalog.revision, waitForLock: nil)

        let pendingEdit = try await DriveFiles.text("unsynced draft", named: "Draft.txt", parent: nil, catalog: replica.load(), storage: replica)
        let pendingID = try #require(pendingEdit.selection.first)

        let catalog = try await replica.load()
        let replicaDir = replicaRoot.appending(path: DriveFormat.digest(Data(owner.utf8)), directoryHint: .isDirectory)
        let objectsDir = replicaDir.appending(path: "Objects", directoryHint: .isDirectory)
        let listsDir = replicaDir.appending(path: "Lists", directoryHint: .isDirectory)
        let day: TimeInterval = 24 * 60 * 60
        for name in try FileManager.default.contentsOfDirectory(atPath: objectsDir.path) {
            try FileManager.default.setAttributes(
                [.modificationDate: Date() - 2 * day],
                ofItemAtPath: objectsDir.appending(path: name).path
            )
        }

        let listFileCountBefore = try FileManager.default.contentsOfDirectory(atPath: listsDir.path)
            .filter { $0.hasSuffix(".json") }
            .count
        let batchTargets = (syncedIDs + [sharedID]).compactMap { catalog.items[$0] }
        let freed = try await replica.evictItems(batchTargets, in: catalog, now: Date())

        #expect(freed > 0)
        #expect(await replica.evictLockAcquisitionCount == 1)
        #expect(await replica.evictListDecodeCount == listFileCountBefore)

        // All 5 non-shared synced files are evicted; shared source (needed by pending copy) and pending draft remain intact.
        for id in syncedIDs {
            let version = try #require(catalog.items[id]?.current)
            #expect(await !replica.contains(version))
        }
        #expect(await replica.contains(sharedVersion))
        let pendingVersion = try #require(catalog.items[pendingID]?.current)
        #expect(await replica.contains(pendingVersion))
    }

    @Test func pinItemDownloadsOutsideFlockAllowingConcurrentPutCacheBlockAndCommit() async throws {
        actor SlowPinRemoteStorage: DriveStorage {
            private let backing: any DriveStorage
            private var arrived = false
            private var released = false
            private var arrivalWaiter: CheckedContinuation<Void, Never>?
            private var releaseWaiter: CheckedContinuation<Void, Never>?

            nonisolated var v3Space: String? { backing.v3Space }

            init(backing: any DriveStorage) {
                self.backing = backing
            }

            func load() async throws -> DriveCatalog {
                try await backing.load()
            }

            func blocks(of version: DriveVersion) async throws -> [String] {
                try await backing.blocks(of: version)
            }

            func commit(_ catalog: DriveCatalog, replacing before: DriveCatalog, from source: any DriveReadable,
                        progress: @escaping DriveProgress) async throws -> DriveCatalog {
                try await backing.commit(catalog, replacing: before, from: source, progress: progress)
            }

            func get(_ block: DriveBlock) async throws -> Data {
                arrived = true
                if let waiter = arrivalWaiter {
                    arrivalWaiter = nil
                    waiter.resume()
                }
                if !released {
                    await withCheckedContinuation { continuation in
                        releaseWaiter = continuation
                    }
                }
                return try await backing.get(block)
            }

            func waitForDownloadStart() async {
                if arrived { return }
                await withCheckedContinuation { continuation in
                    arrivalWaiter = continuation
                }
            }

            func releaseDownload() {
                released = true
                if let waiter = releaseWaiter {
                    releaseWaiter = nil
                    waiter.resume()
                }
            }
        }

        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let host = DriveV3FakeHost()
        let owner = "did:plc:lockfree-pin"
        let code = try DriveSpaceCipher.generateRecoveryCode()
        let desk = try DriveV3Desk(host, in: folder.root, code: code)
        let storage = try desk.storage()
        _ = try await storage.create(recoveryCode: code)

        let added = try await DriveFiles.text("slow remote download payload", named: "SlowPin.txt", parent: nil, catalog: storage.load(), storage: storage)
        let targetID = try #require(added.selection.first)

        let replicaRoot = folder.root.appending(path: "Offline")
        let replica = DriveReplica(root: replicaRoot, account: owner)
        _ = try await replica.sync(with: storage, owner: owner, enable: true)

        let catalog = try await replica.load()
        let targetItem = try #require(catalog.items[targetID])
        let targetVersion = try #require(targetItem.current)
        _ = try await replica.evictItem(targetItem, in: catalog)
        #expect(await !replica.contains(targetVersion))

        // Delete the block from Objects/ so pinItem must actually fetch it over `slowRemote.get(_:)`.
        let replicaDir = replicaRoot.appending(path: DriveFormat.digest(Data(owner.utf8)), directoryHint: .isDirectory)
        let objectsDir = replicaDir.appending(path: "Objects", directoryHint: .isDirectory)
        for name in try FileManager.default.contentsOfDirectory(atPath: objectsDir.path) {
            try FileManager.default.removeItem(at: objectsDir.appending(path: name))
        }

        let slowRemote = SlowPinRemoteStorage(backing: storage)
        let pinTask = Task {
            try await replica.pinItem(targetItem, in: catalog, from: slowRemote)
        }
        await slowRemote.waitForDownloadStart()

        // While pinItem is blocked inside remote download, concurrent put, cacheBlock, and commit
        // (including from a second cross-process DriveReplica handle) must succeed without DriveError.syncInProgress.
        let peerReplica = DriveReplica(root: replicaRoot, account: owner)
        let putBytes = Data("concurrent put bytes".utf8)
        let putKey = DriveFormat.digest(putBytes)
        try await peerReplica.put(putBytes, key: putKey)

        let cacheBytes = Data("concurrent cache bytes".utf8)
        let cacheKey = DriveFormat.digest(cacheBytes)
        try await peerReplica.cacheBlock(cacheBytes, key: cacheKey)

        var nextCatalog = try await peerReplica.load()
        _ = try nextCatalog.createFolder(named: "ConcurrentFolder", parent: nil)
        try await peerReplica.commit(nextCatalog.nextRevision(), replacing: nextCatalog.revision, waitForLock: .milliseconds(250))

        await slowRemote.releaseDownload()
        try await pinTask.value
        #expect(await replica.contains(targetVersion))
    }
}
