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

/// Finder on one Mac, and the same v3 drive opened on another.
private struct V3Finder {
    let dir: DriveTestDirectory
    let host = DriveV3FakeHost()
    let desk: DriveV3Desk
    let other: DriveV3Storage
    let replica: DriveReplica
    let state: DriveDomainStateStore
    let config: DriveSharedConfigStore
    let engine: DriveFileProviderEngine
    private let id: String

    init(_ owner: String) async throws {
        dir = try DriveTestDirectory()
        let code = try DriveSpaceCipher.generateRecoveryCode()
        other = try DriveV3Desk(host, in: dir.root).storage()
        _ = try await other.create(recoveryCode: code)
        desk = try DriveV3Desk(host, in: dir.root, code: code)
        replica = DriveReplica(root: dir.root.appending(path: "Offline"), account: owner)
        config = DriveSharedConfigStore(root: dir.root.appending(path: "SyncState"))
        id = DriveDomainDescriptor.domainRawID(forAccountDID: owner)
        state = DriveDomainStateStore(domainID: id, root: config.root)
        engine = DriveFileProviderEngine(
            domainID: id, displayName: "My Drive",
            backend: .cloud(
                accountDID: owner, replica: replica, remoteProvider: { [desk, host] in try Self.storage(desk, host) },
                remoteLockURL: DriveCrossProcessLock.remoteLockURL(forAccountDID: owner, locksRoot: dir.root.appending(path: "Locks"))
            ),
            stateStore: state, configStore: config
        )
    }

    /// Opened anew every time, as the extension and the helper do.
    private static func storage(_ desk: DriveV3Desk, _ host: DriveV3FakeHost) throws -> DriveV3Storage {
        try DriveV3Storage(
            store: desk.mac.store(DriveV3PacedHost(host, policy: .stop)), vaultStore: desk.mac.vaults,
            journal: DriveV3Journal(file: desk.journalFile),
            known: DriveV3StateFile(url: desk.stateFile, space: DriveV3Mac.space)
        )
    }

    func storage() throws -> DriveV3Storage { try Self.storage(desk, host) }

    var status: DriveDomainSyncStatus? { config.loadStatus(for: id) }

    func name(_ id: UUID) -> NSFileProviderItemIdentifier { NSFileProviderItemIdentifier(id.uuidString.lowercased()) }

    /// Saved on the other Mac.
    func add(_ name: String, _ bytes: Data) async -> UUID? {
        try? await DriveFiles.importItems([dir.file(name, bytes: bytes)], into: nil, catalog: other.load(), storage: other).selection.first
    }

    func open(_ id: UUID) async throws -> Data {
        try await Data(contentsOf: engine.fetchContents(for: name(id), destinationDirectory: dir.root.appending(path: "Opened")).url)
    }

    func write(_ id: UUID, _ file: String, _ bytes: Data) async throws {
        _ = try await engine.modifyItem(
            template: .init(SyncTestTemplate(id: name(id).rawValue, name: file)), changedFields: .contents,
            contents: dir.file("edited-\(UUID().uuidString)", bytes: bytes)
        )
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
        let remoteBlockKey = try #require(uploaded.catalog.items[remoteID]?.current?.blocks?.first)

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

    private func runner(in dir: DriveTestDirectory, _ storage: any DriveStorage) async throws -> DriveBackgroundSyncRunner {
        try await runner(in: dir) { _ in storage }
    }

    private func runner(
        in dir: DriveTestDirectory, _ storage: @escaping @Sendable (String) async throws -> any DriveStorage
    ) async throws -> DriveBackgroundSyncRunner {
        let configStore = DriveSharedConfigStore(root: dir.root.appending(path: "SyncState"))
        try await configStore.saveAccounts([DrivePersistedAccountRecord(id: owner, handle: "owner.test", authMode: "publicOAuth")])
        try await configStore.saveConfig(DriveFinderConfig(
            enabledAccountDIDs: [owner], accountHandles: [owner: "owner.test"], localDriveEnabled: false,
            backgroundSyncEnabled: true, showMenuBarExtra: true, syncPaused: false, pollIntervalSeconds: 60
        ))
        return DriveBackgroundSyncRunner(
            configStore: configStore, offlineRoot: dir.root.appending(path: "Offline"),
            locksRoot: dir.root.appending(path: "Locks"), storageFactory: storage, signalDomain: { _ in }
        )
    }

    @Test func theHelperKeepsTheEdit() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let host = DriveV3FakeHost()
        let storage = try DriveV3Desk(host, in: dir.root).storage()
        _ = try await storage.create(recoveryCode: DriveSpaceCipher.generateRecoveryCode())
        let runner = try await runner(in: dir, storage)
        #expect(await runner.syncAll().map(\.state) == [.upToDate])

        let replica = DriveReplica(root: dir.root.appending(path: "Offline"), account: owner)
        let bytes = Data(repeating: 7, count: 3_000_000)
        let edited = try await DriveFiles.importItems(
            [try dir.file("Large.bin", bytes: bytes)], into: nil, catalog: replica.load(), storage: replica
        )
        await host.allowUploads(false)
        let refused = try #require(await runner.syncAll().first)
        #expect(refused.state == .authRequired && refused.pendingChangesCount == 1)
        #expect(refused.lastError == DriveError.uploadPermissionMissing.localizedDescription)
        #expect(try await replica.snapshot()?.catalog == edited.catalog)
        #expect(await host.stored(.item).isEmpty)

        // Reconnected.
        await host.allowUploads(true)
        let sent = try #require(await runner.syncAll().first)
        #expect(sent.state == .upToDate && sent.pendingChangesCount == 0)
        #expect(await host.stored(.item).count == 1)
    }

