import AppKit
import Darwin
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

private struct UncheckedTestBox<Value>: @unchecked Sendable {
    let value: Value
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

    // MARK: - Parallel Fetch, Auth Cache & Coalesced Background Sync Tests

    private actor AsyncGate {
        private var isOpen = true
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func close() { isOpen = false }

        func open() {
            isOpen = true
            let pending = waiters
            waiters.removeAll()
            for waiter in pending {
                waiter.resume()
            }
        }

        func wait() async {
            if isOpen { return }
            await withCheckedContinuation { continuation in
                if isOpen {
                    continuation.resume()
                } else {
                    waiters.append(continuation)
                }
            }
        }
    }

    private actor InstrumentedRemoteStorage: DriveStorage {
        let backing: any DriveStorage
        let gate: AsyncGate?
        let getDelay: Duration
        let lockProbeURL: URL?

        private(set) var activeGets = 0
        private(set) var maxConcurrentGets = 0
        private(set) var totalGets = 0
        private(set) var totalLoads = 0
        private(set) var totalCommits = 0
        private(set) var lockWasHeldDuringGet = false
        private var failNextGetError: Error?
        private var corruptKey: String?

        init(
            backing: any DriveStorage,
            gate: AsyncGate? = nil,
            getDelay: Duration = .zero,
            lockProbeURL: URL? = nil
        ) {
            self.backing = backing
            self.gate = gate
            self.getDelay = getDelay
            self.lockProbeURL = lockProbeURL
        }

        func setFailNextGet(_ error: Error?) { failNextGetError = error }
        func setCorruptKey(_ key: String?) { corruptKey = key }

        private func probeLockNotHeld() {
            guard let lockProbeURL else { return }
            let fd = open(lockProbeURL.path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { return }
            defer { close(fd) }
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                flock(fd, LOCK_UN)
            } else {
                lockWasHeldDuringGet = true
            }
        }

        func load() async throws -> DriveCatalog {
            totalLoads += 1
            if let gate { await gate.wait() }
            try Task.checkCancellation()
            return try await backing.load()
        }

        func commit(_ catalog: DriveCatalog, replacing revision: Int) async throws {
            totalCommits += 1
            if let gate { await gate.wait() }
            try Task.checkCancellation()
            try await backing.commit(catalog, replacing: revision)
        }

        func put(_ data: Data, key: String) async throws {
            if let gate { await gate.wait() }
            try Task.checkCancellation()
            try await backing.put(data, key: key)
        }

        func get(_ key: String) async throws -> Data {
            if let error = failNextGetError {
                failNextGetError = nil
                throw error
            }
            totalGets += 1
            probeLockNotHeld()
            activeGets += 1
            maxConcurrentGets = max(maxConcurrentGets, activeGets)
            defer { activeGets -= 1 }
            if let gate { await gate.wait() }
            if getDelay > .zero {
                try await Task.sleep(for: getDelay)
            }
            try Task.checkCancellation()
            var data = try await backing.get(key)
            if corruptKey == key, !data.isEmpty {
                data[0] ^= 0xFF
            }
            return data
        }
    }

    private func makeTestPNG(width: Int = 200, height: Int = 120, shade: UInt8 = 160) throws -> Data {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        rep.bitmapData?.update(repeating: shade, count: rep.bytesPerPlane)
        return try #require(rep.representation(using: .png, properties: [:]))
    }

    @Test func parallelFetchContentsAssemblesBlocksCachesAndCancelsPromptly() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let backing = DriveTestSpace().drive()
        let blockCount = 8
        let trailingBytes = 1234
        var payload = Data(capacity: blockCount * DriveFormat.blockSize + trailingBytes)
        for idx in 0..<blockCount {
            payload.append(Data(repeating: UInt8((idx * 29 + 7) & 0xFF), count: DriveFormat.blockSize))
        }
        payload.append(Data(repeating: 0xEE, count: trailingBytes))

