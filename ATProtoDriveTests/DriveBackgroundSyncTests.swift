import FileProvider
import Foundation
import Testing
import UniformTypeIdentifiers
@testable import ATProtoDrive

private final class SyncTestTemplate: NSObject, NSFileProviderItem, @unchecked Sendable {
    let itemIdentifier: NSFileProviderItemIdentifier
    let parentItemIdentifier: NSFileProviderItemIdentifier
    let filename: String
    let contentType: UTType
    let capabilities: NSFileProviderItemCapabilities
    let documentSize: NSNumber?
    let itemVersion: NSFileProviderItemVersion

    init(
        id: String = UUID().uuidString.lowercased(),
        parent: NSFileProviderItemIdentifier = .rootContainer,
        name: String,
        type: UTType = .plainText,
        size: Int64 = 0
    ) {
        self.itemIdentifier = NSFileProviderItemIdentifier(id)
        self.parentItemIdentifier = parent
        self.filename = name
        self.contentType = type
        self.capabilities = [.allowsReading, .allowsWriting, .allowsRenaming, .allowsReparenting, .allowsTrashing, .allowsDeleting]
        self.documentSize = NSNumber(value: size)
        self.itemVersion = NSFileProviderItemVersion(contentVersion: Data("v1".utf8), metadataVersion: Data("m1".utf8))
        super.init()
    }
}

private actor DomainSignalCounter {
    private(set) var domains: [String] = []
    func record(_ rawID: String) {
        domains.append(rawID)
    }
}

@Suite("Background Sync & On-Demand Finder Streaming")
struct DriveBackgroundSyncTests {
    private let owner = "did:plc:syncowner1234567890abcd"

    @Test func onDemandSyncSkipsUntouchedRemoteBlocksAndFetchesOnOpen() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let server = DriveTestSpace().drive()
        let remotePayload = Data(repeating: 0x4B, count: DriveFormat.blockSize + 55)
        let uploaded = try await DriveFiles.importItems(
            [try dir.file("cloud-doc.bin", bytes: remotePayload)],
            into: nil,
            catalog: DriveCatalog(),
            storage: server
        )
        let remoteID = try #require(uploaded.selection.first)
        let remoteBlockKey = try #require(uploaded.catalog.items[remoteID]?.current?.blocks.first)

        let offlineRoot = dir.root.appendingPathComponent("Offline")
        let stateRoot = dir.root.appendingPathComponent("SyncState")
        let locksRoot = dir.root.appendingPathComponent("Locks")
        let replica = DriveReplica(root: offlineRoot, account: owner)
        let configStore = DriveSharedConfigStore(root: stateRoot)
        let domainID = DriveDomainDescriptor.domainRawID(forAccountDID: owner)
        let stateStore = DriveDomainStateStore(domainID: domainID, root: stateRoot)

        let engine = DriveFileProviderEngine(
            domainID: domainID,
            displayName: "My Drive - sync.test",
            backend: .cloud(
                accountDID: owner,
                replica: replica,
                remoteProvider: { server },
                remoteLockURL: DriveCrossProcessLock.remoteLockURL(forAccountDID: owner, locksRoot: locksRoot)
            ),
            stateStore: stateStore,
            configStore: configStore
        )

