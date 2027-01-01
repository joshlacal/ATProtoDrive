import Foundation
import FileProvider
import Security
import Testing
import UIKit
@testable import DriveMobile

struct DriveTestDirectory {
    let root: URL
    var disk: DiskDriveStorage { DiskDriveStorage(root: root.appendingPathComponent("Library")) }

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("atd-test-\(UUID().uuidString)", isDirectory: true)
        try DiskDriveStorage.makePrivateDirectory(root)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }

    func file(_ name: String, bytes: Data) throws -> URL {
        let url = root.appendingPathComponent(name)
        try DiskDriveStorage.makePrivateDirectory(url.deletingLastPathComponent())
        try bytes.write(to: url)
        return url
    }
}
/// Existing tests change a drive they loaded a moment ago, with contents that are already stored.
extension DriveBlockStorage {
    func save(_ draft: DriveCatalog) async throws -> DriveCatalog {
        let before = try await load()
        return try await save(draft, replacing: before.atRevision(draft.revision), from: self)
    }
}

@Suite("Mobile Files")
struct MobileFilesTests {
    let did = "did:plc:abcdefghijklmnopqrstuvwx"

    @MainActor
    @Test func signInCanCompleteFromABackgroundQueue() async throws {
        let callback = try #require(URL(string: "blue.catbird.atprotodrive:/callback?state=fixture"))
        let result: URL = try await withCheckedThrowingContinuation { continuation in
            let reply = ASWebAuthenticationSessionCoordinator.makeCompletion(resuming: continuation)
            DispatchQueue.global().async {
                dispatchPrecondition(condition: .notOnQueue(.main))
                reply(callback, nil)
            }
        }
        MainActor.assertIsolated()
        #expect(result == callback)
    }

    /// Runs inside the real app, after its first screen has settled.
    @MainActor
    @Test func signInHasAWindowToOpenFrom() async throws {
        let coordinator = ASWebAuthenticationSessionCoordinator.shared
        for _ in 0..<100 where coordinator.activeWindow == nil {
            try await Task.sleep(for: .milliseconds(100))
        }
        try await Task.sleep(for: .seconds(1))
        let window = try #require(coordinator.activeWindow)
        #expect(window.isKeyWindow)
        #expect(window.windowScene?.activationState == .foregroundActive)
    }

    @Test func accessGroupsMustBeExplicit() {
        for bad in [nil, "", "$(DRIVE_GROUP)", "44U2ZPNQPK.blue.catbird"] {
            #expect(DriveSharedContainer.mobileGroups(app: bad, keychain: "TEAM123456.test") == nil)
        }
        for bad in [nil, "", ".test", "blue.catbird.atprotodrive.shared", "$(AppIdentifierPrefix)test"] {
            #expect(DriveSharedContainer.mobileGroups(app: "group.test", keychain: bad) == nil)
        }
        #expect(DriveSharedContainer.mobileGroups(app: "group.test", keychain: "TEAM123456.test") != nil)
    }

    @Test func personalDomainsRequireUniqueEnabledRegistryEntry() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let store = DriveSharedConfigStore(root: dir.root)
        let id = DriveDomainDescriptor.domainRawID(forAccountDID: did)
        let record = DrivePersistedAccountRecord(id: did, handle: "one.test", authMode: "cab")
        try await store.saveAccounts([record])
        #expect(store.personalAccount(for: id) == nil)
        try await store.saveConfig(DriveFinderConfig(enabledAccountDIDs: [did]))
        #expect(store.personalAccount(for: id) == did)
        #expect(store.personalAccount(for: DriveDomainDescriptor.domainRawID(forAccountDID: "did:plc:other")) == nil)
        #expect(store.personalAccount(for: "team-" + id.dropFirst(8)) == nil)
        #expect(store.personalAccount(for: DriveDomainDescriptor.localDomainRawID) == nil)
        try await store.saveAccounts([record, record])
        #expect(store.personalAccount(for: id) == nil)
        try await store.saveAccounts([])
        #expect(store.personalAccount(for: id) == nil)
    }

    @Test func lockedV3NeverUsesOldPersonalKey() throws {
        let vault = InMemoryDriveVaultKeyStore()
        let current = try DriveLocator.currentSpace(did).uriString()
        let v3 = try DriveLocator.v3Space(did).uriString()
        #expect(throws: DriveError.vaultLocked) { try DriveDomainDescriptor.unlockedSpace(for: did, vault: vault) }
        try vault.setVaultState(.encrypted, for: current)
        try vault.setRecoveryCode("synthetic", for: current)
        #expect(try DriveDomainDescriptor.unlockedSpace(for: did, vault: vault) == current)
        try vault.setVaultState(.encrypted, for: v3)
        #expect(throws: DriveError.vaultLocked) { try DriveDomainDescriptor.unlockedSpace(for: did, vault: vault) }
        try vault.setRecoveryCode("synthetic-v3", for: v3)
        #expect(try DriveDomainDescriptor.unlockedSpace(for: did, vault: vault) == v3)
        try vault.removeRecoveryCode(for: v3)
        #expect(throws: DriveError.vaultLocked) { try DriveDomainDescriptor.unlockedSpace(for: did, vault: vault) }
    }

    @Test func pendingEditSurvivesRestartAndRetryIsIdempotent() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let remote = dir.disk
        let replica = DriveReplica(root: dir.root, account: did)
        let initial = try await replica.sync(with: remote, owner: did, enable: true)
        var draft = initial.catalog
        let id = try draft.createFolder(named: "Offline", parent: nil)
        _ = try await replica.save(draft)
        let restarted = DriveReplica(root: dir.root, account: did)
        #expect(try await restarted.readState()?.pendingItemIDs.contains(id) == true)
        var concurrent = try await remote.load()
        let other = try concurrent.createFolder(named: "Mac", parent: nil)
        _ = try await remote.save(concurrent)
        _ = try await restarted.sync(with: remote, owner: did)
        let saved = try await remote.load()
        #expect(Set(saved.items.keys) == [id, other])
        _ = try await restarted.sync(with: remote, owner: did)
        #expect(try await remote.load().revision == saved.revision)
        #expect(try await restarted.readState()?.pendingItemIDs.isEmpty == true)
    }
}