        let uploaded = try await DriveFiles.importItems(
            [try dir.file("large-parallel.bin", bytes: payload)],
            into: nil,
            catalog: DriveCatalog(),
            storage: backing
        )
        let itemID = try #require(uploaded.selection.first)
        let firstBlockKey = try #require(uploaded.catalog.items[itemID]?.current?.blocks.first)

        let offlineRoot = dir.root.appendingPathComponent("Offline")
        let stateRoot = dir.root.appendingPathComponent("SyncState")
        let locksRoot = dir.root.appendingPathComponent("Locks")
        let lockURL = DriveCrossProcessLock.authLockURL(forAccountDID: owner, locksRoot: locksRoot)
        let instrumented = InstrumentedRemoteStorage(
            backing: backing,
            getDelay: .milliseconds(30),
            lockProbeURL: lockURL
        )

        let replica = DriveReplica(root: offlineRoot, account: owner)
        let configStore = DriveSharedConfigStore(root: stateRoot)
        let domainID = DriveDomainDescriptor.domainRawID(forAccountDID: owner)
        let stateStore = DriveDomainStateStore(domainID: domainID, root: stateRoot)

        let engine = DriveFileProviderEngine(
            domainID: domainID,
            displayName: "My Drive - parallel.test",
            backend: .cloud(
                accountDID: owner,
                replica: replica,
                remoteProvider: { instrumented },
                remoteLockURL: lockURL
            ),
            stateStore: stateStore,
            configStore: configStore
        )

        try await engine.ensureInitialized()
        let fetchDir = dir.root.appendingPathComponent("ParallelOut")
        let progress = Progress()
        let fetched = try await engine.fetchContents(
            for: NSFileProviderItemIdentifier(itemID.uuidString.lowercased()),
            destinationDirectory: fetchDir,
            progress: progress
        )

        #expect(try Data(contentsOf: fetched.url) == payload)
        #expect(progress.completedUnitCount == progress.totalUnitCount)
        #expect(await instrumented.maxConcurrentGets >= 2)
        #expect(await instrumented.maxConcurrentGets <= DriveFileProviderEngine.maxConcurrentBlockDownloads)
        #expect(await instrumented.lockWasHeldDuringGet == false)
        // Blocks are cached locally after parallel fetch
        let cachedFirst = try await replica.localDisk().get(firstBlockKey)
        #expect(cachedFirst.count == DriveFormat.blockSize)

