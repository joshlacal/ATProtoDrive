import Foundation
import FileProvider
import Security
import Testing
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