extension MobileFilesTests {
    @Test func keychainWriteReadAndLockOnSimulator() throws {
        #if targetEnvironment(simulator)
        let uri = "test-drive-" + UUID().uuidString
        let vault = KeychainDriveVaultKeyStore()
        let code = try DriveSpaceCipher.generateRecoveryCode()
        defer {
            try? vault.removeRecoveryCode(for: uri)
            try? vault.setVaultState(nil, for: uri)
        }
        try vault.setVaultState(.encrypted, for: uri)
        try vault.setRecoveryCode(code, for: uri)
        let fresh = KeychainDriveVaultKeyStore()
        guard try fresh.recoveryCode(for: uri) == code else {
            Issue.record("Shared Keychain did not preserve the new entry")
            return
        }
        try fresh.requireNotLocked(for: uri)
        try vault.removeRecoveryCode(for: uri)
        #expect(throws: DriveError.vaultLocked) { try fresh.requireNotLocked(for: uri) }
        #endif
    }

    @Test func linkedLabyrinthRoundTrip() throws {
        let uri = try DriveLocator.currentSpace(did).uriString()
        let code = try DriveSpaceCipher.generateRecoveryCode()
        let descriptor = try DriveSpaceCipher.makeDescriptor(spaceURI: uri, recoveryCode: code)
        let data = Data("Synthetic mobile document for offline verification".utf8)
        let key = DriveFormat.digest(data)
        let sealed = try DriveSpaceCipher.sealBlock(data, remoteKey: key, descriptor: descriptor, spaceURI: uri, recoveryCode: code)
        #expect(sealed.range(of: data) == nil)
        let decoded = try DriveSpaceCipher.openBlock(sealed, remoteKey: key, descriptor: descriptor, spaceURI: uri, recoveryCode: code)
        #expect(decoded == data)
    }

    @Test func cachedPersonalFileRequiresCurrentUnlockAndRegistration() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let domain = DriveDomainDescriptor.domainRawID(forAccountDID: did)
        let config = DriveSharedConfigStore(root: dir.root)
        let record = DrivePersistedAccountRecord(id: did, handle: "one.test", authMode: "cab")
        try await config.saveAccounts([record])
        try await config.saveConfig(DriveFinderConfig(enabledAccountDIDs: [did]))
        let vault = InMemoryDriveVaultKeyStore()
        let uri = try DriveLocator.v3Space(did).uriString()
        try vault.setVaultState(.encrypted, for: uri)
        try vault.setRecoveryCode("synthetic", for: uri)

        let text = "Offline synthetic document"
        let remote = dir.disk
        let uuid = UUID()
        let bytes = Data(text.utf8)
        let block = try await remote.store(bytes)
        var catalog = DriveCatalog()
        try catalog.insert(DriveItem(id: uuid, parent: nil, name: "example.txt", kind: .file,
            versions: [DriveVersion(size: Int64(bytes.count), blocks: [block])]))
        _ = try await remote.save(catalog)
        let item = NSFileProviderItemIdentifier(rawValue: uuid.uuidString.lowercased())
        let replica = DriveReplica(root: dir.root, account: did)
        _ = try await replica.sync(with: remote, owner: did, enable: true, downloadAllBlocks: true)
        let engine = DriveFileProviderEngine(
            domainID: domain, displayName: "Offline",
            backend: .cloud(accountDID: did, replica: replica, remoteProvider: {
                Issue.record("Fully cached materialization should work without the network")
                throw DriveError.offline
            }, remoteLockURL: dir.root.appendingPathComponent("auth.lock")),
            stateStore: DriveDomainStateStore(domainID: domain, root: dir.root), configStore: config, vaultStore: vault)

