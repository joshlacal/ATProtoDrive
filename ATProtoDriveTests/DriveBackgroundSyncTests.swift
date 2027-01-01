import AppKit
import CoreFoundation
import Darwin
import FileProvider
import Foundation
import os
import Petrel
import ServiceManagement
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import ATProtoDrive
@testable import DriveCore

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
        await engine.waitForBackgroundSync()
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
        await finder.engine.waitForBackgroundSync()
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
        await finder.engine.waitForBackgroundSync()
        try await finder.engine.deleteItem(identifier: finder.name(id))
        await finder.engine.waitForBackgroundSync()
        let item = try #require(try await finder.other.load().items[id])
        #expect(item.trashedAt != nil && item.current != nil)
    }

    @Test func anIdleCheckReadsNoList() async throws {
        let finder = try await V3Finder(owner)
        defer { finder.dir.cleanUp() }
        _ = await finder.add("One.txt", Data("one".utf8))
        try await finder.engine.ensureInitialized()
        await finder.host.clearRequests()
        // Cached storage skips re-reading the vault while still checking the AEAD-sealed v3 head without reading the item list.
        #expect(try await !finder.engine.syncWithRemote())
        let requests = await finder.host.requests
        #expect(requests == ["list head"])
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

    @Test func sharedContainerTestingAndFixtureEnvironmentDetection() {
        #expect(DriveSharedContainer.isTestingEnvironment(environment: [:]) == false)
        #expect(DriveSharedContainer.isTestingOrFixtureEnvironment(environment: [:]) == false)

        let xcTestConfigEnv = ["XCTestConfigurationFilePath": "/tmp/fake.xctestconfiguration"]
        let xcTestSessionEnv = ["XCTestSessionIdentifier": "session-123"]
        let publicBrowserFixtureEnv = ["ATPROTODRIVE_FIXTURE_MODE": "public-browser"]
        let driveFixtureEnv = ["ATPROTODRIVE_FIXTURE_MODE": "drive"]
        let unknownFixtureEnv = ["ATPROTODRIVE_FIXTURE_MODE": "unknown"]

        #if DEBUG
        #expect(DriveSharedContainer.isTestingEnvironment(environment: xcTestConfigEnv) == true)
        #expect(DriveSharedContainer.isTestingEnvironment(environment: xcTestSessionEnv) == true)
        #expect(DriveSharedContainer.isTestingEnvironment(environment: publicBrowserFixtureEnv) == false)
        #expect(DriveSharedContainer.isTestingEnvironment(environment: driveFixtureEnv) == false)

        #expect(DriveSharedContainer.isTestingOrFixtureEnvironment(environment: xcTestConfigEnv) == true)
        #expect(DriveSharedContainer.isTestingOrFixtureEnvironment(environment: xcTestSessionEnv) == true)
        #expect(DriveSharedContainer.isTestingOrFixtureEnvironment(environment: publicBrowserFixtureEnv) == true)
        #expect(DriveSharedContainer.isTestingOrFixtureEnvironment(environment: driveFixtureEnv) == true)
        #expect(DriveSharedContainer.isTestingOrFixtureEnvironment(environment: unknownFixtureEnv) == false)

        #expect(DriveSharedContainer.isTestingEnvironment() == true)
        #expect(DriveSharedContainer.isTestingOrFixtureEnvironment() == true)
        #else
        #expect(DriveSharedContainer.isTestingEnvironment(environment: xcTestConfigEnv) == false)
        #expect(DriveSharedContainer.isTestingEnvironment(environment: xcTestSessionEnv) == false)
        #expect(DriveSharedContainer.isTestingOrFixtureEnvironment(environment: xcTestConfigEnv) == false)
        #expect(DriveSharedContainer.isTestingOrFixtureEnvironment(environment: xcTestSessionEnv) == false)
        #expect(DriveSharedContainer.isTestingOrFixtureEnvironment(environment: publicBrowserFixtureEnv) == false)
        #expect(DriveSharedContainer.isTestingOrFixtureEnvironment(environment: driveFixtureEnv) == false)
        #expect(DriveSharedContainer.isTestingOrFixtureEnvironment(environment: unknownFixtureEnv) == false)
        #expect(DriveSharedContainer.isTestingEnvironment() == false)
        #expect(DriveSharedContainer.isTestingOrFixtureEnvironment() == false)
        #endif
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

    private actor InstrumentedRemoteStorage: DriveBlockStorage {
        let backing: any DriveBlockStorage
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
            backing: any DriveBlockStorage,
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

        func commit(_ catalog: DriveCatalog, replacing before: DriveCatalog, from source: any DriveReadable,
                    progress: @escaping DriveProgress) async throws -> DriveCatalog {
            totalCommits += 1
            if let gate { await gate.wait() }
            try Task.checkCancellation()
            return try await backing.commit(catalog, replacing: before, from: source, progress: progress)
        }

        func holds(_ key: String) async -> Bool { await backing.holds(key) }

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
        let firstBlockKey = try #require(uploaded.catalog.items[itemID]?.current?.blocks?.first)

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
        let slowRemote = InstrumentedRemoteStorage(backing: backing, getDelay: .seconds(15))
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
        #expect(ContinuousClock.now - start < .seconds(8))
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
                    self.releaseWaiters()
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

        let manyItems: [DriveDomainTransferItem] = (0..<40).map { (index: Int) -> DriveDomainTransferItem in
            let itemState: DriveTransferItemState = index == 0 ? .transferring : .pending
            let byteSize = Int64(1024 * (index + 1))
            return DriveDomainTransferItem(
                itemID: UUID(),
                filename: "File-\(index).bin",
                relativePath: "Projects/File-\(index).bin",
                direction: .upload,
                byteSize: byteSize,
                state: itemState,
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

    @Test func pausedSyncWithRemoteUsesCombinedReplicaReadWithoutRedundantDecodes() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let server = DriveTestSpace().drive()
        let uploaded = try await DriveFiles.text("hello", named: "Doc.txt", parent: nil, catalog: DriveCatalog(), storage: server)
        let offlineRoot = dir.root.appendingPathComponent("Offline")
        let stateRoot = dir.root.appendingPathComponent("SyncState")
        let locksRoot = dir.root.appendingPathComponent("Locks")

        let writer = DriveReplica(root: offlineRoot, account: owner)
        _ = try await writer.sync(with: server, owner: owner, enable: true)

        let configStore = DriveSharedConfigStore(root: stateRoot)
        try await configStore.saveAccounts([DrivePersistedAccountRecord(id: owner, handle: "owner.test", authMode: "publicOAuth")])
        try await configStore.saveConfig(DriveFinderConfig(
            enabledAccountDIDs: [owner],
            accountHandles: [owner: "owner.test"],
            localDriveEnabled: false,
            backgroundSyncEnabled: true,
            showMenuBarExtra: true,
            syncPaused: true,
            pollIntervalSeconds: 60
        ))

        let domainID = DriveDomainDescriptor.domainRawID(forAccountDID: owner)
        let replica = DriveReplica(root: offlineRoot, account: owner)
        let stateStore = DriveDomainStateStore(domainID: domainID, root: stateRoot)
        let engine = DriveFileProviderEngine(
            domainID: domainID,
            displayName: "My Drive - owner.test",
            backend: .cloud(
                accountDID: owner,
                replica: replica,
                remoteProvider: { server },
                remoteLockURL: DriveCrossProcessLock.remoteLockURL(forAccountDID: owner, locksRoot: locksRoot)
            ),
            stateStore: stateStore,
            configStore: configStore
        )

        #expect(try await engine.syncWithRemote(force: false) == false)
        #expect(try await engine.syncWithRemote(force: false) == false)
        #expect(await replica.stateDecodeCount == 1)

        let status = try #require(configStore.loadStatus(for: domainID))
        #expect(status.state == .paused)
        #expect(status.remoteRevision == uploaded.catalog.revision)
        #expect(status.pendingChangesCount == 0)

        let runner = DriveBackgroundSyncRunner(
            configStore: configStore,
            offlineRoot: offlineRoot,
            locksRoot: locksRoot,
            storageFactory: { _ in server },
            signalDomain: { _ in }
        )
        let statuses = await runner.syncAll(force: false)
        let pausedStatus = try #require(statuses.first { $0.accountDID == owner })
        #expect(pausedStatus.state == .paused)
        #expect(pausedStatus.remoteRevision == uploaded.catalog.revision)
        #expect(pausedStatus.pendingChangesCount == 0)
    }

    // MARK: - App Group Generation Signaling Tests

    private final class RecordedSignalEntries: Sendable {
        private let entries = OSAllocatedUnfairLock(initialState: [DriveSignalEntry]())

        func append(_ entry: DriveSignalEntry) {
            entries.withLock { $0.append(entry) }
        }

        func snapshot() -> [DriveSignalEntry] {
            entries.withLock { $0 }
        }
    }

    private func waitUntil(
        timeout: Duration = .seconds(5),
        pollInterval: Duration = .milliseconds(10),
        condition: () async -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if await condition() {
                return true
            }
            try? await Task.sleep(for: pollInterval)
        }
        return await condition()
    }

    private actor RecordedInvalidations {
        private(set) var targets: [String?] = []
        func record(_ did: String?) {
            targets.append(did)
        }
        func snapshot() -> [String?] {
            targets
        }
    }

    private actor RecordedCoalescedBatches {
        private(set) var batches: [Set<DriveSignalScope>] = []
        func record(_ batch: Set<DriveSignalScope>) {
            batches.append(batch)
        }
        func snapshot() -> [Set<DriveSignalScope>] {
            batches
        }
    }

    @Test func signalLedgerMonotonicGenerationsPermissionsAndBoundedHistory() throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let stateRoot = dir.root.appendingPathComponent("SyncState", isDirectory: true)
        let ledger = DriveSignalLedger(root: stateRoot, useDarwinWakeup: false)
        #expect(ledger.loadState() == nil)

        let domainA = DriveDomainDescriptor.domainRawID(forAccountDID: "did:plc:signalA00000000000000")
        let first = try #require(ledger.record(.driveDidChange, scope: .domain(domainA)))
        let second = try #require(ledger.record(.driveDidChange, scope: .domain(domainA)))
        let authFirst = try #require(ledger.record(.authResolved, scope: .domain(domainA)))

        #expect(first.generation == 1)
        #expect(second.generation == 2)
        #expect(authFirst.generation == 1)

        // Verify 0700 directory and 0600 file permissions
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: stateRoot.path)
        let dirMode = (dirAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        #expect((dirMode & 0o777) == 0o700)

        let fileAttrs = try FileManager.default.attributesOfItem(atPath: ledger.ledgerURL.path)
        let fileMode = (fileAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        #expect((fileMode & 0o777) == 0o600)

        // Burst beyond maxRecentEventsPerKind stays strictly bounded while preserving monotonic counter
        for i in 0..<(DriveSignalLedger.maxRecentEventsPerKind + 15) {
            _ = ledger.record(.driveDidChange, scope: .domain("domain-\(i)"))
        }
        let state = try #require(ledger.loadState())
        let expectedGen = UInt64(2 + DriveSignalLedger.maxRecentEventsPerKind + 15)
        #expect(state.generation(for: .driveDidChange) == expectedGen)
        #expect((state.recentEvents[.driveDidChange]?.count ?? 0) == DriveSignalLedger.maxRecentEventsPerKind)
        let rawSize = try Data(contentsOf: ledger.ledgerURL).count
        #expect(rawSize <= DriveSignalLedger.maxFileBytes)
    }

    @Test func signalObserverSuppressesDuplicateStaleAndSpoofedDarwinWakeups() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let stateRoot = dir.root.appendingPathComponent("SyncState", isDirectory: true)
        let ledger = DriveSignalLedger(root: stateRoot, useDarwinWakeup: true)
        let domainA = DriveDomainDescriptor.domainRawID(forAccountDID: "did:plc:spoofA000000000000000")

        // Seed baseline generation 1 before observer attaches
        _ = ledger.record(.syncRequested, scope: .domain(domainA))

        let received = RecordedSignalEntries()
        let token = ledger.observe(kinds: [.syncRequested, .authResolved], domainID: domainA) { entry in
            received.append(entry)
        }
        defer { token.invalidate() }

        // Spoofed Darwin notifications and repeated polls with unchanged ledger must trigger ZERO handlers
        for _ in 0..<5 {
            CFNotificationCenterPostNotification(
                CFNotificationCenterGetDarwinNotifyCenter(),
                CFNotificationName(DriveSignalLedger.darwinWakeupNotificationName as CFString),
                nil,
                nil,
                true
            )
            token.pollNow()
        }
        try await Task.sleep(for: .milliseconds(80))
        #expect(received.snapshot().isEmpty)

        // Recording a genuine increment triggers the handler exactly once
        let recorded = try #require(ledger.record(.syncRequested, scope: .domain(domainA)))
        #expect(recorded.generation == 2)
        token.pollNow()
        token.pollNow()

        let delivered = await waitUntil(timeout: .seconds(5)) {
            received.snapshot().count >= 1
        }
        #expect(delivered)

        // Brief post-delivery settle check confirming no duplicate delivery fires
        try await Task.sleep(for: .milliseconds(50))
        let entries = received.snapshot()
        #expect(entries.count == 1)
        #expect(entries.first?.generation == 2)
        #expect(entries.first?.kind == .syncRequested)
        #expect(entries.first?.scope == .domain(domainA))
    }

    @Test func signalObserverRoutesDomainScopedAndGlobalSignalsAccurately() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let stateRoot = dir.root.appendingPathComponent("SyncState", isDirectory: true)
        let ledger = DriveSignalLedger(root: stateRoot, useDarwinWakeup: false)
        let domainA = DriveDomainDescriptor.domainRawID(forAccountDID: "did:plc:routeA000000000000000")
        let domainB = DriveDomainDescriptor.domainRawID(forAccountDID: "did:plc:routeB000000000000000")

        let receivedA = RecordedSignalEntries()
        let receivedB = RecordedSignalEntries()

        let tokenA = ledger.observe(kinds: [.driveDidChange, .syncRequested], domainID: domainA) { entry in
            receivedA.append(entry)
        }
        let tokenB = ledger.observe(kinds: [.driveDidChange, .syncRequested], domainID: domainB) { entry in
            receivedB.append(entry)
        }
        defer {
            tokenA.invalidate()
            tokenB.invalidate()
        }

        // Back-to-back domain-scoped writes must route only to their respective observers
        _ = ledger.record(.driveDidChange, scope: .domain(domainA))
        _ = ledger.record(.driveDidChange, scope: .domain(domainB))
        // Explicit global signal routes to both observers
        _ = ledger.record(.syncRequested, scope: .global)

        tokenA.pollNow()
        tokenB.pollNow()

        let delivered = await waitUntil(timeout: .seconds(5)) {
            receivedA.snapshot().count >= 2 && receivedB.snapshot().count >= 2
        }
        #expect(delivered)

        // Brief post-delivery settle check confirming no extra or cross-domain signals arrive
        try await Task.sleep(for: .milliseconds(50))
        let entriesA = receivedA.snapshot()
        let entriesB = receivedB.snapshot()
        #expect(entriesA.count == 2)
        #expect(Set(entriesA.map(\.scope)) == [.domain(domainA), .global])
        #expect(entriesB.count == 2)
        #expect(Set(entriesB.map(\.scope)) == [.domain(domainB), .global])
    }

    @Test func signalLedgerRecoversFromCorruptedEmptyAndOversizedFiles() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let stateRoot = dir.root.appendingPathComponent("SyncState", isDirectory: true)
        let ledger = DriveSignalLedger(root: stateRoot, useDarwinWakeup: false)
        let domainA = DriveDomainDescriptor.domainRawID(forAccountDID: "did:plc:recoverA00000000000000")

        // Initial valid write
        let initial = try #require(ledger.record(.configDidChange, scope: .domain(domainA)))
        #expect(initial.generation == 1)

        let received = RecordedSignalEntries()
        let token = ledger.observe(kinds: [.configDidChange], domainID: domainA) { entry in
            received.append(entry)
        }
        defer { token.invalidate() }

        // Corrupt with invalid JSON
        try Data("{not-valid-json".utf8).write(to: ledger.ledgerURL, options: .atomic)
        #expect(ledger.loadState() == nil)
        token.pollNow()

        // Empty file
        try Data().write(to: ledger.ledgerURL, options: .atomic)
        #expect(ledger.loadState() == nil)

        // Oversized file (> maxFileBytes)
        try Data(repeating: 0x41, count: DriveSignalLedger.maxFileBytes + 128).write(to: ledger.ledgerURL, options: .atomic)
        #expect(ledger.loadState() == nil)

        // Subsequent record recovers cleanly with a fresh epoch and generation 1, and observer delivers it
        let recovered = try #require(ledger.record(.configDidChange, scope: .domain(domainA)))
        #expect(recovered.generation == 1)
        token.pollNow()

        let delivered = await waitUntil(timeout: .seconds(5)) {
            received.snapshot().count >= 1
        }
        #expect(delivered)

        try await Task.sleep(for: .milliseconds(50))
        let entries = received.snapshot()
        #expect(entries.count == 1)
        #expect(entries.first?.generation == 1)
        #expect(entries.first?.kind == .configDidChange)
    }

    @Test func signalCoalescerDebouncesRapidBurstsIntoSingleBatch() async throws {
        let recorded = RecordedCoalescedBatches()
        let coalescer = DriveSignalCoalescer<DriveSignalScope>(delay: .milliseconds(80)) { batch in
            await recorded.record(batch)
        }

        let domainA = DriveDomainDescriptor.domainRawID(forAccountDID: "did:plc:burstA000000000000000")
        let domainB = DriveDomainDescriptor.domainRawID(forAccountDID: "did:plc:burstB000000000000000")

        for _ in 0..<20 {
            await coalescer.submit(.domain(domainA))
        }
        await coalescer.submit(.domain(domainB))

        let delivered = await waitUntil(timeout: .seconds(5)) {
            await recorded.snapshot().count >= 1
        }
        #expect(delivered)

        // Brief post-delivery settle check confirming no duplicate second batch fires
        try await Task.sleep(for: .milliseconds(150))
        let batches = await recorded.snapshot()
        #expect(batches.count == 1)
        #expect(batches.first == [.domain(domainA), .domain(domainB)])
    }

    @Test func backgroundSyncRunnerScopesAuthResolvedInvalidationAndPreservesBackoff() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let accountA = "did:plc:authA00000000000000000"
        let accountB = "did:plc:authB00000000000000000"
        let teamSpaceURI = "at://\(accountB)/blue.catbird.space.drive/team-1"
        let domainA = DriveDomainDescriptor.domainRawID(forAccountDID: accountA)
        let teamDomainB = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: teamSpaceURI)

        let stateRoot = dir.root.appendingPathComponent("SyncState", isDirectory: true)
        let configStore = DriveSharedConfigStore(root: stateRoot)
        try await configStore.saveAccounts([
            DrivePersistedAccountRecord(id: accountA, handle: "alice.test", authMode: "publicOAuth"),
            DrivePersistedAccountRecord(id: accountB, handle: "bob.test", authMode: "publicOAuth"),
        ])
        try await configStore.saveConfig(DriveFinderConfig(
            enabledAccountDIDs: [accountA, accountB],
            accountHandles: [accountA: "alice.test", accountB: "bob.test"],
            enabledTeamDrives: [
                DrivePersistedTeamDriveRecord(
                    spaceURI: teamSpaceURI,
                    groupDID: "did:plc:group00000000000000000",
                    accountDID: accountB,
                    displayName: "Team"
                )
            ],
            localDriveEnabled: false,
            backgroundSyncEnabled: true,
            showMenuBarExtra: true,
            syncPaused: false,
            pollIntervalSeconds: 60
        ))

        let invalidations = RecordedInvalidations()
        let runner = DriveBackgroundSyncRunner(
            configStore: configStore,
            signalLedger: DriveSignalLedger(root: stateRoot, useDarwinWakeup: false),
            offlineRoot: dir.root.appendingPathComponent("Offline"),
            locksRoot: dir.root.appendingPathComponent("Locks"),
            storageFactory: { _ in throw DriveError.offline },
            signalDomain: { _ in },
            invalidateAuthCache: { did in
                await invalidations.record(did)
            }
        )

        // Domain-scoped authResolved invalidates ONLY the affected personal account
        await runner.handleVerifiedSignal(DriveSignalEntry(
            generation: 1,
            kind: .authResolved,
            scope: .domain(domainA),
            timestamp: Date()
        ))
        // Team domain authResolved invalidates ONLY the owning account
        await runner.handleVerifiedSignal(DriveSignalEntry(
            generation: 2,
            kind: .authResolved,
            scope: .domain(teamDomainB),
            timestamp: Date()
        ))
        // Unknown domain ID must NOT fall back to global invalidation
        await runner.handleVerifiedSignal(DriveSignalEntry(
            generation: 3,
            kind: .authResolved,
            scope: .domain("account-unknown"),
            timestamp: Date()
        ))
        // Explicit global authResolved invalidates all cached accounts
        await runner.handleVerifiedSignal(DriveSignalEntry(
            generation: 4,
            kind: .authResolved,
            scope: .global,
            timestamp: Date()
        ))

        let recorded = await invalidations.snapshot()
        #expect(recorded == [accountA, accountB, nil])

        // Transient failure builds backoff, and unrelated driveDidChange does not disturb it
        _ = await runner.syncAll(force: false)
        _ = await runner.syncAll(force: false)
        let backoffBefore = await runner.nextPollInterval(after: [])
        #expect(backoffBefore > 60)

        await runner.handleVerifiedSignal(DriveSignalEntry(
            generation: 1,
            kind: .driveDidChange,
            scope: .domain(domainA),
            timestamp: Date()
        ))
        let backoffAfter = await runner.nextPollInterval(after: [])
        #expect(backoffAfter == backoffBefore)
    }

    @MainActor
    @Test func browserHydratesAndClearsPersistedCatalogLevelConflictAcrossProcesses() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let accountDID = "did:plc:browserconflict-\(UUID().uuidString.lowercased())"
        let domainID = DriveDomainDescriptor.domainRawID(forAccountDID: accountDID)
        let library = DriveLibrary(root: dir.root, isSample: true)
        let syncStateRoot = dir.root.appendingPathComponent("SyncState", isDirectory: true)
        let locksRoot = dir.root.appendingPathComponent("Locks", isDirectory: true)
        let configStore = DriveSharedConfigStore(root: syncStateRoot)
        let stateStore = DriveDomainStateStore(domainID: domainID, root: syncStateRoot)

        let client = await ATProtoClient(baseURL: try #require(URL(string: "https://example.invalid")))
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: client))
        let credentials = SpaceCredentialManager(client: client, resolver: resolver)
        let account = AccountStore.Account(
            id: accountDID,
            handle: "conflict.test",
            client: client,
            credentials: credentials,
            authMode: .publicOAuth
        )

        let remote = DriveTestSpace().drive()
        _ = try await DriveFiles.text("hello", named: "Report.txt", parent: nil, catalog: DriveCatalog(), storage: remote)
        let replica = library.replica(for: accountDID)
        _ = try await replica.sync(with: remote, owner: accountDID, enable: true)

        // Simulate FileProvider / SyncAgent persisting a catalog-level conflict before the app launches.
        _ = try await replica.setCatalogLevelConflict(true)
        _ = try await stateStore.setConflicts(itemIDs: [], catalogLevel: true)
        try configStore.saveStatus(DriveDomainSyncStatus(
            domainID: domainID,
            accountDID: accountDID,
            displayName: "My Drive - conflict.test",
            state: .conflict,
            lastError: DriveError.offlineConflict.localizedDescription
        ))

        let browser = DriveBrowser(
            storage: remote,
            library: library,
            account: account,
            queue: .inMemory(),
            locksRoot: locksRoot,
            syncStateRoot: syncStateRoot
        )
        await browser.load(synchronize: false)
        #expect(browser.catalogLevelOfflineConflict == true)
        #expect(browser.offlineStatus?.catalogLevelConflict == true)
        #expect(browser.hasOfflineConflicts == true)

        // showOfflineCopy also re-hydrates persisted catalogLevelConflict on a fresh browser instance.
        let freshBrowser = DriveBrowser(
            storage: remote,
            library: library,
            account: account,
            queue: .inMemory(),
            locksRoot: locksRoot,
            syncStateRoot: syncStateRoot
        )
        #expect(freshBrowser.catalogLevelOfflineConflict == false)
        await freshBrowser.showOfflineCopy()
        #expect(freshBrowser.catalogLevelOfflineConflict == true)
        #expect(freshBrowser.offlineStatus?.catalogLevelConflict == true)

        // Resolving via sync(preserve: true) clears replica, browser, stateStore, and shared config status.
        browser.sync(preserve: true)
        let deadline = ContinuousClock.now + .seconds(5)
        while browser.busy != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(browser.problem == nil)
        #expect(browser.catalogLevelOfflineConflict == false)
        #expect(browser.offlineStatus?.catalogLevelConflict == false)
        #expect(browser.hasOfflineConflicts == false)
        #expect(await stateStore.hasCatalogLevelConflict() == false)
        #expect(await stateStore.hasConflict() == false)
        #expect(configStore.loadStatus(for: domainID)?.state == .upToDate)

        // updateExistingStatus does not fabricate a status file for unmounted domains.
        let unmountedDomainID = DriveDomainDescriptor.domainRawID(
            forAccountDID: "did:plc:unmounted-\(UUID().uuidString.lowercased())"
        )
        let missing = try configStore.updateExistingStatus(for: unmountedDomainID) { $0 }
        #expect(missing == nil)
        #expect(configStore.loadStatus(for: unmountedDomainID) == nil)
    }

    private actor CompetingMetadataLockHolder {
        private var fd: Int32 = -1

        func acquire(at url: URL) throws {
            guard fd < 0 else { return }
            try DiskDriveStorage.makePrivateDirectory(url.deletingLastPathComponent())
            let opened = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
            guard opened >= 0 else { throw DriveError.cannotWrite }
            guard flock(opened, LOCK_EX | LOCK_NB) == 0 else {
                close(opened)
                throw DriveError.syncInProgress
            }
            fd = opened
        }

        func release() {
            guard fd >= 0 else { return }
            close(fd)
            fd = -1
        }

        deinit {
            if fd >= 0 {
                close(fd)
            }
        }
    }

    private actor LockAcquiringMismatchStorage: DriveStorage {
        private let backing: any DriveStorage
        private let onLoad: @Sendable () async -> Void

        init(backing: any DriveStorage, onLoad: @escaping @Sendable () async -> Void) {
            self.backing = backing
            self.onLoad = onLoad
        }

        func load() async throws -> DriveCatalog {
            await onLoad()
            return try await backing.load()
        }

        func get(_ block: DriveBlock) async throws -> Data {
            try await backing.get(block)
        }

        func commit(
            _ catalog: DriveCatalog,
            replacing before: DriveCatalog,
            from source: any DriveReadable,
            progress: @escaping DriveProgress
        ) async throws -> DriveCatalog {
            try await backing.commit(catalog, replacing: before, from: source, progress: progress)
        }
    }

    @MainActor
    @Test func browserOfflineConflictPreservesFinderConflictOnLockTimeoutAndConvergesAfterRelease() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let accountDID = "did:plc:lockconflict-\(UUID().uuidString.lowercased())"
        let domainID = DriveDomainDescriptor.domainRawID(forAccountDID: accountDID)
        let library = DriveLibrary(root: dir.root, isSample: true)
        let offlineRoot = dir.root.appendingPathComponent("Offline", isDirectory: true)
        let syncStateRoot = dir.root.appendingPathComponent("SyncState", isDirectory: true)
        let locksRoot = dir.root.appendingPathComponent("Locks", isDirectory: true)
        let configStore = DriveSharedConfigStore(root: syncStateRoot)
        let stateStore = DriveDomainStateStore(domainID: domainID, root: syncStateRoot)

        let client = await ATProtoClient(baseURL: try #require(URL(string: "https://example.invalid")))
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: client))
        let credentials = SpaceCredentialManager(client: client, resolver: resolver)
        let account = AccountStore.Account(
            id: accountDID,
            handle: "lockconflict.test",
            client: client,
            credentials: credentials,
            authMode: .publicOAuth
        )

        // Start with a clear replica synced to serverA, and Finder already showing 1 conflict with pending details.
        let serverA = DriveTestSpace().drive()
        let seeded = try await DriveFiles.text("hello", named: "Shared.txt", parent: nil, catalog: DriveCatalog(), storage: serverA)
        let replica = library.replica(for: accountDID)
        _ = try await replica.sync(with: serverA, owner: accountDID, enable: true)
        #expect(try await replica.snapshot()?.status.catalogLevelConflict == false)

        let conflictRow = DriveDomainTransferItem(
            itemID: seeded.selection.first,
            filename: "Shared.txt",
            relativePath: "Shared.txt",
            direction: .upload,
            byteSize: 5,
            state: .conflict,
            errorMessage: DriveError.offlineConflict.localizedDescription
        )
        _ = try await stateStore.setConflicts(itemIDs: [], catalogLevel: true)
        try configStore.saveStatus(DriveDomainSyncStatus(
            domainID: domainID,
            accountDID: accountDID,
            displayName: "My Drive - lockconflict.test",
            state: .conflict,
            pendingChangesCount: 1,
            lastError: DriveError.offlineConflict.localizedDescription,
            transferItems: [conflictRow]
        ))

        // Diverged remote triggers DriveError.offlineConflict while acquiring the replica metadata lock.
        let divergedServerB = DriveTestSpace().drive()
        let replicaKey = DriveFormat.digest(Data(accountDID.utf8))
        let replicaLockURL = offlineRoot.appendingPathComponent("\(replicaKey).lock")
        let lockHolder = CompetingMetadataLockHolder()
        let mismatchRemote = LockAcquiringMismatchStorage(backing: divergedServerB) {
            try? await lockHolder.acquire(at: replicaLockURL)
        }

        let browser = DriveBrowser(
            storage: mismatchRemote,
            library: library,
            account: account,
            queue: .inMemory(),
            locksRoot: locksRoot,
            syncStateRoot: syncStateRoot
        )
        browser.conflictPersistenceLockTimeout = .milliseconds(150)
        await browser.load(synchronize: false)

        browser.sync()
        let syncDeadline = ContinuousClock.now + .seconds(5)
        while browser.isSyncing && ContinuousClock.now < syncDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        // While the competing writer still holds the replica metadata lock:
        // Finder must NOT clear the conflict or announce upToDate, and pending details must remain intact.
        #expect(browser.catalogLevelOfflineConflict == true)
        #expect(browser.problem?.contains("Could not save offline conflict state") == true)
        #expect(await stateStore.hasCatalogLevelConflict() == true)
        #expect(await stateStore.hasConflict() == true)
        let lockedStatus = try #require(configStore.loadStatus(for: domainID))
        #expect(lockedStatus.state == .conflict)
        #expect(lockedStatus.pendingChangesCount == 1)
        #expect(lockedStatus.transferItems == [conflictRow])

        // Release the competing metadata lock and verify safe retry convergence across reopened stores.
        await lockHolder.release()

        let convergeDeadline = ContinuousClock.now + .seconds(5)
        var converged = false
        while ContinuousClock.now < convergeDeadline {
            let probe = DriveReplica(root: offlineRoot, account: accountDID)
            if (try? await probe.snapshot()?.status.catalogLevelConflict) == true {
                converged = true
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(converged == true)

        let reopenedReplica = DriveReplica(root: offlineRoot, account: accountDID)
        let reopenedStateStore = DriveDomainStateStore(domainID: domainID, root: syncStateRoot)
        let reopenedConfigStore = DriveSharedConfigStore(root: syncStateRoot)

        let convergedSnapshot = try #require(try await reopenedReplica.snapshot())
        #expect(convergedSnapshot.status.catalogLevelConflict == true)
        #expect(convergedSnapshot.status.hasConflicts == true)
        #expect(await reopenedStateStore.hasCatalogLevelConflict() == true)
        #expect(await reopenedStateStore.hasConflict() == true)
        let convergedStatus = try #require(reopenedConfigStore.loadStatus(for: domainID))
        #expect(convergedStatus.state == .conflict)
        #expect(convergedStatus.pendingChangesCount == 1)
        #expect(convergedStatus.transferItems == [conflictRow])
    }

    @Test func nonBrowserOfflineSyncReconcilesConflictFailureAndNoChangeSuccess() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let accountDID = "did:plc:nonbrowser-\(UUID().uuidString.lowercased())"
        let domainID = DriveConflictStateReconciler.domainID(owner: accountDID)
        let offlineRoot = dir.root.appendingPathComponent("Offline", isDirectory: true)
        let syncStateRoot = dir.root.appendingPathComponent("SyncState", isDirectory: true)
        let configStore = DriveSharedConfigStore(root: syncStateRoot)
        let stateStore = DriveDomainStateStore(domainID: domainID, root: syncStateRoot)

        let serverA = DriveTestSpace().drive()
        let seeded = try await DriveFiles.text("baseline", named: "Notes.txt", parent: nil, catalog: DriveCatalog(), storage: serverA)
        let divergedServerB = DriveTestSpace().drive()

        let replica = DriveReplica(root: offlineRoot, account: accountDID)
        _ = try await replica.sync(with: serverA, owner: accountDID, enable: true)
        try configStore.saveStatus(DriveDomainSyncStatus(
            domainID: domainID,
            accountDID: accountDID,
            displayName: "My Drive - nonbrowser.test",
            state: .upToDate
        ))

        actor NotifyCounter {
            var count = 0
            func bump() { count += 1 }
        }
        let notifications = NotifyCounter()

        // 1. Failed non-browser sync on a real mismatch persists conflict in BOTH replica and Finder stores.
        await #expect(throws: DriveError.offlineConflict) {
            _ = try await DriveConflictStateReconciler.performOfflineSync(
                replica: replica,
                remote: divergedServerB,
                owner: accountDID,
                syncStateRoot: syncStateRoot,
                onNotifyChange: { _ in await notifications.bump() }
            )
        }
        #expect(try await replica.snapshot()?.status.catalogLevelConflict == true)
        #expect(await stateStore.hasCatalogLevelConflict() == true)
        #expect(await stateStore.hasConflict() == true)
        #expect(configStore.loadStatus(for: domainID)?.state == .conflict)
        #expect(await notifications.count == 1)

        // Seed pending details in Finder status to verify a successful no-change sync clears them too.
        let conflictRow = DriveDomainTransferItem(
            itemID: seeded.selection.first,
            filename: "Notes.txt",
            relativePath: "Notes.txt",
            direction: .upload,
            byteSize: 8,
            state: .conflict,
            errorMessage: DriveError.offlineConflict.localizedDescription
        )
        _ = try configStore.updateExistingStatus(for: domainID) { existing in
            var updated = existing
            updated.pendingChangesCount = 1
            updated.transferItems = [conflictRow]
            return updated
        }

        // 2. Successful no-change non-browser sync clears BOTH replica and Finder stores with no browser open.
        let synced = try await DriveConflictStateReconciler.performOfflineSync(
            replica: replica,
            remote: serverA,
            owner: accountDID,
            syncStateRoot: syncStateRoot,
            onNotifyChange: { _ in await notifications.bump() }
        )
        #expect(synced.status.catalogLevelConflict == false)
        #expect(synced.status.hasConflicts == false)
        #expect(try await replica.snapshot()?.status.catalogLevelConflict == false)
        #expect(await stateStore.hasCatalogLevelConflict() == false)
        #expect(await stateStore.hasConflict() == false)
        let clearedStatus = try #require(configStore.loadStatus(for: domainID))
        #expect(clearedStatus.state == .upToDate)
        #expect(clearedStatus.pendingChangesCount == 0)
        #expect(clearedStatus.lastError == nil)
        #expect(clearedStatus.transferItems.isEmpty)
        #expect(await notifications.count == 2)

        // 3. Unmounted domain never fabricates a shared config status file on conflict or success.
        let unmountedDID = "did:plc:unmounted-reconciler-\(UUID().uuidString.lowercased())"
        let unmountedDomainID = DriveConflictStateReconciler.domainID(owner: unmountedDID)
        let unmountedReplica = DriveReplica(root: offlineRoot, account: unmountedDID)
        _ = try await unmountedReplica.sync(with: serverA, owner: unmountedDID, enable: true)
        await #expect(throws: DriveError.offlineConflict) {
            _ = try await DriveConflictStateReconciler.performOfflineSync(
                replica: unmountedReplica,
                remote: divergedServerB,
                owner: unmountedDID,
                syncStateRoot: syncStateRoot
            )
        }
        #expect(configStore.loadStatus(for: unmountedDomainID) == nil)
        _ = try await DriveConflictStateReconciler.performOfflineSync(
            replica: unmountedReplica,
            remote: serverA,
            owner: unmountedDID,
            syncStateRoot: syncStateRoot
        )
        #expect(configStore.loadStatus(for: unmountedDomainID) == nil)
    }

    // MARK: - Controller State Machines, Activation Polling, Network & Backoff Tests

    @Test func agentStatusSubtitleDistinguishesUnregisteredAndUnavailableStates() {
        #expect(
            DriveFinderController.agentStatusSubtitle(for: .enabled, backgroundSyncEnabled: true)
                == "Background sync active"
        )
        #expect(
            DriveFinderController.agentStatusSubtitle(for: .requiresApproval, backgroundSyncEnabled: true)
                == "Background helper needs approval"
        )
        #expect(
            DriveFinderController.agentStatusSubtitle(for: .notRegistered, backgroundSyncEnabled: true)
                == "Background helper not registered"
        )
        #expect(
            DriveFinderController.agentStatusSubtitle(for: .notFound, backgroundSyncEnabled: true)
                == "Background helper unavailable"
        )
        #expect(
            DriveFinderController.agentStatusSubtitle(for: .notRegistered, backgroundSyncEnabled: false)
                == "Background sync off"
        )
        #expect(
            DriveFinderController.agentStatusSubtitle(for: .notFound, backgroundSyncEnabled: false)
                == "Background sync off"
        )
    }

    private final class MockBridgeState: @unchecked Sendable {
        private let lock = NSLock()
        var domains: [DriveFinderDomainInfo] = []
        var agentStatus: SMAppService.Status = .notRegistered
        var registerError: Error?
        var removeDomainError: Error?
        var registerCalls = 0
        var listCalls = 0
        var removedDomains: [(rawID: String, removeAll: Bool)] = []
        var reimportedDomains: [String] = []
        var signaledDomains: [(rawID: String, includeRoot: Bool)] = []
        var evictedItems: [(rawID: String, itemID: UUID)] = []
        var visibleURLs: [String: URL] = [:]
        var canOpenScheme = false
        var openURLSucceeds = true
        var openedURLs: [URL] = []
        var activatedFinderURLs: [[URL]] = []

        func withLock<T>(_ body: (MockBridgeState) throws -> T) rethrows -> T {
            lock.lock()
            defer { lock.unlock() }
            return try body(self)
        }

        func makeBridge() -> DriveFinderController.EnvironmentBridge {
            DriveFinderController.EnvironmentBridge(
                listDomains: { [self] in
                    self.withLock { state in
                        state.listCalls += 1
                        return state.domains
                    }
                },
                addDomain: { [self] domain in
                    self.withLock { state in
                        let info = DriveFinderDomainInfo(
                            rawID: domain.identifier.rawValue,
                            displayName: domain.displayName,
                            userEnabled: true
                        )
                        state.domains.removeAll { $0.rawID == info.rawID }
                        state.domains.append(info)
                    }
                },
                removeDomain: { [self] rawID, removeAll in
                    try self.withLock { state in
                        if let error = state.removeDomainError {
                            throw error
                        }
                        state.removedDomains.append((rawID, removeAll))
                        state.domains.removeAll { $0.rawID == rawID }
                    }
                },
                signalWorkingSet: { [self] rawID, includeRoot in
                    self.withLock { state in
                        state.signaledDomains.append((rawID, includeRoot))
                    }
                },
                reimportItems: { [self] rawID in
                    self.withLock { state in
                        state.reimportedDomains.append(rawID)
                    }
                },
                evictItem: { [self] rawID, itemID in
                    self.withLock { state in
                        state.evictedItems.append((rawID, itemID))
                    }
                },
                userVisibleURL: { [self] rawID, itemID in
                    self.withLock { state in
                        guard let base = state.visibleURLs[rawID] else { return nil }
                        if let itemID {
                            return base.appendingPathComponent(itemID.uuidString.lowercased())
                        }
                        return base
                    }
                },
                signalErrorResolved: { _, _ in },
                agentStatus: { [self] _ in
                    self.withLock { $0.agentStatus }
                },
                registerAgent: { [self] _ in
                    try self.withLock { state in
                        state.registerCalls += 1
                        if let error = state.registerError {
                            throw error
                        }
                        state.agentStatus = .enabled
                        return .enabled
                    }
                },
                unregisterAgent: { [self] _ in
                    self.withLock { state in
                        state.agentStatus = .notRegistered
                        return .notRegistered
                    }
                },
                canOpenURL: { [self] _ in
                    self.withLock { $0.canOpenScheme }
                },
                openURL: { [self] url in
                    self.withLock { state in
                        state.openedURLs.append(url)
                        return state.openURLSucceeds
                    }
                },
                activateFinderSelecting: { [self] urls in
                    self.withLock { state in
                        state.activatedFinderURLs.append(urls)
                    }
                },
                openLoginItemsSettings: {}
            )
        }
    }

    @Test @MainActor func finderControllerApprovalPollingTransitionsAutomaticallyAndSurfacesHelperRegistration() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let stateRoot = dir.root.appendingPathComponent("SyncState", isDirectory: true)
        let configStore = DriveSharedConfigStore(root: stateRoot)
        let ledger = DriveSignalLedger(root: stateRoot, useDarwinWakeup: false)
        let domainID = DriveDomainDescriptor.domainRawID(forAccountDID: owner)
        let cloudURL = dir.root.appendingPathComponent("CloudStorage/ATProtoDrive-owner", isDirectory: true)

        try await configStore.saveConfig(DriveFinderConfig(
            enabledAccountDIDs: [owner],
            accountHandles: [owner: "owner.test"],
            localDriveEnabled: false,
            backgroundSyncEnabled: true,
            showMenuBarExtra: true,
            syncPaused: false,
            pollIntervalSeconds: 60
        ))

        let mock = MockBridgeState()
        mock.withLock { state in
            state.domains = [
                DriveFinderDomainInfo(rawID: domainID, displayName: "My Drive - owner.test", userEnabled: false)
            ]
            state.agentStatus = .requiresApproval
            state.visibleURLs[domainID] = cloudURL
        }

        let library = DriveLibrary(root: dir.root.appendingPathComponent("Library", isDirectory: true))
        let controller = DriveFinderController(
            library: library,
            configStore: configStore,
            signalLedger: ledger,
            isDisabled: false,
            bridge: mock.makeBridge()
        )

        await controller.refresh()
        #expect(controller.hasDisabledMountedDomains == true)
        #expect(controller.needsLoginItemsApproval == true)
        #expect(controller.needsApprovalAttention == true)
        #expect(controller.menuBarBadgeState == .needsApproval)
        #expect(controller.menuBarSystemImage == "exclamationmark.triangle")
        #expect(controller.domainRootURLs[domainID] == nil)

        // Flip system approval asynchronously after a brief delay while polling runs.
        let flipTask = Task {
            try? await Task.sleep(for: .milliseconds(35))
            mock.withLock { state in
                state.domains = [
                    DriveFinderDomainInfo(rawID: domainID, displayName: "My Drive - owner.test", userEnabled: true)
                ]
                state.agentStatus = .enabled
            }
        }
        await controller.pollForApprovalWhilePending(maxIterations: 20, interval: .milliseconds(15))
        await flipTask.value

        #expect(controller.needsApprovalAttention == false)
        #expect(controller.hasDisabledMountedDomains == false)
        #expect(controller.needsLoginItemsApproval == false)
        #expect(controller.isPollingForApproval == false)
        #expect(controller.menuBarBadgeState == .upToDate)
        #expect(controller.menuBarSystemImage == "checkmark.icloud")
        #expect(controller.domainRootURLs[domainID] == cloudURL)
        #expect(mock.withLock { $0.listCalls } < 20)

        // Helper registration error surfacing + retry recovery
        mock.withLock { state in
            state.agentStatus = .notRegistered
            state.registerError = NSError(domain: "TestSMAppService", code: 1, userInfo: [NSLocalizedDescriptionKey: "Denied"])
        }
        await controller.refresh()
        #expect(controller.needsHelperRegistration == true)
        await controller.retryRegisterBackgroundAgent()
        #expect(controller.lastError?.contains("Denied") == true)

        mock.withLock { $0.registerError = nil }
        await controller.retryRegisterBackgroundAgent()
        #expect(controller.agentStatus == .enabled)
        #expect(controller.lastError == nil)
    }

    @Test @MainActor func openInFinderReportsWhenFinderRefusesTheFolder() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let domainID = DriveDomainDescriptor.domainRawID(forAccountDID: owner)
        let folder = dir.root.appendingPathComponent("CloudStorage/ATProtoDrive-owner", isDirectory: true)
        let mock = MockBridgeState()
        mock.withLock { state in
            state.visibleURLs[domainID] = folder
            state.openURLSucceeds = false
        }
        let stateRoot = dir.root.appendingPathComponent("SyncState", isDirectory: true)
        let controller = DriveFinderController(
            library: DriveLibrary(root: dir.root.appendingPathComponent("Library", isDirectory: true)),
            configStore: DriveSharedConfigStore(root: stateRoot),
            signalLedger: DriveSignalLedger(root: stateRoot, useDarwinWakeup: false),
            isDisabled: false,
            bridge: mock.makeBridge()
        )

        await controller.openInFinder(domainID: domainID)
        #expect(controller.lastError == "Could not open this drive in Finder.")

        mock.withLock { $0.openURLSucceeds = true }
        await controller.openInFinder(domainID: domainID)
        #expect(controller.lastError == nil)
        #expect(mock.withLock { $0.openedURLs } == [folder, folder])
    }

    @Test @MainActor func finderControllerPauseResumeUpdatesPersonalAndTeamDrivesAndMenuBarBadgeStates() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let stateRoot = dir.root.appendingPathComponent("SyncState", isDirectory: true)
        let configStore = DriveSharedConfigStore(root: stateRoot)
        let ledger = DriveSignalLedger(root: stateRoot, useDarwinWakeup: false)
        let teamURI = "at://\(owner)/blue.catbird.space.drive/team-alpha"
        let accountDomainID = DriveDomainDescriptor.domainRawID(forAccountDID: owner)
        let teamDomainID = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: teamURI)

        let mock = MockBridgeState()
        let library = DriveLibrary(root: dir.root.appendingPathComponent("Library", isDirectory: true))
        let controller = DriveFinderController(
            library: library,
            configStore: configStore,
            signalLedger: ledger,
            isDisabled: false,
            bridge: mock.makeBridge()
        )

        // Unmounted state
        await controller.refresh()
        #expect(controller.menuBarBadgeState == .unmounted)
        #expect(controller.menuBarSystemImage == "icloud")

        // Enable personal account + team drive
        try await configStore.saveConfig(DriveFinderConfig(
            enabledAccountDIDs: [owner],
            accountHandles: [owner: "owner.test"],
            enabledTeamDrives: [
                DrivePersistedTeamDriveRecord(
                    spaceURI: teamURI,
                    groupDID: "did:plc:teamgroup1234567890",
                    accountDID: owner,
                    displayName: "Design Team"
                )
            ],
            localDriveEnabled: false,
            backgroundSyncEnabled: true,
            showMenuBarExtra: true,
            syncPaused: false,
            pollIntervalSeconds: 60
        ))
        try configStore.saveStatus(DriveDomainSyncStatus(
            domainID: accountDomainID,
            accountDID: owner,
            displayName: "My Drive - owner.test",
            state: .upToDate,
            pendingChangesCount: 0
        ))
        try configStore.saveStatus(DriveDomainSyncStatus(
            domainID: teamDomainID,
            accountDID: owner,
            displayName: "Team Drive - Design Team",
            state: .pendingUpload,
            pendingChangesCount: 2
        ))
        mock.withLock { state in
            state.agentStatus = .enabled
            state.domains = [
                DriveFinderDomainInfo(rawID: accountDomainID, displayName: "My Drive - owner.test", userEnabled: true),
                DriveFinderDomainInfo(rawID: teamDomainID, displayName: "Team Drive - Design Team", userEnabled: true),
            ]
        }

        await controller.refresh()
        #expect(controller.menuBarBadgeState == .pendingUpload)
        #expect(controller.totalPendingCount == 2)

        // Global pause updates BOTH account and team drive statuses
        await controller.setSyncPaused(true)
        #expect(controller.statuses[accountDomainID]?.state == .paused)
        #expect(controller.statuses[teamDomainID]?.state == .paused)
        #expect(controller.menuBarBadgeState == .paused)

        // Global resume restores account to upToDate and team drive (with pending=2) to pendingUpload
        await controller.setSyncPaused(false)
        #expect(controller.statuses[accountDomainID]?.state == .upToDate)
        #expect(controller.statuses[teamDomainID]?.state == .pendingUpload)

        // Per-account pause updates BOTH personal account and its owned team drives
        await controller.setAccountSyncPaused(true, did: owner)
        #expect(controller.statuses[accountDomainID]?.state == .paused)
        #expect(controller.statuses[teamDomainID]?.state == .paused)

        await controller.setAccountSyncPaused(false, did: owner)
        #expect(controller.statuses[accountDomainID]?.state == .upToDate)
        #expect(controller.statuses[teamDomainID]?.state == .pendingUpload)

        // Priority checks: conflict / vaultLocked / authRequired / error override needsApproval
        mock.withLock { $0.agentStatus = .requiresApproval }
        try configStore.saveStatus(DriveDomainSyncStatus(
            domainID: accountDomainID,
            accountDID: owner,
            displayName: "My Drive - owner.test",
            state: .conflict,
            pendingChangesCount: 1
        ))
        await controller.refresh()
        #expect(controller.menuBarBadgeState == .conflict)

        try configStore.saveStatus(DriveDomainSyncStatus(
            domainID: accountDomainID,
            accountDID: owner,
            displayName: "My Drive - owner.test",
            state: .vaultLocked
        ))
        await controller.refresh()
        #expect(controller.menuBarBadgeState == .vaultLocked)
        #expect(controller.menuBarSystemImage == "lock.icloud")

        try configStore.saveStatus(DriveDomainSyncStatus(
            domainID: accountDomainID,
            accountDID: owner,
            displayName: "My Drive - owner.test",
            state: .authRequired
        ))
        await controller.refresh()
        #expect(controller.menuBarBadgeState == .authRequired)
    }

    @Test @MainActor func finderControllerStaleCleanupReindexDeepLinksAndEviction() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let stateRoot = dir.root.appendingPathComponent("SyncState", isDirectory: true)
        let configStore = DriveSharedConfigStore(root: stateRoot)
        let ledger = DriveSignalLedger(root: stateRoot, useDarwinWakeup: false)
        let activeDomainID = DriveDomainDescriptor.domainRawID(forAccountDID: owner)
        let staleDomainID = "account-deadbeef000000000000000000000000"
        let cloudURL = dir.root.appendingPathComponent("CloudStorage/ATProtoDrive-owner", isDirectory: true)

        try await configStore.saveConfig(DriveFinderConfig(
            enabledAccountDIDs: [owner],
            accountHandles: [owner: "owner.test"],
            localDriveEnabled: false,
            backgroundSyncEnabled: true,
            showMenuBarExtra: true,
            syncPaused: false,
            pollIntervalSeconds: 60
        ))
        try configStore.saveStatus(DriveDomainSyncStatus(
            domainID: staleDomainID,
            accountDID: "did:plc:stale",
            displayName: "Stale Drive",
            state: .error
        ))

        let mock = MockBridgeState()
        mock.withLock { state in
            state.agentStatus = .enabled
            state.domains = [
                DriveFinderDomainInfo(rawID: activeDomainID, displayName: "My Drive - owner.test", userEnabled: true),
                DriveFinderDomainInfo(rawID: staleDomainID, displayName: "Stale Drive", userEnabled: false),
            ]
            state.visibleURLs[activeDomainID] = cloudURL
        }

        let libraryRoot = dir.root.appendingPathComponent("Library", isDirectory: true)
        let library = DriveLibrary(root: libraryRoot)
        let controller = DriveFinderController(
            library: library,
            configStore: configStore,
            signalLedger: ledger,
            isDisabled: false,
            bridge: mock.makeBridge()
        )

        await controller.refresh()
        #expect(controller.staleDomainIDs == [staleDomainID])
        // A stale/orphaned disabled domain must not trigger active approval polling.
        #expect(controller.hasDisabledMountedDomains == false)
        #expect(controller.needsApprovalAttention == false)

        // Clean up stale domain removes orphaned domain + status file
        let removedCount = await controller.cleanupStaleDomains()
        #expect(removedCount == 1)
        #expect(controller.staleDomainIDs.isEmpty)
        #expect(configStore.loadStatus(for: staleDomainID) == nil)
        #expect(mock.withLock { $0.removedDomains.map(\.rawID) } == [staleDomainID])

        // Deep-link URL formatting + safe openAppDeepLink gating
        let conflictURL = try #require(DriveFinderController.deepLinkURL(
            action: "conflicts",
            domainID: activeDomainID,
            accountDID: owner
        ))
        #expect(conflictURL.scheme == "atprotodrive")
        #expect(conflictURL.host == "conflicts")
        #expect(conflictURL.absoluteString.contains("domain=\(activeDomainID)"))
        #expect(conflictURL.absoluteString.contains("account=\(owner)"))

        let settingsURL = try #require(DriveFinderController.deepLinkURL(action: "settings", path: "finder"))
        #expect(settingsURL.absoluteString == "atprotodrive://settings/finder")

        let reconnectURL = try #require(DriveFinderController.deepLinkURL(action: "reconnect", accountDID: owner))
        #expect(reconnectURL.absoluteString == "atprotodrive://reconnect?account=\(owner)")

        // When scheme is unregistered, openAppDeepLink returns false without invoking NSWorkspace.open
        #expect(controller.openAppDeepLink(conflictURL) == false)
        #expect(mock.withLock { $0.openedURLs.isEmpty })
        mock.withLock { $0.canOpenScheme = true }
        #expect(controller.openAppDeepLink(conflictURL) == true)
        #expect(mock.withLock { $0.openedURLs } == [conflictURL])

        // userVisibleURL & revealItemInFinderIfMounted
        let itemUUID = UUID()
        let resolvedRoot = await controller.userVisibleURL(accountID: owner)
        #expect(resolvedRoot == cloudURL)
        let revealed = await controller.revealItemInFinderIfMounted(domainID: activeDomainID, itemID: itemUUID)
        #expect(revealed == true)
        #expect(mock.withLock { $0.activatedFinderURLs.last } == [cloudURL.appendingPathComponent(itemUUID.uuidString.lowercased())])

        // Re-index signals reimport + workingSet + rootContainer
        await controller.reindexDomain(domainID: activeDomainID)
        #expect(mock.withLock { $0.reimportedDomains } == [activeDomainID])
        #expect(mock.withLock { $0.signaledDomains.contains { $0.rawID == activeDomainID && $0.includeRoot } })

        // Evict downloaded copies refuses legacy pre-v3 replicas without calling bridge.evictItem
        let legacyAccount = "did:plc:legacy0000000000000000000"
        let legacyDomainID = DriveDomainDescriptor.domainRawID(forAccountDID: legacyAccount)
        let legacyServer = DriveTestSpace().drive()
        _ = try await DriveFiles.text("legacy body", named: "legacy.txt", parent: nil, catalog: DriveCatalog(), storage: legacyServer)
        let legacyReplica = library.replica(for: legacyAccount)
        _ = try await legacyReplica.sync(with: legacyServer, owner: legacyAccount, enable: true, downloadAllBlocks: true)
        mock.withLock { state in
            state.domains.append(DriveFinderDomainInfo(rawID: legacyDomainID, displayName: "Legacy", userEnabled: true))
        }
        await controller.refresh()
        let legacyEviction = await controller.evictDownloadedCopies(accountID: legacyAccount)
        #expect(legacyEviction == DriveEvictionResult(evictedItemCount: 0, reclaimedBytes: 0, skippedPendingCount: 0))
        #expect(mock.withLock { $0.evictedItems.isEmpty })

        // Evict downloaded copies on v3 replica skips pending edits and gates bridge.evictItem on userEnabled
        let v3Host = DriveV3FakeHost()
        let v3Storage = try DriveV3Desk(v3Host, in: dir.root).storage()
        _ = try await v3Storage.create(recoveryCode: DriveSpaceCipher.generateRecoveryCode())
        let syncedImport = try await DriveFiles.text(
            "synced body",
            named: "synced.txt",
            parent: nil,
            catalog: try await v3Storage.load(),
            storage: v3Storage
        )
        let syncedID = try #require(syncedImport.selection.first)
        let replica = library.replica(for: owner)
        _ = try await replica.sync(with: v3Storage, owner: owner, enable: true, downloadAllBlocks: true)
        let snap = try #require(try await replica.snapshot())
        let pendingEdit = try await DriveFiles.text("unsynced draft", named: "draft.txt", parent: nil, catalog: snap.catalog, storage: replica)
        let pendingID = try #require(pendingEdit.selection.first)

        let footprint = await controller.cachedFootprintBytes(forAccountID: owner)
        #expect(footprint > 0)

        // When domain is registered but NOT userEnabled, bridge.evictItem is skipped
        mock.withLock { state in
            state.domains = [
                DriveFinderDomainInfo(rawID: activeDomainID, displayName: "My Drive - owner.test", userEnabled: false)
            ]
        }
        await controller.refresh()
        _ = await controller.evictDownloadedCopies(accountID: owner)
        #expect(mock.withLock { $0.evictedItems.isEmpty })

        // Mark domain userEnabled and verify bridge.evictItem runs for synced item while skipping pending edit
        mock.withLock { state in
            state.domains = [
                DriveFinderDomainInfo(rawID: activeDomainID, displayName: "My Drive - owner.test", userEnabled: true)
            ]
        }
        await controller.refresh()
        let eviction = await controller.evictDownloadedCopies(accountID: owner)
        #expect(eviction.evictedItemCount == 1)
        #expect(eviction.skippedPendingCount == 1)
        let evictedIDs = mock.withLock { $0.evictedItems.map(\.itemID) }
        #expect(evictedIDs == [syncedID])
        #expect(!evictedIDs.contains(pendingID))
    }

    @MainActor @Test func evictDownloadedCopiesSkipsExplicitlyPinnedFilesAndPinnedFolderDescendants() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let stateRoot = dir.root.appendingPathComponent("SyncState", isDirectory: true)
        let configStore = DriveSharedConfigStore(root: stateRoot)
        let ledger = DriveSignalLedger(root: stateRoot, useDarwinWakeup: false)
        let domainID = DriveDomainDescriptor.domainRawID(forAccountDID: owner)

        let v3Host = DriveV3FakeHost()
        let v3Storage = try DriveV3Desk(v3Host, in: dir.root).storage()
        _ = try await v3Storage.create(recoveryCode: DriveSpaceCipher.generateRecoveryCode())

        let initialCatalog = try await v3Storage.load()
        var draft = initialCatalog
        let pinnedFolderID = try draft.createFolder(named: "PinnedFolder", parent: nil)
        _ = try await v3Storage.save(draft, replacing: initialCatalog)

        let pinnedFileImport = try await DriveFiles.text(
            "explicitly pinned file",
            named: "PinnedDoc.txt",
            parent: nil,
            catalog: try await v3Storage.load(),
            storage: v3Storage
        )
        let pinnedFileID = try #require(pinnedFileImport.selection.first)

        let folderChildImport = try await DriveFiles.text(
            "file inside pinned folder",
            named: "ChildInPinnedFolder.txt",
            parent: pinnedFolderID,
            catalog: try await v3Storage.load(),
            storage: v3Storage
        )
        let folderChildID = try #require(folderChildImport.selection.first)

        let unpinnedFileImport = try await DriveFiles.text(
            "unpinned cached file",
            named: "TempCache.txt",
            parent: nil,
            catalog: try await v3Storage.load(),
            storage: v3Storage
        )
        let unpinnedFileID = try #require(unpinnedFileImport.selection.first)

        let library = DriveLibrary(root: dir.root.appendingPathComponent("Library", isDirectory: true))
        let replica = library.replica(for: owner)
        _ = try await replica.sync(with: v3Storage, owner: owner, enable: true, downloadAllBlocks: true)

        let stateStore = DriveDomainStateStore(domainID: domainID, root: stateRoot)
        _ = try await stateStore.setPinned([pinnedFileID, pinnedFolderID], pinned: true)

        let mock = MockBridgeState()
        mock.withLock { state in
            state.domains = [
                DriveFinderDomainInfo(rawID: domainID, displayName: "My Drive - owner.test", userEnabled: true)
            ]
        }
        let controller = DriveFinderController(
            library: library,
            configStore: configStore,
            signalLedger: ledger,
            isDisabled: false,
            bridge: mock.makeBridge()
        )
        await controller.refresh()

        let result = await controller.evictDownloadedCopies(accountID: owner)
        #expect(result.evictedItemCount == 1)
        #expect(result.skippedPendingCount == 0)
        #expect(result.skippedPinnedCount == 2)

        let evictedIDs = mock.withLock { $0.evictedItems.map(\.itemID) }
        #expect(evictedIDs == [unpinnedFileID])
        #expect(!evictedIDs.contains(pinnedFileID))
        #expect(!evictedIDs.contains(folderChildID))

        // Pin records remain intact after bulk eviction.
        let remainingPins = await stateStore.pinnedItemIDs()
        #expect(remainingPins == [pinnedFileID, pinnedFolderID])
    }

    @Test func backgroundSyncRunnerNetworkGatingLowPowerModeWakeAndMissingAccountAuth() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let server = DriveTestSpace().drive()
        _ = try await DriveFiles.text("initial", named: "hello.txt", parent: nil, catalog: DriveCatalog(), storage: server)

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

        actor FactoryCalls {
            var count = 0
            func bump() { count += 1 }
        }
        let factoryCalls = FactoryCalls()
        let invalidations = RecordedInvalidations()

        let runner = DriveBackgroundSyncRunner(
            configStore: configStore,
            signalLedger: DriveSignalLedger(root: stateRoot, useDarwinWakeup: false),
            offlineRoot: offlineRoot,
            locksRoot: locksRoot,
            initialLowPowerMode: false,
            storageFactory: { _ in
                await factoryCalls.bump()
                return server
            },
            signalDomain: { _ in },
            invalidateAuthCache: { did in
                await invalidations.record(did)
            }
        )

        // Initial online sync populates replica
        let initialStatuses = await runner.syncAll(force: false)
        #expect(initialStatuses.map(\.state) == [.upToDate])
        let callsAfterInitial = await factoryCalls.count

        // Going offline skips remote calls, preserves calm poll interval, and reflects clean vs pending state
        await runner.updateNetworkConditions(.offline)
        let offlineClean = await runner.syncAll(force: false)
        #expect(offlineClean.map(\.state) == [.offline])
        #expect(await factoryCalls.count == callsAfterInitial)
        #expect(await runner.consecutiveFailures == 0)
        #expect(await runner.nextPollInterval(after: offlineClean) >= DriveBackgroundSyncRunner.offlineIdlePollIntervalSeconds)

        // Local edit while offline surfaces .pendingUpload with pending count 1 without hitting network
        let replica = DriveReplica(root: offlineRoot, account: owner)
        let snap = try #require(try await replica.snapshot())
        _ = try await DriveFiles.text("offline draft", named: "offline.txt", parent: nil, catalog: snap.catalog, storage: replica)

        let offlinePending = await runner.syncAll(force: false)
        #expect(offlinePending.map(\.state) == [.pendingUpload])
        #expect(offlinePending.first?.pendingChangesCount == 1)
        #expect(await factoryCalls.count == callsAfterInitial)

        // Restoring connectivity arms wakeup and syncs pending edit
        await runner.updateNetworkConditions(.satisfied)
        #expect(await runner.hasPendingWakeup() == true)
        let recovered = await runner.syncAll(force: false)
        #expect(recovered.map(\.state) == [.upToDate])
        #expect(recovered.first?.pendingChangesCount == 0)

        // Constrained (Low Data Mode) and Low Power Mode stretch idle polling, stay responsive for pending uploads,
        // and repeat constrained NWPath updates must NOT trigger a wakeup storm.
        await runner.waitForNextCycle(interval: 0)
        #expect(await runner.hasPendingWakeup() == false)
        await runner.updateNetworkConditions(DriveNetworkConditions(isSatisfied: true, isConstrained: true, isExpensive: true))
        #expect(await runner.hasPendingWakeup() == false)
        await runner.updateNetworkConditions(DriveNetworkConditions(isSatisfied: true, isConstrained: true, isExpensive: false))
        #expect(await runner.hasPendingWakeup() == false)
        #expect(await runner.nextPollInterval(after: recovered) >= 300)
        let syntheticPending = [DriveDomainSyncStatus(domainID: "d", accountDID: owner, displayName: "D", state: .pendingUpload, pendingChangesCount: 1)]
        #expect(await runner.nextPollInterval(after: syntheticPending) == 60)

        // Leaving Low Data Mode (constrained -> unconstrained) arms a wakeup
        await runner.updateNetworkConditions(.satisfied)
        #expect(await runner.hasPendingWakeup() == true)
        await runner.waitForNextCycle(interval: 0)
        await runner.updateLowPowerMode(true)
        #expect(await runner.nextPollInterval(after: recovered) >= 300)
        #expect(await runner.nextPollInterval(after: syntheticPending) == 60)
        await runner.updateLowPowerMode(false)
        #expect(await runner.nextPollInterval(after: recovered) == 60)

        // Sleep suspends non-forced sync; wake clears sleep and arms immediate wakeup
        await runner.handleWillSleep()
        let callsBeforeSleep = await factoryCalls.count
        _ = await runner.syncAll(force: false)
        #expect(await factoryCalls.count == callsBeforeSleep)
        await runner.handleDidWake(settleDelay: .zero)
        #expect(await runner.isSystemAsleep == false)
        #expect(await runner.hasPendingWakeup() == true)

        // Enabled DID missing from accounts.json reports .authRequired without triggering transient failure backoff
        let missingDID = "did:plc:missingaccount0000000000"
        _ = try await configStore.updateConfig { cfg in
            cfg.enabledAccountDIDs = [missingDID]
            cfg.accountHandles[missingDID] = "gone.test"
        }
        let missingStatuses = await runner.syncAll(force: false)
        #expect(missingStatuses.count == 1)
        #expect(missingStatuses[0].state == .authRequired)
        #expect(await runner.consecutiveFailures == 0)
        #expect(await invalidations.snapshot().contains(missingDID))
    }

    @Test func backgroundSyncRunnerWaitForNextCyclePreventsLostWakeupsAndCancellationHangs() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let stateRoot = dir.root.appendingPathComponent("SyncState")
        let configStore = DriveSharedConfigStore(root: stateRoot)
        let runner = DriveBackgroundSyncRunner(
            configStore: configStore,
            signalLedger: DriveSignalLedger(root: stateRoot, useDarwinWakeup: false),
            offlineRoot: dir.root.appendingPathComponent("Offline"),
            locksRoot: dir.root.appendingPathComponent("Locks"),
            initialLowPowerMode: false,
            storageFactory: { _ in throw DriveError.offline },
            signalDomain: { _ in }
        )

        // 1. Pre-armed wakeup before waitForNextCycle returns immediately (no lost wakeup)
        await runner.triggerWakeup()
        let start1 = ContinuousClock.now
        await runner.waitForNextCycle(interval: 60)
        #expect(ContinuousClock.now - start1 < .seconds(15))

        // 2. Mid-wait wakeup resumes promptly
        let start2 = ContinuousClock.now
        let waitTask = Task {
            await runner.waitForNextCycle(interval: 60)
        }
        try await Task.sleep(for: .milliseconds(25))
        await runner.triggerWakeup()
        await waitTask.value
        #expect(ContinuousClock.now - start2 < .seconds(15))

        // 3. Cancelling waitForNextCycle exits immediately without hanging
        let start3 = ContinuousClock.now
        let cancelTask = Task {
            await runner.waitForNextCycle(interval: 60)
        }
        try await Task.sleep(for: .milliseconds(25))
        cancelTask.cancel()
        await cancelTask.value
        #expect(ContinuousClock.now - start3 < .seconds(15))

        // 4. Rapid race stress test between short timers and concurrent wakeups
        let start4 = ContinuousClock.now
        for _ in 0..<40 {
            let racer = Task {
                await runner.waitForNextCycle(interval: 0.002)
            }
            Task {
                await runner.triggerWakeup()
            }
            await racer.value
        }
        #expect(ContinuousClock.now - start4 < .seconds(20))
    }

    @Test func backgroundSyncRunnerDriveDidChangeWakesForPendingEditsAndDiagnosticReportFormatsCleanly() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let server = DriveTestSpace().drive()
        _ = try await DriveFiles.text("base", named: "base.txt", parent: nil, catalog: DriveCatalog(), storage: server)

        let offlineRoot = dir.root.appendingPathComponent("Offline")
        let stateRoot = dir.root.appendingPathComponent("SyncState")
        let locksRoot = dir.root.appendingPathComponent("Locks")
        let configStore = DriveSharedConfigStore(root: stateRoot)
        let domainID = DriveDomainDescriptor.domainRawID(forAccountDID: owner)
        let teamURI = "at://\(owner)/blue.catbird.space.drive/team-diag"

        try await configStore.saveAccounts([
            DrivePersistedAccountRecord(id: owner, handle: "owner.test", authMode: "publicOAuth")
        ])
        try await configStore.saveConfig(DriveFinderConfig(
            enabledAccountDIDs: [owner],
            accountHandles: [owner: "owner.test"],
            enabledTeamDrives: [
                DrivePersistedTeamDriveRecord(
                    spaceURI: teamURI,
                    groupDID: "did:plc:teamdiag000000000000",
                    accountDID: owner,
                    displayName: "Diag Team"
                )
            ],
            localDriveEnabled: true,
            backgroundSyncEnabled: true,
            showMenuBarExtra: true,
            syncPaused: false,
            pollIntervalSeconds: 60
        ))

        let replica = DriveReplica(root: offlineRoot, account: owner)
        _ = try await replica.sync(with: server, owner: owner, enable: true)

        let runner = DriveBackgroundSyncRunner(
            configStore: configStore,
            signalLedger: DriveSignalLedger(root: stateRoot, useDarwinWakeup: false),
            offlineRoot: offlineRoot,
            locksRoot: locksRoot,
            initialLowPowerMode: false,
            storageFactory: { _ in server },
            signalDomain: { _ in }
        )

        // Clean replica: external driveDidChange does NOT spuriously wake the daemon
        await runner.handleVerifiedSignal(DriveSignalEntry(
            generation: 10,
            kind: .driveDidChange,
            scope: .domain(domainID),
            timestamp: Date()
        ))
        #expect(await runner.hasPendingWakeup() == false)

        // After a local edit, external driveDidChange wakes the daemon promptly
        let snap = try #require(try await replica.snapshot())
        _ = try await DriveFiles.text("edited in finder", named: "finder.txt", parent: nil, catalog: snap.catalog, storage: replica)
        await runner.handleVerifiedSignal(DriveSignalEntry(
            generation: 11,
            kind: .driveDidChange,
            scope: .domain(domainID),
            timestamp: Date()
        ))
        #expect(await runner.hasPendingWakeup() == true)

        // Diagnostic report covers local, account, and team drives and round-trips cleanly via JSON
        try configStore.saveStatus(DriveDomainSyncStatus(
            domainID: domainID,
            accountDID: owner,
            displayName: "My Drive - owner.test",
            state: .pendingUpload,
            pendingChangesCount: 1,
            remoteRevision: 1,
            localGeneration: 2
        ))
        let report = DriveBackgroundSyncRunner.diagnosticReport(configStore: configStore)
        #expect(report.localDriveEnabled == true)
        #expect(report.configuredAccountCount == 1)
        #expect(report.configuredTeamDriveCount == 1)
        #expect(report.domains.map(\.kind) == ["local", "account", "team"])
        #expect(report.domains[1].state == .pendingUpload)
        #expect(report.domains[1].pendingChangesCount == 1)

        let text = report.formattedText()
        #expect(text.contains("ATProtoDrive Background Sync Status"))
        #expect(text.contains("On My Mac"))
        #expect(text.contains("My Drive - owner.test"))
        #expect(text.contains("Team Drive - Diag Team"))

        let jsonString = try report.formattedJSON()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(DriveSyncDiagnosticReport.self, from: Data(jsonString.utf8))
        #expect(decoded.domains.count == 3)
        #expect(decoded.pollIntervalSeconds == 60)
    }

    @Test @MainActor func menuBarAndFinderPopoverRenderCleanlyAndCapturePreviewsWhenRequested() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let stateRoot = dir.root.appendingPathComponent("SyncState", isDirectory: true)
        let configStore = DriveSharedConfigStore(root: stateRoot)
        let ledger = DriveSignalLedger(root: stateRoot, useDarwinWakeup: false)
        let aliceDID = "did:plc:alicepreview000000000000"
        let bobDID = "did:plc:bobpreview00000000000000"
        let teamURI = "at://\(aliceDID)/blue.catbird.space.drive/design-team"
        let localID = DriveDomainDescriptor.localDomainRawID
        let aliceDomainID = DriveDomainDescriptor.domainRawID(forAccountDID: aliceDID)
        let bobDomainID = DriveDomainDescriptor.domainRawID(forAccountDID: bobDID)
        let teamDomainID = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: teamURI)

        try await configStore.saveConfig(DriveFinderConfig(
            enabledAccountDIDs: [aliceDID, bobDID],
            accountHandles: [aliceDID: "alice.bsky.social", bobDID: "bob.catbird.blue"],
            enabledTeamDrives: [
                DrivePersistedTeamDriveRecord(
                    spaceURI: teamURI,
                    groupDID: "did:plc:designgroup00000000000",
                    accountDID: aliceDID,
                    displayName: "Design Systems"
                )
            ],
            localDriveEnabled: true,
            backgroundSyncEnabled: true,
            showMenuBarExtra: true,
            syncPaused: false,
            pollIntervalSeconds: 60
        ))

        let now = Date()
        try configStore.saveStatus(DriveDomainSyncStatus(
            domainID: aliceDomainID,
            accountDID: aliceDID,
            displayName: "My Drive - alice.bsky.social",
            state: .syncing,
            lastCheckedAt: now,
            lastSyncedAt: now.addingTimeInterval(-180),
            pendingChangesCount: 2,
            remoteRevision: 14,
            localGeneration: 15,
            transferItems: [
                DriveDomainTransferItem(
                    itemID: UUID(),
                    filename: "Q4-Roadmap-Deck.pdf",
                    relativePath: "Planning/Q4-Roadmap-Deck.pdf",
                    direction: .upload,
                    byteSize: 4_320_000,
                    state: .transferring,
                    updatedAt: now
                ),
                DriveDomainTransferItem(
                    itemID: UUID(),
                    filename: "Brand-Tokens.json",
                    relativePath: "Design/Brand-Tokens.json",
                    direction: .upload,
                    byteSize: 18_432,
                    state: .synced,
                    updatedAt: now.addingTimeInterval(-45)
                ),
            ]
        ))
        try configStore.saveStatus(DriveDomainSyncStatus(
            domainID: bobDomainID,
            accountDID: bobDID,
            displayName: "My Drive - bob.catbird.blue",
            state: .conflict,
            lastCheckedAt: now,
            lastSyncedAt: now.addingTimeInterval(-900),
            pendingChangesCount: 1,
            remoteRevision: 8,
            localGeneration: 9,
            lastError: DriveError.offlineConflict.localizedDescription
        ))
        try configStore.saveStatus(DriveDomainSyncStatus(
            domainID: teamDomainID,
            accountDID: aliceDID,
            displayName: "Team Drive - Design Systems",
            state: .upToDate,
            lastCheckedAt: now,
            lastSyncedAt: now.addingTimeInterval(-120),
            pendingChangesCount: 0,
            remoteRevision: 22,
            localGeneration: 22
        ))

        let mock = MockBridgeState()
        let homeCloud = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/CloudStorage", isDirectory: true)
        mock.withLock { state in
            state.agentStatus = .enabled
            state.domains = [
                DriveFinderDomainInfo(rawID: localID, displayName: "On My Mac", userEnabled: true),
                DriveFinderDomainInfo(rawID: aliceDomainID, displayName: "My Drive - alice.bsky.social", userEnabled: true),
                DriveFinderDomainInfo(rawID: bobDomainID, displayName: "My Drive - bob.catbird.blue", userEnabled: true),
                DriveFinderDomainInfo(rawID: teamDomainID, displayName: "Team Drive - Design Systems", userEnabled: true),
            ]
            state.visibleURLs[localID] = homeCloud.appendingPathComponent("ATProtoDrive-OnMyMac")
            state.visibleURLs[aliceDomainID] = homeCloud.appendingPathComponent("ATProtoDrive-alice.bsky.social")
        }

        let library = DriveLibrary(root: dir.root.appendingPathComponent("Library", isDirectory: true))
        let controller = DriveFinderController(
            library: library,
            configStore: configStore,
            signalLedger: ledger,
            isDisabled: false,
            bridge: mock.makeBridge()
        )
        await controller.refresh()

        let accountStore = AccountStore()
        let menuBarView = DriveMenuBarView()
            .environment(controller)
            .environment(accountStore)
            .background(Color(nsColor: NSColor(calibratedRed: 0.11, green: 0.11, blue: 0.118, alpha: 1.0)))

        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        let popoverView = DriveFinderStatusPopover(model: browser, initiallyExpandedDiagnostics: true, dismissPopover: {})
            .environment(controller)
            .background(Color(nsColor: NSColor(calibratedRed: 0.11, green: 0.11, blue: 0.118, alpha: 1.0)))

        @MainActor
        func renderSnapshot<V: View>(_ view: V, width: CGFloat) -> (size: NSSize, png: Data?) {
            let host = NSHostingView(rootView: view)
            host.appearance = NSAppearance(named: .darkAqua)
            let fitting = host.fittingSize
            let targetSize = NSSize(width: width, height: max(fitting.height, 120))
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: targetSize),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.appearance = NSAppearance(named: .darkAqua)
            window.backgroundColor = NSColor(calibratedRed: 0.11, green: 0.11, blue: 0.118, alpha: 1.0)
            host.frame = NSRect(origin: .zero, size: targetSize)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                return (targetSize, nil)
            }
            host.cacheDisplay(in: host.bounds, to: rep)
            return (targetSize, rep.representation(using: .png, properties: [:]))
        }

        let menuSnap = renderSnapshot(menuBarView, width: 356)
        let popoverSnap = renderSnapshot(popoverView, width: 372)
        #expect(menuSnap.size.height > 200)
        #expect(popoverSnap.size.height > 150)
        #expect(menuSnap.png != nil)
        #expect(popoverSnap.png != nil)

        if ProcessInfo.processInfo.environment["ATPROTODRIVE_CAPTURE_FINDER_PREVIEWS"] == "1" {
            let baseURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("ATProtoDrive-FinderPreviews", isDirectory: true)
            try FileManager.default.createDirectory(at: baseURL, withIntermediateDirectories: true)
            if let menuPNG = menuSnap.png {
                try menuPNG.write(to: baseURL.appendingPathComponent("menubar-popover-dark.png"))
            }
            if let popoverPNG = popoverSnap.png {
                try popoverPNG.write(to: baseURL.appendingPathComponent("finder-status-popover-dark.png"))
            }
            print("ATPROTODRIVE_FINDER_PREVIEWS_DIR=\(baseURL.path)")
        }
    }

    @MainActor
    @Test("DriveFinderController.syncAllNow runs bounded concurrent syncs, skips paused accounts and team drives, isolates errors, and refreshes once")
    func finderControllerSyncAllNowBoundedConcurrencyAndSingleRefresh() async throws {
        actor SyncBatchTracker {
            private var activeCount = 0
            private(set) var peakConcurrent = 0
            private var arrivedFirstWave = 0
            private var firstWaveWaiters: [CheckedContinuation<Void, Never>] = []
            private(set) var syncedDomainIDs: Set<String> = []
            private(set) var observedBusyWhileSyncing: Set<String> = []

            func enter(domainID: String, targetWaveSize: Int) async {
                activeCount += 1
                if activeCount > peakConcurrent {
                    peakConcurrent = activeCount
                }
                syncedDomainIDs.insert(domainID)

                if arrivedFirstWave < targetWaveSize {
                    arrivedFirstWave += 1
                    if arrivedFirstWave >= targetWaveSize {
                        let waiters = firstWaveWaiters
                        firstWaveWaiters.removeAll()
                        for waiter in waiters {
                            waiter.resume()
                        }
                    } else {
                        await withTaskGroup(of: Void.self) { group in
                            group.addTask {
                                await withCheckedContinuation { continuation in
                                    Task { await self.addWaiter(continuation) }
                                }
                            }
                            group.addTask {
                                try? await Task.sleep(for: .seconds(2))
                            }
                            await group.next()
                            group.cancelAll()
                            self.releaseWaiters()
                        }
                    }
                }
            }

            func recordBusyDomain(_ domainID: String) {
                observedBusyWhileSyncing.insert(domainID)
            }

            func leave() {
                activeCount -= 1
            }

            private func addWaiter(_ continuation: CheckedContinuation<Void, Never>) {
                if arrivedFirstWave >= DriveFinderController.defaultMaxConcurrentSyncs {
                    continuation.resume()
                } else {
                    firstWaveWaiters.append(continuation)
                }
            }

            private func releaseWaiters() {
                let waiters = firstWaveWaiters
                firstWaveWaiters.removeAll()
                for waiter in waiters {
                    waiter.resume()
                }
            }
        }

        #expect(DriveFinderController.defaultMaxConcurrentSyncs == 4)

        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let library = DriveLibrary(root: dir.root)
        let configStore = DriveSharedConfigStore(root: dir.root.appendingPathComponent("SyncState"))
        let dummyClient = await ATProtoClient(baseURL: URL(string: "https://bsky.social")!)
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: dummyClient))
        let creds = SpaceCredentialManager(client: dummyClient, resolver: resolver)

        let accounts = (1...5).map { index in
            AccountStore.Account(
                id: "did:plc:syncacct\(index)",
                handle: "acct\(index).test",
                client: dummyClient,
                credentials: creds,
                authMode: .cab
            )
        }
        let pausedAccountID = "did:plc:syncacct5"
        let failingAccountID = "did:plc:syncacct2"
        let changedAccountID = "did:plc:syncacct1"

        let team1 = DrivePersistedTeamDriveRecord(
            spaceURI: "at:space/did:plc:team1/blue.catbird.drive.team/alpha",
            groupDID: "did:plc:group1",
            accountDID: accounts[0].id,
            displayName: "Team Alpha"
        )
        let team2 = DrivePersistedTeamDriveRecord(
            spaceURI: "at:space/did:plc:team2/blue.catbird.drive.team/beta",
            groupDID: "did:plc:group2",
            accountDID: accounts[2].id,
            displayName: "Team Beta"
        )
        let pausedTeam = DrivePersistedTeamDriveRecord(
            spaceURI: "at:space/did:plc:team3/blue.catbird.drive.team/paused",
            groupDID: "did:plc:group3",
            accountDID: pausedAccountID,
            displayName: "Paused Team"
        )

        try await configStore.saveConfig(DriveFinderConfig(
            enabledAccountDIDs: Set(accounts.map(\.id)),
            accountHandles: Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0.handle) }),
            enabledTeamDrives: [team1, team2, pausedTeam],
            localDriveEnabled: false,
            backgroundSyncEnabled: true,
            showMenuBarExtra: true,
            syncPaused: false,
            pollIntervalSeconds: 60,
            pausedAccountDIDs: [pausedAccountID]
        ))

        @MainActor
        final class SyncTestBox {
            var controller: DriveFinderController?
            var refreshCount = 0
        }

        let tracker = SyncBatchTracker()
        let box = SyncTestBox()

        let controller = DriveFinderController(
            library: library,
            configStore: configStore,
            isDisabled: false,
            startObserversOnInit: false,
            accountSyncOperation: { account, domainID, _ in
                await tracker.enter(domainID: domainID, targetWaveSize: DriveFinderController.defaultMaxConcurrentSyncs)
                let isBusy = await MainActor.run { box.controller?.busyDomainIDs.contains(domainID) ?? false }
                if isBusy {
                    await tracker.recordBusyDomain(domainID)
                }
                await tracker.leave()

                if account.id == failingAccountID {
                    throw DriveError.offline
                }
                return account.id == changedAccountID
            },
            teamSyncOperation: { teamDrive, _, domainID, _ in
                await tracker.enter(domainID: domainID, targetWaveSize: DriveFinderController.defaultMaxConcurrentSyncs)
                let isBusy = await MainActor.run { box.controller?.busyDomainIDs.contains(domainID) ?? false }
                if isBusy {
                    await tracker.recordBusyDomain(domainID)
                }
                await tracker.leave()
                return teamDrive.spaceURI == team1.spaceURI
            },
            refreshOperation: {
                box.refreshCount += 1
            }
        )
        box.controller = controller

        let tokenBeforeAccount = library.token(changedAccountID)
        let team1OwnerKey = TeamDriveMetadata.replicaKey(for: team1.spaceURI)
        let tokenBeforeTeam1 = library.token(team1OwnerKey)

        await controller.syncAllNow(accounts: accounts)

        // 4 eligible personal accounts (acct1..acct4; acct5 paused) + 2 eligible team drives (pausedTeam skipped) = 6 drives synced.
        let expectedDomains: Set<String> = [
            DriveDomainDescriptor.domainRawID(forAccountDID: accounts[0].id),
            DriveDomainDescriptor.domainRawID(forAccountDID: accounts[1].id),
            DriveDomainDescriptor.domainRawID(forAccountDID: accounts[2].id),
            DriveDomainDescriptor.domainRawID(forAccountDID: accounts[3].id),
            DriveDomainDescriptor.domainRawID(forTeamSpaceURI: team1.spaceURI),
            DriveDomainDescriptor.domainRawID(forTeamSpaceURI: team2.spaceURI),
        ]

        let syncedDomains = await tracker.syncedDomainIDs
        let observedBusy = await tracker.observedBusyWhileSyncing
        let peakConcurrent = await tracker.peakConcurrent

        #expect(syncedDomains == expectedDomains)
        #expect(!syncedDomains.contains(DriveDomainDescriptor.domainRawID(forTeamSpaceURI: pausedTeam.spaceURI)))
        #expect(observedBusy == expectedDomains)
        #expect(peakConcurrent >= 2)
        #expect(peakConcurrent <= DriveFinderController.defaultMaxConcurrentSyncs)
        #expect(controller.busyDomainIDs.isEmpty)
        #expect(box.refreshCount == 1)
        #expect(controller.lastError != nil)
        #expect(library.token(changedAccountID) == tokenBeforeAccount + 1)
        #expect(library.token(team1OwnerKey) == tokenBeforeTeam1 + 1)

        // Single-drive syncNow(account:) and syncNow(teamDrive:account:) still call refresh() each time.
        await controller.syncNow(account: accounts[0])
        #expect(box.refreshCount == 2)

        let team1Meta = TeamDriveMetadata(
            spaceURI: team1.spaceURI,
            groupDID: team1.groupDID,
            groupHandle: nil,
            groupDisplayName: team1.displayName,
            driveName: team1.displayName,
            roleGrants: [],
            publicRead: false,
            unlisted: true
        )
        await controller.syncNow(teamDrive: team1Meta, account: accounts[0])
        #expect(box.refreshCount == 3)
    }

    @MainActor
    @Test func finderControllerMarksDisconnectedPersonalAndTeamDrivesAuthRequiredAndClearsOnReconnect() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let stateRoot = dir.root.appendingPathComponent("SyncState")
        let configStore = DriveSharedConfigStore(root: stateRoot)
        let groupDID = "did:plc:teamgroup1234567890abcd"
        let teamSpaceURI = "at:space/\(groupDID)/\(DriveV3GroupHost.teamDriveSpaceType)/design"
        let teamRecord = DrivePersistedTeamDriveRecord(
            spaceURI: teamSpaceURI,
            groupDID: groupDID,
            accountDID: owner,
            displayName: "Design Docs"
        )
        try await configStore.saveConfig(DriveFinderConfig(
            enabledAccountDIDs: [owner],
            accountHandles: [owner: "owner.test"],
            enabledTeamDrives: [teamRecord],
            localDriveEnabled: false,
            backgroundSyncEnabled: true,
            showMenuBarExtra: true,
            syncPaused: false,
            pollIntervalSeconds: 60
        ))

        let mock = MockBridgeState()
        let controller = DriveFinderController(
            library: DriveLibrary(root: dir.root),
            configStore: configStore,
            isDisabled: false,
            bridge: mock.makeBridge(),
            startObserversOnInit: false
        )
        let disconnected = AccountStore.DisconnectedAccount(
            id: owner,
            handle: "owner.test",
            authMode: .cab,
            reason: .missingSession
        )

        await controller.syncAccountsManifest([], disconnectedAccounts: [disconnected])

        // Manifest preserves the disconnected account record.
        let manifest = configStore.loadAccounts()
        #expect(manifest.map(\.id) == [owner])
        #expect(manifest.first?.authMode == "cab")

        // Enabled personal and Team Drive domains are marked authRequired.
        let personalDomainID = DriveDomainDescriptor.domainRawID(forAccountDID: owner)
        let teamDomainID = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: teamSpaceURI)
        #expect(controller.status(for: owner)?.state == .authRequired)
        #expect(configStore.loadStatus(for: personalDomainID)?.state == .authRequired)
        #expect(controller.status(forTeamSpaceURI: teamSpaceURI)?.state == .authRequired)
        #expect(configStore.loadStatus(for: teamDomainID)?.state == .authRequired)
        #expect(controller.aggregateHealthState == .authRequired)

        // Reconnecting clears authRequired back to upToDate for both personal and Team Drive domains.
        await controller.handleAccountReconnected(did: owner)
        #expect(controller.status(for: owner)?.state == .upToDate)
        #expect(configStore.loadStatus(for: personalDomainID)?.state == .upToDate)
        #expect(controller.status(forTeamSpaceURI: teamSpaceURI)?.state == .upToDate)
        #expect(configStore.loadStatus(for: teamDomainID)?.state == .upToDate)
    }

    @Test func backgroundSyncRunnerReportsAuthRequiredWhenManifestMissingOrAuthFailsWithoutBackoff() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let offlineRoot = dir.root.appendingPathComponent("Offline")
        let stateRoot = dir.root.appendingPathComponent("SyncState")
        let locksRoot = dir.root.appendingPathComponent("Locks")
        let configStore = DriveSharedConfigStore(root: stateRoot)
        let groupDID = "did:plc:teamgroup1234567890abcd"
        let teamSpaceURI = "at:space/\(groupDID)/\(DriveV3GroupHost.teamDriveSpaceType)/shared"
        let teamRecord = DrivePersistedTeamDriveRecord(
            spaceURI: teamSpaceURI,
            groupDID: groupDID,
            accountDID: owner,
            displayName: "Shared"
        )

        // Enabled account missing from accounts.json must still report authRequired instead of being silently skipped.
        try await configStore.saveAccounts([])
        try await configStore.saveConfig(DriveFinderConfig(
            enabledAccountDIDs: [owner],
            accountHandles: [owner: "owner.test"],
            enabledTeamDrives: [teamRecord],
            localDriveEnabled: false,
            backgroundSyncEnabled: true,
            showMenuBarExtra: true,
            syncPaused: false,
            pollIntervalSeconds: 60
        ))

        let runner = DriveBackgroundSyncRunner(
            configStore: configStore,
            offlineRoot: offlineRoot,
            locksRoot: locksRoot,
            storageFactory: { _ in throw DriveSyncAuthError.authenticationRequired },
            teamStorageFactory: { _ in throw DriveSyncAuthError.authenticationRequired },
            signalDomain: { _ in }
        )

        let missingManifestStatuses = await runner.syncAll(force: false)
        let personalDomainID = DriveDomainDescriptor.domainRawID(forAccountDID: owner)
        let teamDomainID = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: teamSpaceURI)
        #expect(missingManifestStatuses.first { $0.domainID == personalDomainID }?.state == .authRequired)
        #expect(missingManifestStatuses.first { $0.domainID == teamDomainID }?.state == .authRequired)
        #expect(configStore.loadStatus(for: personalDomainID)?.state == .authRequired)
        #expect(configStore.loadStatus(for: teamDomainID)?.state == .authRequired)
        #expect(await runner.consecutiveFailures == 0)

        // With manifest record present, auth errors from storage factories also report authRequired without backoff.
        try await configStore.saveAccounts([
            DrivePersistedAccountRecord(id: owner, handle: "owner.test", authMode: "cab")
        ])
        let authFailedStatuses = await runner.syncAll(force: false)
        #expect(authFailedStatuses.first { $0.domainID == personalDomainID }?.state == .authRequired)
        #expect(authFailedStatuses.first { $0.domainID == teamDomainID }?.state == .authRequired)
        #expect(await runner.consecutiveFailures == 0)
    }

    @Test func sharedAuthClientMapsExistingManifestInitFailureAndMismatchToAuthenticationRequired() async throws {
        struct InitFailure: Error {}

        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let configStore = DriveSharedConfigStore(root: dir.root.appendingPathComponent("SyncState"))
        try await configStore.saveAccounts([
            DrivePersistedAccountRecord(id: owner, handle: "owner.test", authMode: "cab")
        ])

        let dummyClient = await ATProtoClient(baseURL: URL(string: "https://bsky.social")!)
        let groupDID = "did:plc:teamgroup1234567890abcd"
        let teamSpaceURI = "at:space/\(groupDID)/\(DriveV3GroupHost.teamDriveSpaceType)/shared"

        // Missing from manifest -> accountNotFound.
        await #expect(throws: DriveSyncAuthError.accountNotFound) {
            _ = try await DriveSharedAuthClient.makePersonalStorage(
                for: "did:plc:absent",
                configStore: configStore,
                locksRoot: dir.root.appendingPathComponent("Locks"),
                clientFactory: { _, _ in (dummyClient, "did:plc:absent") }
            )
        }
        await #expect(throws: DriveSyncAuthError.accountNotFound) {
            _ = try await DriveSharedAuthClient.makeTeamDriveStorage(
                spaceURI: teamSpaceURI,
                groupDID: groupDID,
                accountDID: "did:plc:absent",
                configStore: configStore,
                clientFactory: { _, _ in (dummyClient, "did:plc:absent") }
            )
        }

        // Present in manifest + init throws -> authenticationRequired (never accountNotFound).
        await #expect(throws: DriveSyncAuthError.authenticationRequired) {
            _ = try await DriveSharedAuthClient.makePersonalStorage(
                for: owner,
                configStore: configStore,
                locksRoot: dir.root.appendingPathComponent("Locks"),
                clientFactory: { _, _ in throw InitFailure() }
            )
        }
        await #expect(throws: DriveSyncAuthError.authenticationRequired) {
            _ = try await DriveSharedAuthClient.makeTeamDriveStorage(
                spaceURI: teamSpaceURI,
                groupDID: groupDID,
                accountDID: owner,
                configStore: configStore,
                clientFactory: { _, _ in throw InitFailure() }
            )
        }

        // Present in manifest + missing or mismatched stored DID -> authenticationRequired.
        await #expect(throws: DriveSyncAuthError.authenticationRequired) {
            _ = try await DriveSharedAuthClient.makePersonalStorage(
                for: owner,
                configStore: configStore,
                locksRoot: dir.root.appendingPathComponent("Locks"),
                clientFactory: { _, _ in (dummyClient, nil) }
            )
        }
        await #expect(throws: DriveSyncAuthError.authenticationRequired) {
            _ = try await DriveSharedAuthClient.makeTeamDriveStorage(
                spaceURI: teamSpaceURI,
                groupDID: groupDID,
                accountDID: owner,
                configStore: configStore,
                clientFactory: { _, _ in (dummyClient, "did:plc:wrong") }
            )
        }
    }

    @MainActor
    @Test func finderControllerUnmountForOfflineRemovalThrowsOnBridgeFailureAndUnmountsCleanlyOnSuccess() async throws {
        struct UnmountFailure: LocalizedError {
            var errorDescription: String? { "Finder domain busy" }
        }

        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let stateRoot = dir.root.appendingPathComponent("SyncState")
        let configStore = DriveSharedConfigStore(root: stateRoot)
        let groupDID = "did:plc:teamgroup1234567890abcd"
        let teamSpaceURI = "at:space/\(groupDID)/\(DriveV3GroupHost.teamDriveSpaceType)/guarded"
        let teamRecord = DrivePersistedTeamDriveRecord(
            spaceURI: teamSpaceURI,
            groupDID: groupDID,
            accountDID: owner,
            displayName: "Guarded Team"
        )
        let personalDomainID = DriveDomainDescriptor.domainRawID(forAccountDID: owner)
        let teamDomainID = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: teamSpaceURI)

        try await configStore.saveConfig(DriveFinderConfig(
            enabledAccountDIDs: [owner],
            accountHandles: [owner: "owner.test"],
            enabledTeamDrives: [teamRecord],
            localDriveEnabled: false,
            backgroundSyncEnabled: true,
            showMenuBarExtra: true,
            syncPaused: false,
            pollIntervalSeconds: 60,
            pausedAccountDIDs: [owner]
        ))

        let mock = MockBridgeState()
        mock.domains = [
            DriveFinderDomainInfo(rawID: personalDomainID, displayName: "My Drive - owner.test", userEnabled: true),
            DriveFinderDomainInfo(rawID: teamDomainID, displayName: "Guarded Team", userEnabled: true),
        ]

        let dummyClient = await ATProtoClient(baseURL: URL(string: "https://bsky.social")!)
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: dummyClient))
        let creds = SpaceCredentialManager(client: dummyClient, resolver: resolver)
        let account = AccountStore.Account(
            id: owner,
            handle: "owner.test",
            client: dummyClient,
            credentials: creds,
            authMode: .cab
        )
        let teamMeta = TeamDriveMetadata(
            spaceURI: teamSpaceURI,
            groupDID: groupDID,
            groupHandle: nil,
            groupDisplayName: "Guarded Team",
            driveName: "Guarded Team",
            roleGrants: [],
            publicRead: false,
            unlisted: true
        )

        let controller = DriveFinderController(
            library: DriveLibrary(root: dir.root),
            configStore: configStore,
            isDisabled: false,
            bridge: mock.makeBridge(),
            startObserversOnInit: false
        )
        await controller.refresh()
        #expect(controller.isAccountMountedInFinder(owner))
        #expect(controller.isTeamDriveMountedInFinder(teamSpaceURI))

        // Bridge failure must rethrow and preserve enabled config so offline removal aborts safely.
        mock.removeDomainError = UnmountFailure()
        await #expect(throws: UnmountFailure.self) {
            try await controller.unmountAccountForOfflineRemoval(account: account)
        }
        #expect(controller.isAccountMountedInFinder(owner))
        #expect(configStore.loadConfig().enabledAccountDIDs.contains(owner))
        #expect(controller.lastError != nil)

        await #expect(throws: UnmountFailure.self) {
            try await controller.unmountTeamDriveForOfflineRemoval(drive: teamMeta)
        }
        #expect(controller.isTeamDriveMountedInFinder(teamSpaceURI))
        #expect(configStore.loadConfig().enabledTeamDrives.contains { $0.spaceURI == teamSpaceURI })

        // Once unmount succeeds, both personal and team domains are unmounted and removed from config.
        mock.removeDomainError = nil
        try await controller.unmountAccountForOfflineRemoval(account: account)
        #expect(!controller.isAccountMountedInFinder(owner))
        #expect(!configStore.loadConfig().enabledAccountDIDs.contains(owner))
        #expect(!configStore.loadConfig().pausedAccountDIDs.contains(owner))

        try await controller.unmountTeamDriveForOfflineRemoval(drive: teamMeta)
        #expect(!controller.isTeamDriveMountedInFinder(teamSpaceURI))
        #expect(!configStore.loadConfig().enabledTeamDrives.contains { $0.spaceURI == teamSpaceURI })
        #expect(mock.removedDomains.map(\.rawID) == [personalDomainID, teamDomainID])
    }

    @MainActor
    @Test func browserStopKeepingOfflineEnforcesFinderMountGuardAndAbortsOnUnmountFailure() async throws {
        struct UnmountFailure: LocalizedError {
            var errorDescription: String? { "Simulated Finder unmount failure." }
        }

        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let accountDID = "did:plc:mountguard-\(UUID().uuidString.lowercased())"
        let library = DriveLibrary(root: dir.root, isSample: true)
        let syncStateRoot = dir.root.appendingPathComponent("SyncState", isDirectory: true)
        let locksRoot = dir.root.appendingPathComponent("Locks", isDirectory: true)
        let configStore = DriveSharedConfigStore(root: syncStateRoot)

        let client = await ATProtoClient(baseURL: try #require(URL(string: "https://example.invalid")))
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: client))
        let credentials = SpaceCredentialManager(client: client, resolver: resolver)
        let account = AccountStore.Account(
            id: accountDID,
            handle: "guard.test",
            client: client,
            credentials: credentials,
            authMode: .publicOAuth
        )

        let remote = DriveTestSpace().drive()
        _ = try await DriveFiles.text("guarded", named: "Guarded.txt", parent: nil, catalog: DriveCatalog(), storage: remote)
        let replica = library.replica(for: accountDID)
        _ = try await replica.sync(with: remote, owner: accountDID, enable: true)

        try await configStore.saveConfig(DriveFinderConfig(
            enabledAccountDIDs: [accountDID],
            accountHandles: [accountDID: "guard.test"],
            localDriveEnabled: false,
            backgroundSyncEnabled: true,
            showMenuBarExtra: true,
            syncPaused: false,
            pollIntervalSeconds: 60
        ))

        let browser = DriveBrowser(
            storage: remote,
            library: library,
            account: account,
            queue: .inMemory(),
            locksRoot: locksRoot,
            syncStateRoot: syncStateRoot
        )
        await browser.load(synchronize: false)
        #expect(browser.isMountedInFinder)

        // Hard guard refuses to trash while mounted when unmountFromFinder is false.
        browser.stopKeepingOffline(unmountFromFinder: false)
        let guardDeadline = ContinuousClock.now + .seconds(5)
        while browser.busy != nil && ContinuousClock.now < guardDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(browser.problem != nil)
        #expect(try await replica.snapshot() != nil)

        // When unmountFromFinder is true and unmount fails, abort without trashing replica data.
        var mounted = true
        var unmountAttempts = 0
        browser.isFinderMounted = { mounted }
        browser.onUnmountFromFinder = {
            unmountAttempts += 1
            throw UnmountFailure()
        }
        browser.problem = nil
        browser.stopKeepingOffline(unmountFromFinder: true)
        let failDeadline = ContinuousClock.now + .seconds(5)
        while browser.busy != nil && ContinuousClock.now < failDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(unmountAttempts == 1)
        #expect(browser.problem?.contains("Simulated Finder unmount failure") == true)
        #expect(try await replica.snapshot() != nil)

        // When unmountFromFinder succeeds, replica is unmounted first and then moved to Trash.
        browser.onUnmountFromFinder = {
            unmountAttempts += 1
            mounted = false
        }
        browser.problem = nil
        browser.stopKeepingOffline(unmountFromFinder: true)
        let okDeadline = ContinuousClock.now + .seconds(5)
        while browser.busy != nil && ContinuousClock.now < okDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(unmountAttempts == 2)
        #expect(browser.problem == nil)
        #expect(browser.offlineStatus == nil)
        #expect(try await replica.snapshot() == nil)
    }

    @MainActor
    @Test func finderControllerHandleAccountRemovedLocksExclusiveOrphanedTeamDrives() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let library = DriveLibrary(root: dir.root, isSample: true)
        let configStore = DriveSharedConfigStore(root: dir.root.appendingPathComponent("SyncState", isDirectory: true))
        let registry = SpaceVaultLockRegistry(notificationCenter: NotificationCenter())

        let aliceDID = "did:plc:alice-orphan"
        let bobDID = "did:plc:bob-stays"
        let exclusiveTeamURI = "at://did:plc:team-only-alice/blue.catbird.drive.team/main"
        let sharedTeamURI = "at://did:plc:team-shared/blue.catbird.drive.team/main"

        try await configStore.saveConfig(DriveFinderConfig(
            enabledAccountDIDs: [aliceDID, bobDID],
            accountHandles: [aliceDID: "alice.test", bobDID: "bob.test"],
            enabledTeamDrives: [
                DrivePersistedTeamDriveRecord(spaceURI: exclusiveTeamURI, groupDID: "did:plc:g1", accountDID: aliceDID, displayName: "Alice Team"),
                DrivePersistedTeamDriveRecord(spaceURI: sharedTeamURI, groupDID: "did:plc:g2", accountDID: aliceDID, displayName: "Shared Team"),
                DrivePersistedTeamDriveRecord(spaceURI: sharedTeamURI, groupDID: "did:plc:g2", accountDID: bobDID, displayName: "Shared Team"),
            ],
            localDriveEnabled: false,
            backgroundSyncEnabled: false,
            showMenuBarExtra: true,
            syncPaused: false,
            pollIntervalSeconds: 60
        ))

        let controller = DriveFinderController(
            library: library,
            configStore: configStore,
            isDisabled: true,
            lockRegistry: registry
        )

        await controller.handleAccountRemoved(did: aliceDID)

        #expect(registry.currentEpoch(for: exclusiveTeamURI) == 1)
        #expect(registry.currentEpoch(for: sharedTeamURI) == 0)
    }
}