        // SHA-256 verification rejects corrupted remote block
        let corruptReplica = DriveReplica(root: dir.root.appendingPathComponent("OfflineCorrupt"), account: owner)
        let corruptRemote = InstrumentedRemoteStorage(backing: backing)
        await corruptRemote.setCorruptKey(firstBlockKey)
        let corruptEngine = DriveFileProviderEngine(
            domainID: domainID,
            displayName: "My Drive - corrupt.test",
            backend: .cloud(
                accountDID: owner,
                replica: corruptReplica,
                remoteProvider: { corruptRemote },
                remoteLockURL: lockURL
            ),
            stateStore: DriveDomainStateStore(domainID: domainID, root: dir.root.appendingPathComponent("CorruptState")),
            configStore: configStore
        )
        try await corruptEngine.ensureInitialized()
        await #expect(throws: Error.self) {
            _ = try await corruptEngine.fetchContents(
                for: NSFileProviderItemIdentifier(itemID.uuidString.lowercased()),
                destinationDirectory: dir.root.appendingPathComponent("CorruptOut")
            )
        }

        // Progress cancellation aborts in-flight fetch promptly
        let cancelReplica = DriveReplica(root: dir.root.appendingPathComponent("OfflineCancel"), account: owner)
        let slowRemote = InstrumentedRemoteStorage(backing: backing, getDelay: .seconds(5))
        let cancelEngine = DriveFileProviderEngine(
            domainID: domainID,
            displayName: "My Drive - cancel.test",
            backend: .cloud(
                accountDID: owner,
                replica: cancelReplica,
                remoteProvider: { slowRemote },
                remoteLockURL: lockURL
            ),
            stateStore: DriveDomainStateStore(domainID: domainID, root: dir.root.appendingPathComponent("CancelState")),
            configStore: configStore
        )
        try await cancelEngine.ensureInitialized()
        let cancelProgress = Progress()
        let cancelProgressBox = UncheckedTestBox(value: cancelProgress)
        let cancelOutDir = dir.root.appendingPathComponent("CancelOut")
        let start = ContinuousClock.now
        let fetchTask = Task {
            try await cancelEngine.fetchContents(
                for: NSFileProviderItemIdentifier(itemID.uuidString.lowercased()),
                destinationDirectory: cancelOutDir,
                progress: cancelProgressBox.value
            )
        }
        cancelProgress.cancellationHandler = { fetchTask.cancel() }
        try await Task.sleep(for: .milliseconds(40))
        cancelProgress.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await fetchTask.value
        }
        #expect(ContinuousClock.now - start < .seconds(2))
    }

    @Test func concurrentFetchContentsAndBoundedThumbnailsAvoidCrossProcessLock() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let backing = DriveTestSpace().drive()
        var catalog = DriveCatalog()

        let filePayload = Data(repeating: 0x7C, count: 4 * DriveFormat.blockSize + 99)
        let fileImport = try await DriveFiles.importItems(
            [try dir.file("movie.bin", bytes: filePayload)],
            into: nil,
            catalog: catalog,
            storage: backing
        )
        catalog = fileImport.catalog
        let movieID = try #require(fileImport.selection.first)

        var imageIDs: [NSFileProviderItemIdentifier] = []
        for idx in 0..<6 {
            let png = try makeTestPNG(shade: UInt8(100 + idx * 20))
            let imported = try await DriveFiles.importItems(
                [try dir.file("img-\(idx).png", bytes: png)],
                into: nil,
                catalog: catalog,
                storage: backing
            )
            catalog = imported.catalog
            let id = try #require(imported.selection.first)
            imageIDs.append(NSFileProviderItemIdentifier(id.uuidString.lowercased()))
        }

        let offlineRoot = dir.root.appendingPathComponent("Offline")
        let stateRoot = dir.root.appendingPathComponent("SyncState")
        let locksRoot = dir.root.appendingPathComponent("Locks")
        let lockURL = DriveCrossProcessLock.authLockURL(forAccountDID: owner, locksRoot: locksRoot)
        let remote = InstrumentedRemoteStorage(backing: backing, getDelay: .milliseconds(25), lockProbeURL: lockURL)
        let replica = DriveReplica(root: offlineRoot, account: owner)
        let configStore = DriveSharedConfigStore(root: stateRoot)
        let domainID = DriveDomainDescriptor.domainRawID(forAccountDID: owner)
        let stateStore = DriveDomainStateStore(domainID: domainID, root: stateRoot)

        let engine = DriveFileProviderEngine(
            domainID: domainID,
            displayName: "My Drive - thumbs.test",
            backend: .cloud(
                accountDID: owner,
                replica: replica,
                remoteProvider: { remote },
                remoteLockURL: lockURL
            ),
            stateStore: stateStore,
            configStore: configStore
        )
        try await engine.ensureInitialized()

        actor ThumbRecorder {
            var results: [NSFileProviderItemIdentifier: Data] = [:]
            func record(_ id: NSFileProviderItemIdentifier, _ data: Data?) {
                if let data { results[id] = data }
            }
        }
        let thumbRecorder = ThumbRecorder()

        async let fetchedFile = engine.fetchContents(
            for: NSFileProviderItemIdentifier(movieID.uuidString.lowercased()),
            destinationDirectory: dir.root.appendingPathComponent("FetchOut")
        )
        async let thumbsDone: Void = engine.fetchThumbnails(
            for: imageIDs,
            requestedSize: CGSize(width: 128, height: 128),
            maxConcurrency: 3
        ) { id, data, _ in
            Task { await thumbRecorder.record(id, data) }
        }

        let fileResult = try await fetchedFile
        await thumbsDone
        try await Task.sleep(for: .milliseconds(50))

        #expect(try Data(contentsOf: fileResult.url) == filePayload)
        #expect(await thumbRecorder.results.count == 6)
        #expect(await remote.maxConcurrentGets >= 2)
        #expect(await remote.lockWasHeldDuringGet == false)
    }

    @Test func authClientCacheReusesClientsAndCoordinatesRebuildAfterAuthError() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let lockURL = dir.root.appendingPathComponent("Locks/oauth.lock")
        let cache = DriveAuthClientCache<String>()

        actor FactoryCounter {
            var count = 0
            func next() -> String {
                count += 1
                return "client-\(count)"
            }
        }
        let factoryCounter = FactoryCounter()

        let first = try await cache.getOrCreate(for: owner, lockURL: lockURL) {
            await factoryCounter.next()
        }
        let second = try await cache.getOrCreate(for: owner, lockURL: lockURL) {
            await factoryCounter.next()
        }
        #expect(first == "client-1")
        #expect(second == "client-1")
        #expect(await factoryCounter.count == 1)

        // Auth error invalidates and rebuilds under the cross-process auth lock
        actor AttemptTracker {
            var attempts = 0
            func record() -> Int {
                attempts += 1
                return attempts
            }
        }
        let tracker = AttemptTracker()
        let recovered: String = try await cache.withValue(
            for: owner,
            lockURL: lockURL,
            factory: { await factoryCounter.next() },
            operation: { client in
                let attempt = await tracker.record()
                if attempt == 1 {
                    throw DriveSyncAuthError.authenticationRequired
                }
                return client
            }
        )
        #expect(recovered == "client-2")
        #expect(await factoryCounter.count == 2)

        // Engine also reuses cached remote storage across syncs + fetches and rebuilds on auth error
        let backing = DriveTestSpace().drive()
        let payload = Data("cached auth client payload".utf8)
        let uploaded = try await DriveFiles.importItems(
            [try dir.file("auth-test.txt", bytes: payload)],
            into: nil,
            catalog: DriveCatalog(),
            storage: backing
        )
        let itemID = try #require(uploaded.selection.first)

        let remote = InstrumentedRemoteStorage(backing: backing)
        actor ProviderCounter {
            var calls = 0
            func bump() -> Int {
                calls += 1
                return calls
            }
        }
        let providerCounter = ProviderCounter()
        let replica = DriveReplica(root: dir.root.appendingPathComponent("Offline"), account: owner)
        let stateRoot = dir.root.appendingPathComponent("SyncState")
        let configStore = DriveSharedConfigStore(root: stateRoot)
        let domainID = DriveDomainDescriptor.domainRawID(forAccountDID: owner)

        let engine = DriveFileProviderEngine(
            domainID: domainID,
            displayName: "My Drive - auth.test",
            backend: .cloud(
                accountDID: owner,
                replica: replica,
                remoteProvider: {
                    _ = await providerCounter.bump()
                    return remote
                },
                remoteLockURL: lockURL
            ),
            stateStore: DriveDomainStateStore(domainID: domainID, root: stateRoot),
            configStore: configStore
        )

        try await engine.ensureInitialized()
        _ = try await engine.syncWithRemote(force: false)
        #expect(await providerCounter.calls == 1)

        // Inject one auth error on block fetch: engine rebuilds remote once under auth lock and succeeds
        await remote.setFailNextGet(DriveSyncAuthError.authenticationRequired)
        let fetched = try await engine.fetchContents(
            for: NSFileProviderItemIdentifier(itemID.uuidString.lowercased()),
            destinationDirectory: dir.root.appendingPathComponent("AuthFetchOut")
        )
        #expect(try Data(contentsOf: fetched.url) == payload)
        #expect(await providerCounter.calls == 2)
    }

    @Test func finderMutationsAndEnumerationsReturnImmediatelyAndCoalesceBackgroundSync() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let backing = DriveTestSpace().drive()
        _ = try await DriveFiles.text("initial", named: "seed.txt", parent: nil, catalog: DriveCatalog(), storage: backing)

        let gate = AsyncGate()
        let remote = InstrumentedRemoteStorage(backing: backing, gate: gate)
        let offlineRoot = dir.root.appendingPathComponent("Offline")
        let stateRoot = dir.root.appendingPathComponent("SyncState")
        let locksRoot = dir.root.appendingPathComponent("Locks")
        let replica = DriveReplica(root: offlineRoot, account: owner)
        let configStore = DriveSharedConfigStore(root: stateRoot)
        let domainID = DriveDomainDescriptor.domainRawID(forAccountDID: owner)
        let stateStore = DriveDomainStateStore(domainID: domainID, root: stateRoot)

        actor NotifyTracker {
            var workingSetSignals = 0
            func record(_ signalWorkingSet: Bool) {
                if signalWorkingSet { workingSetSignals += 1 }
            }
        }
        let notifyTracker = NotifyTracker()

        let engine = DriveFileProviderEngine(
            domainID: domainID,
            displayName: "My Drive - asyncsync.test",
            backend: .cloud(
                accountDID: owner,
                replica: replica,
                remoteProvider: { remote },
                remoteLockURL: DriveCrossProcessLock.authLockURL(forAccountDID: owner, locksRoot: locksRoot)
            ),
            stateStore: stateStore,
            configStore: configStore,
            onNotifyChange: { _, signalWorkingSet in
                Task { await notifyTracker.record(signalWorkingSet) }
            }
        )

        try await engine.ensureInitialized()
        let loadsAfterInit = await remote.totalLoads

        // Block remote network completely: Finder RPCs must still return immediately from local replica
        await gate.close()

        let anchor0 = try await engine.currentSyncAnchor()
        let file1URL = try dir.file("one.txt", bytes: Data("one".utf8))
        let created1 = try await engine.createItem(
            basedOn: SyncTestTemplate(name: "one.txt", size: 3),
            fields: [.filename, .contents],
            contents: file1URL
        )
        let file2URL = try dir.file("two.txt", bytes: Data("two".utf8))
        let created2 = try await engine.createItem(
            basedOn: SyncTestTemplate(name: "two.txt", size: 3),
            fields: [.filename, .contents],
            contents: file2URL
        )
        _ = try await engine.modifyItem(
            SyncTestTemplate(id: created1.itemIdentifier.rawValue, name: "one-renamed.txt", size: 3),
            baseVersion: created1.itemVersion,
            changedFields: [.filename],
            contents: nil
        )
        try await engine.deleteItem(identifier: created2.itemIdentifier, baseVersion: created2.itemVersion, options: [])

        // Enumerations also return immediately without awaiting blocked remote
        let listed = try await engine.enumerateItems(container: .rootContainer)
        #expect(listed.items.contains { $0.filename == "one-renamed.txt" })
        let diff = try await engine.enumerateChanges(container: .workingSet, from: anchor0)
        #expect(!diff.updated.isEmpty)

        // Pending uploads are tracked locally before remote unblocks
        #expect(!(try await replica.pendingItemIDs().isEmpty))

        // Unblock remote and await the coalesced background sync
        await gate.open()
        await engine.waitForBackgroundSync()
        try await Task.sleep(for: .milliseconds(30))

        // Coalescing avoided running 6 separate syncs; remote now has the pushed edits
        let extraLoads = await remote.totalLoads - loadsAfterInit
        #expect(extraLoads >= 1 && extraLoads <= 2)
        #expect(try await replica.pendingItemIDs().isEmpty)
        let remoteCatalog = try await backing.load()
        #expect(remoteCatalog.items.values.contains { $0.name == "one-renamed.txt" && $0.trashedAt == nil })
        #expect(await notifyTracker.workingSetSignals >= 1)

        // Manual syncNow remains synchronous and reports remote state directly
        _ = try await DriveFiles.text("remote-added", named: "remote.txt", parent: nil, catalog: remoteCatalog, storage: backing)
        try await engine.performAction(identifier: DriveCustomActionID.syncNow, itemIDs: [])
        let afterManual = try await engine.enumerateItems(container: .rootContainer)
        #expect(afterManual.items.contains { $0.filename == "remote.txt" })
    }
}