        let folder = dir.root.appendingPathComponent("copies")
        let copy = try await engine.fetchContents(for: item, destinationDirectory: folder)
        #expect(try Data(contentsOf: copy.url) == Data(text.utf8))
        let attributes = try FileManager.default.attributesOfItem(atPath: copy.url.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #if !targetEnvironment(simulator)
        #expect(attributes[.protectionKey] as? FileProtectionType == .complete)
        #endif

        try vault.removeRecoveryCode(for: uri)
        await #expect(throws: DriveError.vaultLocked) {
            _ = try await engine.fetchContents(for: item, destinationDirectory: folder)
        }
        try vault.setRecoveryCode("synthetic", for: uri)
        _ = try await engine.item(for: item)
        try await config.saveAccounts([])
        await #expect(throws: NSFileProviderError.self) {
            _ = try await engine.fetchContents(for: item, destinationDirectory: folder)
        }
        // The system owns the first copy. Revoking provider access cannot retract it.
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [copy.url.lastPathComponent])
        #expect(try Data(contentsOf: copy.url) == Data(text.utf8))
    }

    @Test func missingIdentityBlocksEvenCachedRoot() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let id = DriveDomainDescriptor.domainRawID(forAccountDID: did)
        let config = DriveSharedConfigStore(root: dir.root)
        let copy = DriveReplica(root: dir.root, account: did)
        _ = try await copy.sync(with: dir.disk, owner: did, enable: true)
        let engine = DriveFileProviderEngine(domainID: id, displayName: "Offline",
            backend: .cloud(accountDID: did, replica: copy, remoteProvider: {
                Issue.record("Unmatched account reached the network")
                throw DriveError.offline
            }, remoteLockURL: dir.root.appendingPathComponent("auth.lock")),
            stateStore: DriveDomainStateStore(domainID: id, root: dir.root), configStore: config)
        await #expect(throws: NSFileProviderError.self) { _ = try await engine.item(for: .rootContainer) }
        await #expect(throws: NSFileProviderError.self) { _ = try await engine.currentSyncAnchor() }
    }
}

@MainActor
@Suite("Disconnect preserves undelivered Files changes")
struct MobileDisconnectTests {
    @Test(arguments: [false, true])
    func offlineSaveDeliveredDuringBarrierIsKept(create: Bool) async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let did = "did:plc:abcdefghijklmnopqrstuvwx"
        let remote = dir.disk
        let replica = DriveReplica(root: dir.root, account: did)
        let file = UUID()
        var catalog = DriveCatalog()
        if !create {
            try catalog.insert(DriveItem(id: file, parent: nil, name: "edit.txt", kind: .file,
                versions: [DriveVersion(size: 0, blocks: [])]))
            _ = try await remote.save(catalog)
        }
        let original = try await replica.sync(with: remote, owner: did, enable: true)
        #expect(!original.status.pending)
        var events = [String]()
        do {
            try await MobileDisconnect.run(registered: true, enabled: true, deliver: {
                events.append("deliver")
                var edit = original.catalog
                let bytes = Data("Offline change".utf8)
                let key = DriveFormat.digest(bytes)
                try await replica.cacheBlock(bytes, key: key)
                let version = DriveVersion(size: Int64(bytes.count), blocks: [key])
                if create {
                    try edit.insert(DriveItem(id: file, parent: nil, name: "new.txt", kind: .file, versions: [version]))
                } else {
                    try edit.addVersion(version, to: file)
                }
                _ = try await replica.save(edit)
            }, pending: {
                events.append("check")
                return try await DriveReplica(root: dir.root, account: did).snapshot()?.status.pending
            }, lock: { events.append("lock") }, signOut: { events.append("logout") })
            Issue.record("Disconnect must refuse a pending edit")
        } catch DriveError.pendingChanges {}
        #expect(events == ["deliver", "check"])
        let restarted = DriveReplica(root: dir.root, account: did)
        let version = try #require(try await restarted.snapshot()?.catalog.items[file]?.current)
        let block = try #require(try await restarted.parts(of: version).first)
        #expect(try await restarted.get(block) == Data("Offline change".utf8))
        _ = try await restarted.sync(with: remote, owner: did)
        let revision = try await remote.load().revision
        _ = try await restarted.sync(with: remote, owner: did)
        #expect(try await remote.load().revision == revision)
    }

    @Test func failuresAndRacingEditDoNotSignOut() async throws {
        for failure in ["unregistered", "disabled", "manager", "barrier", "replica", "lock", "race", "none"] {
            var events = [String]()
            do {
                try await MobileDisconnect.run(registered: failure != "unregistered", enabled: failure != "disabled",
                    deliver: {
                        if failure == "manager" { throw DriveError.notConfigured }
                        events.append("delivery")
                        if failure == "barrier" { throw DriveError.offline }
                    }, pending: {
                        events.append("check")
                        if failure == "replica" { return nil }
                        return failure == "race" && events.contains("lock")
                    }, lock: {
                        events.append("lock")
                        if failure == "lock" { throw DriveError.cannotWrite }
                    }, signOut: { events.append("logout") })
                #expect(failure == "none")
            } catch {
                #expect(failure != "none")
            }
            #expect(events.contains("logout") == (failure == "none"))
            if failure == "none" { #expect(events == ["delivery", "check", "lock", "check", "logout"]) }
            if ["manager", "barrier", "replica", "disabled", "unregistered"].contains(failure) {
                #expect(!events.contains("lock"))
            }
        }
    }
}