        // Initialize in on-demand mode: catalog arrives, untouched remote blocks do NOT download eagerly
        try await engine.ensureInitialized()
        #expect(try await replica.syncMode() == .onDemand)
        let cachedDisk = await replica.localDisk()
        await #expect(throws: Error.self) {
            _ = try await cachedDisk.get(remoteBlockKey)
        }

        // Opening the file via fetchContents streams from remote AND caches locally
        let fetchDir = dir.root.appendingPathComponent("Opened")
        let fetched = try await engine.fetchContents(
            for: NSFileProviderItemIdentifier(remoteID.uuidString.lowercased()),
            destinationDirectory: fetchDir
        )
        #expect(try Data(contentsOf: fetched.url) == remotePayload)
        let nowCached = try await cachedDisk.get(remoteBlockKey)
        #expect(nowCached.count == DriveFormat.blockSize)
    }

    @Test func backgroundSyncRunnerMergesDetectsConflictsAndPreservesOnDemandFiles() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let server = DriveTestSpace().drive()
        let basePayload = Data("shared base".utf8)
        let initial = try await DriveFiles.importItems(
            [try dir.file("shared.txt", bytes: basePayload)],
            into: nil,
            catalog: DriveCatalog(),
            storage: server
        )
        let sharedID = try #require(initial.selection.first)

        let offlineRoot = dir.root.appendingPathComponent("Offline")
        let stateRoot = dir.root.appendingPathComponent("SyncState")
        let locksRoot = dir.root.appendingPathComponent("Locks")
        let configStore = DriveSharedConfigStore(root: stateRoot)
        try await configStore.saveAccounts([
            DrivePersistedAccountRecord(id: owner, handle: "owner.test", authMode: "publicOAuth")
        ])
        try await configStore.saveConfig(DriveFinderConfig(
            enabledAccountDIDs: [owner],
            accountHandles: [owner: "owner.test"],
            localDriveEnabled: false,
            backgroundSyncEnabled: true,
            showMenuBarExtra: true,
            syncPaused: false,
            pollIntervalSeconds: 60
        ))

        let signalCounter = DomainSignalCounter()
        let runner = DriveBackgroundSyncRunner(
            configStore: configStore,
            offlineRoot: offlineRoot,
            locksRoot: locksRoot,
            storageFactory: { _ in server },
            signalDomain: { domain in
                let rawID = domain.identifier.rawValue
                await signalCounter.record(rawID)
            }
        )

        // First background pass initializes domain and reports upToDate
        let pass1 = await runner.syncAll(force: false)
        #expect(pass1.count == 1)
        #expect(pass1[0].state == .upToDate)

        // Independent remote file appears; background pass pulls it and signals Finder
        let other = try await DriveFiles.text("from phone", named: "phone.txt", parent: nil, catalog: initial.catalog, storage: server)
        let phoneID = try #require(other.selection.first)
        let pass2 = await runner.syncAll(force: false)
        #expect(pass2[0].state == .upToDate)
        #expect(await signalCounter.domains.count >= 1)

        // Simulate local edit + conflicting remote edit to the SAME file
        let replica = DriveReplica(root: offlineRoot, account: owner)
        let localSnap = try #require(try await replica.snapshot())
        _ = try await DriveFiles.text("local Finder edit", named: "shared.txt", parent: nil, catalog: localSnap.catalog, storage: replica, replacing: sharedID)
        _ = try await DriveFiles.text("remote edit", named: "shared.txt", parent: nil, catalog: other.catalog, storage: server, replacing: sharedID)

        let conflictPass = await runner.syncAll(force: false)
        #expect(conflictPass[0].state == .conflict)

        // preserveAndRefresh uses hybrid readable so even uncached `phone.txt` is preserved safely!
        let preservedLib = DiskDriveStorage(root: dir.root.appendingPathComponent("Preserved"))
        let resolved = try await replica.preserveAndRefresh(with: server, owner: owner, library: preservedLib)
        #expect(!resolved.status.pending)
        let savedLocal = try await preservedLib.load()
        let savedPhone = try #require(savedLocal.items.values.first { $0.name == "phone.txt" }?.current)
        #expect(try await DriveFiles.read(savedPhone, from: preservedLib, maximum: 64) == Data("from phone".utf8))
        let savedShared = try #require(savedLocal.items.values.first { $0.name == "shared.txt" }?.current)
        #expect(try await DriveFiles.read(savedShared, from: preservedLib, maximum: 64) == Data("local Finder edit".utf8))
        _ = phoneID
    }

    @Test func crossProcessLockSerializesConcurrentTasks() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let lockURL = dir.root.appendingPathComponent("shared.lock")

        actor Counter {
            var active = 0
            var maxActive = 0
            func enter() {
                active += 1
                maxActive = max(maxActive, active)
            }
            func leave() { active -= 1 }
        }
        let counter = Counter()

        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<5 {
                group.addTask {
                    try await DriveCrossProcessLock.withLock(at: lockURL, timeout: .seconds(5)) {
                        await counter.enter()
                        try await Task.sleep(for: .milliseconds(25))
                        await counter.leave()
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(await counter.maxActive == 1)
    }

    @Test func sharedConfigStoreAndLegacyMigration() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let configStore = DriveSharedConfigStore(root: dir.root.appendingPathComponent("Config"))
        let updated = try await configStore.updateConfig { cfg in
            cfg.localDriveEnabled = true
            cfg.pollIntervalSeconds = 5 // clamped to 15
        }
        #expect(updated.localDriveEnabled == true)
        #expect(updated.pollIntervalSeconds == 15)
        #expect(configStore.loadConfig() == updated)

        // Legacy library migration copies existing data without touching target when already populated
        let legacy = dir.root.appendingPathComponent("LegacyLibrary")
        let shared = dir.root.appendingPathComponent("SharedLibrary")
        let locks = dir.root.appendingPathComponent("Locks")
        let legacyDisk = DiskDriveStorage(root: legacy)
        _ = try await DriveFiles.text("hello", named: "legacy.txt", parent: nil, catalog: DriveCatalog(), storage: legacyDisk)
        DriveSharedContainer.migrateLegacyLibrary(from: legacy, to: shared, lockRoot: locks)
        let migratedCatalog = try await DiskDriveStorage(root: shared).load()
        #expect(migratedCatalog.items.count == 1)
        #expect(migratedCatalog.items.values.first?.name == "legacy.txt")
    }

    @Test func cheapLatestRevisionSkipsCatalogBlockDownloadsWhenUnchanged() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        actor ReadCounter {
            var getCount = 0
            var headCount = 0
            func recordGet() { getCount += 1 }
            func recordHead() { headCount += 1 }
        }
        let counter = ReadCounter()
        let backing = DriveTestSpace()
        let seed = try await DriveFiles.text("hello", named: "unchanged.txt", parent: nil, catalog: DriveCatalog(), storage: backing.drive())
        _ = seed

        let countedSpace = SpaceDriveStorage(
            access: .personal,
            wire: .init(
                policy: { .personal },
                latest: {
                    let catalog = try await backing.drive().load()
                    if catalog.revision == 0 { return nil }
                    let encoded = try catalog.encoded()
                    let key = DriveFormat.digest(encoded)
                    return SpaceDriveStorage.Record(
                        key: SpaceDriveStorage.revisionKey(catalog.revision),
                        value: .init(data: .object([
                            "$type": .string(SpaceDriveStorage.revisionCollection),
                            "format": .integer(1),
                            "revision": .integer(catalog.revision),
                            "blocks": .array([.string(key)])
                        ]))
                    )
                },
                read: { collection, key in
                    await counter.recordGet()
                    if collection == SpaceDriveStorage.blockCollection {
                        let catalog = try await backing.drive().load()
                        let encoded = try catalog.encoded()
                        if DriveFormat.digest(encoded) == key {
                            return .init(data: .object([
                                "$type": .string(SpaceDriveStorage.blockCollection),
                                "data": .bytes(.init(data: encoded))
                            ]))
                        }
                        let data = try await backing.drive().get(key)
                        return .init(data: .object([
                            "$type": .string(SpaceDriveStorage.blockCollection),
                            "data": .bytes(.init(data: data))
                        ]))
                    }
                    throw DriveError.invalidData
                },
                create: { _, _, _ in throw DriveError.readOnly },
                latestRevisionNumber: {
                    await counter.recordHead()
                    return try await backing.drive().load().revision
                }
            )
        )

        let offlineRoot = dir.root.appendingPathComponent("Offline")
        let stateRoot = dir.root.appendingPathComponent("SyncState")
        let locksRoot = dir.root.appendingPathComponent("Locks")
        let replica = DriveReplica(root: offlineRoot, account: owner)
        let configStore = DriveSharedConfigStore(root: stateRoot)
        let domainID = DriveDomainDescriptor.domainRawID(forAccountDID: owner)
        let stateStore = DriveDomainStateStore(domainID: domainID, root: stateRoot)

        let engine = DriveFileProviderEngine(
            domainID: domainID,
            displayName: "My Drive - headcheck.test",
            backend: .cloud(
                accountDID: owner,
                replica: replica,
                remoteProvider: { countedSpace },
                remoteLockURL: DriveCrossProcessLock.remoteLockURL(forAccountDID: owner, locksRoot: locksRoot)
            ),
            stateStore: stateStore,
            configStore: configStore
        )

        // First sync enables replica and fetches catalog.
        try await engine.ensureInitialized()
        let getsAfterInit = await counter.getCount
        #expect(getsAfterInit > 0)

        // Subsequent non-forced sync sees identical revision via latestRevision() and performs ZERO block reads.
        let changed = try await engine.syncWithRemote(force: false)
        #expect(changed == false)
        #expect(await counter.headCount >= 1)
        #expect(await counter.getCount == getsAfterInit)
    }

    @Test func perDomainPauseSkipsPausedAccountWhileOtherAccountSyncs() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let accountA = "did:plc:accountA000000000000000"
        let accountB = "did:plc:accountB000000000000000"
        let serverA = DriveTestSpace().drive()
        let serverB = DriveTestSpace().drive()

        _ = try await DriveFiles.text("initial A", named: "a.txt", parent: nil, catalog: DriveCatalog(), storage: serverA)
        _ = try await DriveFiles.text("initial B", named: "b.txt", parent: nil, catalog: DriveCatalog(), storage: serverB)

        let offlineRoot = dir.root.appendingPathComponent("Offline")
        let stateRoot = dir.root.appendingPathComponent("SyncState")
        let locksRoot = dir.root.appendingPathComponent("Locks")
        let configStore = DriveSharedConfigStore(root: stateRoot)

        try await configStore.saveAccounts([
            DrivePersistedAccountRecord(id: accountA, handle: "alice.test", authMode: "publicOAuth"),
            DrivePersistedAccountRecord(id: accountB, handle: "bob.test", authMode: "publicOAuth")
        ])
        try await configStore.saveConfig(DriveFinderConfig(
            enabledAccountDIDs: [accountA, accountB],
            accountHandles: [accountA: "alice.test", accountB: "bob.test"],
            localDriveEnabled: false,
            backgroundSyncEnabled: true,
            showMenuBarExtra: true,
            syncPaused: false,
            pollIntervalSeconds: 60,
            pausedAccountDIDs: [accountA]
        ))

        let runner = DriveBackgroundSyncRunner(
            configStore: configStore,
            offlineRoot: offlineRoot,
            locksRoot: locksRoot,
            storageFactory: { did in
                did == accountA ? serverA : serverB
            },
            signalDomain: { _ in }
        )

        let statuses = await runner.syncAll(force: false)
        #expect(statuses.count == 2)
        let statusA = try #require(statuses.first { $0.accountDID == accountA })
        let statusB = try #require(statuses.first { $0.accountDID == accountB })
        #expect(statusA.state == .paused)
        #expect(statusB.state == .upToDate)

        // Legacy config JSON without pausedAccountDIDs decodes cleanly with empty set
        let legacyJSON = Data("""
        {"enabledAccountDIDs":["\(accountA)"],"accountHandles":{},"localDriveEnabled":false,"backgroundSyncEnabled":true,"showMenuBarExtra":true,"syncPaused":false,"pollIntervalSeconds":60}
        """.utf8)
        let decoded = try JSONDecoder().decode(DriveFinderConfig.self, from: legacyJSON)
        #expect(decoded.pausedAccountDIDs.isEmpty)
        #expect(!decoded.isPaused(accountDID: accountA))
    }

    @Test func domainSyncStatusCapsSerializedTransferItemsToBound() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let configStore = DriveSharedConfigStore(root: dir.root.appendingPathComponent("SyncState"))
        let domainID = DriveDomainDescriptor.domainRawID(forAccountDID: owner)

        let manyItems: [DriveDomainTransferItem] = (0..<40).map { index in
            DriveDomainTransferItem(
                itemID: UUID(),
                filename: "File-\(index).bin",
                relativePath: "Projects/File-\(index).bin",
                direction: .upload,
                byteSize: Int64(1024 * (index + 1)),
                state: index == 0 ? .transferring : .pending,
                errorMessage: nil
            )
        }

        let status = DriveDomainSyncStatus(
            domainID: domainID,
            accountDID: owner,
            displayName: "My Drive - owner.test",
            state: .syncing,
            pendingChangesCount: 40,
            transferItems: manyItems
        )
        #expect(status.transferItems.count == DriveDomainSyncStatus.maxSerializedTransferItems)

        try configStore.saveStatus(status)
        let loaded = try #require(configStore.loadStatus(for: domainID))
        #expect(loaded.transferItems.count == DriveDomainSyncStatus.maxSerializedTransferItems)
        #expect(loaded.transferItems.first?.filename == "File-0.bin")
        #expect(loaded.transferItems.first?.relativePath == "Projects/File-0.bin")
        #expect(loaded.transferItems.first?.direction == .upload)
        #expect(loaded.transferItems.first?.byteSize == 1024)
        #expect(loaded.transferItems.first?.state == .transferring)

        // Legacy status JSON without transferItems decodes cleanly with empty array
        let legacyStatusJSON = Data("""
        {"domainID":"\(domainID)","accountDID":"\(owner)","displayName":"My Drive - owner.test","state":"upToDate","pendingChangesCount":0,"updatedAt":0}
        """.utf8)
        let decodedStatus = try JSONDecoder().decode(DriveDomainSyncStatus.self, from: legacyStatusJSON)
        #expect(decodedStatus.transferItems.isEmpty)
    }
}
