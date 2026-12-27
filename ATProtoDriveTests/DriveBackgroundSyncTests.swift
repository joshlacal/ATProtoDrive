import FileProvider
import Foundation
import Petrel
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

    @Test func unchangedCommitRevSkipsListRecordsAndAdvancesViaListRepoOps() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        actor Telemetry {
            var commitRev = "3kq2w7hxyzs2a"
            var opsBySince: [String: Set<String>] = [:]
            var listScans = 0
            var commitRevChecks = 0
            var repoOpsChecks = 0
            func recordListScan() { listScans += 1 }
            func recordCommitRevCheck() { commitRevChecks += 1 }
            func recordRepoOpsCheck() { repoOpsChecks += 1 }
            func advance(to newRev: String, from oldRev: String, revisionKeys: Set<String>) {
                commitRev = newRev
                opsBySince[oldRev] = revisionKeys
            }
        }

        let telemetry = Telemetry()
        let backing = DriveTestSpace()
        let writer = backing.drive()
        let rev1 = try await DriveFiles.text("v1", named: "doc.txt", parent: nil, catalog: DriveCatalog(), storage: writer)

        let trackedSpace = SpaceDriveStorage(
            access: .personal,
            wire: .init(
                policy: { .personal },
                latest: {
                    await telemetry.recordListScan()
                    return try await writer.wire.latest()
                },
                read: { collection, key in
                    try await writer.wire.read(collection, key)
                },
                create: { collection, key, record in
                    try await writer.wire.create(collection, key, record)
                },
                latestRevisionNumber: {
                    await telemetry.recordListScan()
                    return try await writer.latestRevision()
                },
                latestCommitRev: {
                    await telemetry.recordCommitRevCheck()
                    return await telemetry.commitRev
                },
                listRepoOps: { since in
                    await telemetry.recordRepoOpsCheck()
                    return await telemetry.opsBySince[since]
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
            displayName: "My Drive - commitrev.test",
            backend: .cloud(
                accountDID: owner,
                replica: replica,
                remoteProvider: { trackedSpace },
                remoteLockURL: DriveCrossProcessLock.remoteLockURL(forAccountDID: owner, locksRoot: locksRoot)
            ),
            stateStore: stateStore,
            configStore: configStore
        )

        try await engine.ensureInitialized()
        #expect(try await replica.remoteCheckpoint() == DriveRemoteCommitCheckpoint(commitRev: "3kq2w7hxyzs2a", revision: 1))
        let scansAfterInit = await telemetry.listScans
        let commitChecksAfterInit = await telemetry.commitRevChecks

        // Idle poll with unchanged commitRev performs zero listRecords scans and zero listRepoOps calls.
        let idleChanged = try await engine.syncWithRemote(force: false)
        #expect(idleChanged == false)
        #expect(await telemetry.listScans == scansAfterInit)
        #expect(await telemetry.repoOpsChecks == 0)
        #expect(await telemetry.commitRevChecks == commitChecksAfterInit + 1)

        // Remote edit advances commitRev: discovered via listRepoOps with zero listRecords scans.
        _ = try await DriveFiles.text("v2", named: "remote.txt", parent: nil, catalog: rev1.catalog, storage: writer)
        await telemetry.advance(
            to: "3kq2w7hxyzs2b",
            from: "3kq2w7hxyzs2a",
            revisionKeys: [SpaceDriveStorage.revisionKey(2)]
        )
        let activeChanged = try await engine.syncWithRemote(force: false)
        #expect(activeChanged == true)
        #expect(await telemetry.listScans == scansAfterInit)
        #expect(await telemetry.repoOpsChecks == 1)
        #expect(try await replica.remoteCheckpoint() == DriveRemoteCommitCheckpoint(commitRev: "3kq2w7hxyzs2b", revision: 2))
        let syncedCatalog = try await replica.load()
        #expect(syncedCatalog.items.values.contains(where: { $0.name == "remote.txt" }))
    }

    @Test func syncWithRemoteAndLocalEditsDiscoversRemoteHeadOnce() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        actor HeadScanCounter {
            var scans = 0
            func record() { scans += 1 }
            func reset() { scans = 0 }
        }

        let counter = HeadScanCounter()
        let backing = DriveTestSpace()
        let writer = backing.drive()
        let seed = try await DriveFiles.text("seed", named: "base.txt", parent: nil, catalog: DriveCatalog(), storage: writer)

        let countedSpace = SpaceDriveStorage(
            access: .personal,
            wire: .init(
                policy: { .personal },
                latest: {
                    await counter.record()
                    return try await writer.wire.latest()
                },
                read: { collection, key in
                    try await writer.wire.read(collection, key)
                },
                create: { collection, key, record in
                    try await writer.wire.create(collection, key, record)
                },
                latestRevisionNumber: {
                    await counter.record()
                    return try await writer.latestRevision()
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
            displayName: "My Drive - singlehead.test",
            backend: .cloud(
                accountDID: owner,
                replica: replica,
                remoteProvider: { countedSpace },
                remoteLockURL: DriveCrossProcessLock.remoteLockURL(forAccountDID: owner, locksRoot: locksRoot)
            ),
            stateStore: stateStore,
            configStore: configStore
        )

        try await engine.ensureInitialized()

        // Create both a local pending edit and an independent remote update.
        let localSnap = try #require(try await replica.snapshot())
        _ = try await DriveFiles.text("local", named: "local.txt", parent: nil, catalog: localSnap.catalog, storage: replica)
        _ = try await DriveFiles.text("remote", named: "remote.txt", parent: nil, catalog: seed.catalog, storage: writer)

        await counter.reset()
        let changed = try await engine.syncWithRemote(force: false)
        #expect(changed == true)
        #expect(await counter.scans == 1)

        let merged = try await replica.load()
        #expect(merged.items.values.contains(where: { $0.name == "local.txt" }))
        #expect(merged.items.values.contains(where: { $0.name == "remote.txt" }))
    }

    @Test func syncAllPollsAccountsConcurrentlyWithoutBlockingOnSlowAccount() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let slowDID = "did:plc:account1aaaaaaaaaaaaaaaa"
        let fastDID = "did:plc:account2bbbbbbbbbbbbbbbb"
        let failingDID = "did:plc:account3cccccccccccccccc"

        let slowSpace = DriveTestSpace().drive()
        let fastSpace = DriveTestSpace().drive()
        _ = try await DriveFiles.text("slow", named: "slow.txt", parent: nil, catalog: DriveCatalog(), storage: slowSpace)
        _ = try await DriveFiles.text("fast", named: "fast.txt", parent: nil, catalog: DriveCatalog(), storage: fastSpace)

        actor ConcurrencyCoordinator {
            var fastCompleted = false
            var slowSawFastComplete = false
            private var waiters: [CheckedContinuation<Void, Never>] = []

            func markFastComplete() {
                fastCompleted = true
                let pending = waiters
                waiters.removeAll()
                for waiter in pending {
                    waiter.resume()
                }
            }

            func waitForFastOrTimeout() async {
                if fastCompleted {
                    slowSawFastComplete = true
                    return
                }
                await withTaskGroup(of: Void.self) { group in
                    group.addTask {
                        await withCheckedContinuation { continuation in
                            Task { await self.addWaiter(continuation) }
                        }
                    }
                    group.addTask {
                        try? await Task.sleep(for: .seconds(3))
                    }
                    await group.next()
                    group.cancelAll()
                    await self.releaseWaiters()
                }
                slowSawFastComplete = fastCompleted
            }

            private func addWaiter(_ continuation: CheckedContinuation<Void, Never>) {
                if fastCompleted {
                    continuation.resume()
                } else {
                    waiters.append(continuation)
                }
            }

            private func releaseWaiters() {
                let pending = waiters
                waiters.removeAll()
                for waiter in pending {
                    waiter.resume()
                }
            }
        }

        let coordinator = ConcurrencyCoordinator()
        let offlineRoot = dir.root.appendingPathComponent("Offline")
        let stateRoot = dir.root.appendingPathComponent("SyncState")
        let locksRoot = dir.root.appendingPathComponent("Locks")
        let configStore = DriveSharedConfigStore(root: stateRoot)

        try await configStore.saveAccounts([
            DrivePersistedAccountRecord(id: slowDID, handle: "slow.test", authMode: "publicOAuth"),
            DrivePersistedAccountRecord(id: fastDID, handle: "fast.test", authMode: "publicOAuth"),
            DrivePersistedAccountRecord(id: failingDID, handle: "fail.test", authMode: "publicOAuth")
        ])
        try await configStore.saveConfig(DriveFinderConfig(
            enabledAccountDIDs: [failingDID, fastDID, slowDID],
            accountHandles: [
                slowDID: "slow.test",
                fastDID: "fast.test",
                failingDID: "fail.test"
            ],
            localDriveEnabled: false,
            backgroundSyncEnabled: true,
            showMenuBarExtra: true,
            syncPaused: false,
            pollIntervalSeconds: 60
        ))

        let fastDomainID = DriveDomainDescriptor.domainRawID(forAccountDID: fastDID)
        let runner = DriveBackgroundSyncRunner(
            configStore: configStore,
            offlineRoot: offlineRoot,
            locksRoot: locksRoot,
            storageFactory: { did in
                switch did {
                case slowDID:
                    await coordinator.waitForFastOrTimeout()
                    return slowSpace
                case fastDID:
                    return fastSpace
                default:
                    throw DriveError.unsupportedServer
                }
            },
            signalDomain: { domain in
                if domain.identifier.rawValue == fastDomainID {
                    await coordinator.markFastComplete()
                }
            }
        )

        let statuses = await runner.syncAll(force: false)
        #expect(await coordinator.slowSawFastComplete == true)
        #expect(statuses.map(\.accountDID) == [slowDID, fastDID, failingDID])
        #expect(statuses[0].state == .upToDate)
        #expect(statuses[1].state == .upToDate)
        #expect(statuses[2].state == .error)
    }
}