    @Test func openingAFileOnDemand() async throws {
        let finder = try await V3Finder(owner)
        defer { finder.dir.cleanUp() }
        let bytes = Data((0..<900_000).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 7) })
        let id = try #require(await finder.add("Photo.bin", bytes))
        try await finder.engine.ensureInitialized()
        let version = try #require(await finder.replica.snapshot()?.catalog.items[id]?.current)
        #expect(await !finder.replica.contains(version))

        #expect(try await finder.open(id) == bytes)
        #expect(await finder.replica.contains(version))
        #expect(await finder.host.requests.contains("download"))
        await finder.host.clearRequests()
        #expect(try await finder.open(id) == bytes)
        #expect(await finder.host.requests.isEmpty)
    }

    @Test func savingTheSameBytesAddsNoVersion() async throws {
        let finder = try await V3Finder(owner)
        defer { finder.dir.cleanUp() }
        let bytes = Data(repeating: 9, count: 500_000)
        let id = try #require(await finder.add("Notes.bin", bytes))
        try await finder.engine.ensureInitialized()
        _ = try await finder.open(id)

        try await finder.write(id, "Notes.bin", bytes)
        #expect(try await finder.replica.snapshot()?.catalog.items[id]?.versions.count == 1)
        try await finder.write(id, "Notes.bin", bytes + [1])
        #expect(try await finder.replica.snapshot()?.catalog.items[id]?.versions.count == 2)
        #expect(try await finder.other.load().items[id]?.versions.count == 2)
    }

    @Test func aPermanentDeletionLeavesFinder() async throws {
        let finder = try await V3Finder(owner)
        defer { finder.dir.cleanUp() }
        let shown = try #require(await finder.add("Shown.txt", Data("shown".utf8)))
        let hidden = try #require(await finder.add("Hidden.txt", Data("hidden".utf8)))
        try await finder.engine.ensureInitialized()
        let anchor = try await finder.engine.currentSyncAnchor()
        try await finder.engine.deleteItem(identifier: finder.name(hidden))
        #expect(await finder.state.hiddenTrashIDs() == [hidden])

        let before = try await finder.other.load()
        var draft = before
        try draft.trash([shown])
        try draft.deletePermanently([shown, hidden])
        _ = try await finder.other.save(draft, replacing: before)
        #expect(try await finder.engine.syncWithRemote())

        let changes = try await finder.engine.enumerateChanges(container: .workingSet, from: anchor)
        #expect(Set(changes.deleted) == [finder.name(shown), finder.name(hidden)])
        #expect(changes.updated.isEmpty)
        #expect(await finder.state.hiddenTrashIDs().isEmpty)
    }

    @Test func finderDeleteStillMeansTrash() async throws {
        let finder = try await V3Finder(owner)
        defer { finder.dir.cleanUp() }
        let id = try #require(await finder.add("Keep.txt", Data("keep".utf8)))
        try await finder.engine.ensureInitialized()
        // Once to move it to the Trash, once to empty the Trash.
        try await finder.engine.deleteItem(identifier: finder.name(id))
        try await finder.engine.deleteItem(identifier: finder.name(id))
        let item = try #require(try await finder.other.load().items[id])
        #expect(item.trashedAt != nil && item.current != nil)
    }

    @Test func anIdleCheckReadsNoList() async throws {
        let finder = try await V3Finder(owner)
        defer { finder.dir.cleanUp() }
        _ = await finder.add("One.txt", Data("one".utf8))
        try await finder.engine.ensureInitialized()
        await finder.host.clearRequests()
        // Each check opens the drive anew, so it also confirms that the server still reports it as encrypted.
        #expect(try await !finder.engine.syncWithRemote())
        #expect(await finder.host.requests == ["read vault", "list head"])
    }

    @Test func aLimitStopsRequestsUntilItEnds() async throws {
        let finder = try await V3Finder(owner)
        defer { finder.dir.cleanUp() }
        let runner = try await runner(in: finder.dir) { [finder] _ in try finder.storage() }
        #expect(await runner.syncAll().map(\.state) == [.upToDate])
        #expect(await runner.nextPollInterval(after: runner.syncAll()) == 60)
        _ = try await DriveFiles.text("mine", named: "Mine.txt", parent: nil, catalog: finder.replica.load(), storage: finder.replica)

        await finder.host.limit("apply", headers: ["retry-after": "600"])
        let start = Date()
        let limited = await runner.syncAll()
        let resumes = try #require(limited.first?.resumesAt)
        #expect(limited.map(\.state) == [.limited] && limited.first?.pendingChangesCount == 1)
        #expect(abs(resumes.timeIntervalSince(start) - 600) < 30)
        #expect(await runner.nextPollInterval(after: limited, now: resumes - 500) == 500)
        #expect(await runner.nextPollInterval(after: limited, now: resumes - 20) == 20)

        await finder.host.clearRequests()
        #expect(await runner.syncAll().map(\.state) == [.limited])
        _ = try await finder.engine.enumerateItems(container: .rootContainer)
        #expect(await finder.host.requests.isEmpty)

        // Sync Now tries at once.
        let sent = await runner.syncAll(force: true)
        #expect(sent.map(\.state) == [.upToDate] && sent.first?.resumesAt == nil)
        #expect(try await finder.other.load().items.count == 1)
    }

    @Test func syncingResumesWhenTheLimitEnds() async throws {
        let finder = try await V3Finder(owner)
        defer { finder.dir.cleanUp() }
        try await finder.engine.ensureInitialized()
        var status = try #require(finder.status)
        status.state = .limited
        status.resumesAt = Date() - 1
        try finder.config.saveStatus(status)
        await finder.host.clearRequests()
        _ = try await finder.engine.syncWithRemote()
        #expect(await !finder.host.requests.isEmpty)
        #expect(finder.status?.state == .upToDate)
    }

    @Test func openingAFileMayReachTheLimit() async throws {
        let finder = try await V3Finder(owner)
        defer { finder.dir.cleanUp() }
        let id = try #require(await finder.add("Later.bin", Data(repeating: 3, count: 400_000)))
        try await finder.engine.ensureInitialized()
        await finder.host.limit("download", headers: ["retry-after": "600"])
        await #expect(throws: NSFileProviderError(.serverUnreachable)) { try await finder.open(id) }
        #expect(finder.status?.state == .limited)
        await finder.host.clearRequests()
        _ = try await finder.engine.syncWithRemote()
        #expect(await finder.host.requests.isEmpty)
        // Asking again for a file is worth a try.
        #expect(try await finder.open(id).count == 400_000)
    }

    @Test func anOldStatusFileStillLoads() throws {
        let status = DriveDomainSyncStatus(domainID: "a", accountDID: owner, displayName: "My Drive", resumesAt: Date())
        var fields = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(status)) as? [String: Any])
        #expect(fields.removeValue(forKey: "resumesAt") != nil)
        let old = try JSONDecoder().decode(DriveDomainSyncStatus.self, from: JSONSerialization.data(withJSONObject: fields))
        #expect(old.resumesAt == nil && old.displayName == "My Drive")
    }

    @Test func olderDrivesNeedNothing() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        // Today's format keeps contents in records, so it never uploads a blob.
        let server = DriveTestSpace().drive()
        let runner = try await runner(in: dir, server)
        #expect(await runner.syncAll().map(\.state) == [.upToDate])
        let replica = DriveReplica(root: dir.root.appending(path: "Offline"), account: owner)
        _ = try await DriveFiles.text("mine", named: "Mine.txt", parent: nil, catalog: replica.load(), storage: replica)
        #expect(await runner.syncAll().map(\.state) == [.upToDate])
        #expect(try await server.load().items.count == 1)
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
}
