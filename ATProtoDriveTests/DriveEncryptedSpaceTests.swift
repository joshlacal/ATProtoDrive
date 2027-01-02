import FileProvider
import Foundation
import Petrel
import Security
import Testing
@testable import ATProtoDrive
@testable import DriveCore

private actor MockEncryptedSpaceServer {
    var policy: SpacePolicySummary = .personal
    var records: [String: ATProtocolUnknown] = [:]
    var rawCreatedKeys: [(collection: String, key: String)] = []
    private var hidesVault = false
    private var refuseVaultReads = false
    private var refusedCollection: String?
    private var refuseApplyWrites = false
    private var failAfterApplyWrites = false
    private var beforeApplyWrites: (@Sendable () async throws -> Void)?
    private var blockDelay: Duration?
    private var activeBlockOps = 0
    private var peakBlockOps = 0

    func hideVault() { hidesVault = true }
    func setRefuseVaultReads(_ value: Bool) { refuseVaultReads = value }
    func refuseCreates(in collection: String?) { refusedCollection = collection }
    func setRefuseApplyWrites(_ value: Bool) { refuseApplyWrites = value }
    func setFailAfterApplyWrites(_ value: Bool) { failAfterApplyWrites = value }
    func setBeforeApplyWrites(_ hook: (@Sendable () async throws -> Void)?) { beforeApplyWrites = hook }
    func setBlockDelay(_ delay: Duration?) { blockDelay = delay }
    func peakBlockConcurrency() -> Int { peakBlockOps }

    private func storageKey(_ collection: String, _ key: String) -> String {
        "\(collection)/\(key)"
    }

    func getVault() throws -> ATProtocolUnknown? {
        if refuseVaultReads { throw URLError(.networkConnectionLost) }
        if hidesVault { return nil }
        return records[storageKey(SpaceDriveStorage.vaultCollection, DriveSpaceVaultDescriptor.recordKey)]
    }

    func latest() -> SpaceDriveStorage.Record? {
        let prefix = SpaceDriveStorage.revisionCollection + "/"
        guard let key = records.keys.filter({ $0.hasPrefix(prefix) }).sorted().last else { return nil }
        let rkey = String(key.dropFirst(prefix.count))
        guard let value = records[key] else { return nil }
        return SpaceDriveStorage.Record(key: rkey, value: value)
    }

    func read(_ collection: String, _ key: String) async throws -> ATProtocolUnknown {
        if let blockDelay, collection == SpaceDriveStorage.blockCollection {
            activeBlockOps += 1
            peakBlockOps = max(peakBlockOps, activeBlockOps)
            defer { activeBlockOps -= 1 }
            try await Task.sleep(for: blockDelay)
        }
        guard let value = records[storageKey(collection, key)] else { throw DriveError.missing }
        return value
    }

    func create(_ collection: String, _ key: String, _ record: ATProtocolUnknown) async throws {
        if let blockDelay, collection == SpaceDriveStorage.blockCollection {
            activeBlockOps += 1
            peakBlockOps = max(peakBlockOps, activeBlockOps)
            defer { activeBlockOps -= 1 }
            try await Task.sleep(for: blockDelay)
        }
        if collection == refusedCollection { throw URLError(.networkConnectionLost) }
        let sk = storageKey(collection, key)
        if records[sk] != nil { throw DriveError.conflict }
        records[sk] = record
        rawCreatedKeys.append((collection, key))
    }

    func applyWrites(_ operations: [SpaceDriveStorage.WriteOperation]) async throws {
        if let hook = beforeApplyWrites {
            beforeApplyWrites = nil
            try await hook()
        }
        if refuseApplyWrites { throw URLError(.networkConnectionLost) }
        // True atomic validation: verify every create key is unused before mutating any record.
        for op in operations {
            if case .create(let collection, let key, _) = op {
                if records[storageKey(collection, key)] != nil {
                    throw DriveError.conflict
                }
            }
        }
        for op in operations {
            switch op {
            case .create(let collection, let key, let record):
                records[storageKey(collection, key)] = record
                rawCreatedKeys.append((collection, key))
            case .update(let collection, let key, let record):
                records[storageKey(collection, key)] = record
            }
        }
        if failAfterApplyWrites {
            failAfterApplyWrites = false
            throw URLError(.networkConnectionLost)
        }
    }

    func inject(_ collection: String, _ key: String, _ record: ATProtocolUnknown) {
        records[storageKey(collection, key)] = record
    }

    func allRawJSONStrings() throws -> [String] {
        var result: [String] = []
        let encoder = JSONEncoder()
        for value in records.values {
            let data = try encoder.encode(value)
            result.append(String(decoding: data, as: UTF8.self))
        }
        return result
    }

    func allRawBytes() throws -> [Data] {
        var result: [Data] = []
        for value in records.values {
            if case .object(let fields) = try value.toData(),
               case .bytes(let bytes) = fields["data"] {
                result.append(bytes.data)
            }
        }
        return result
    }

    nonisolated let defaultSpaceURI = "at:space/did:plc:alice-\(UUID().uuidString.lowercased())/blue.catbird.drive.library/self"

    nonisolated func makeStorage(
        spaceURI: String? = nil,
        vaultStore: any DriveVaultKeyStore,
        access: SpaceDriveStorage.Access = .personal,
        lockRegistry: SpaceVaultLockRegistry = SpaceVaultLockRegistry(notificationCenter: NotificationCenter()),
        vaultCache: SpaceVaultCache? = nil,
        rotationLockURL: URL? = nil
    ) -> SpaceDriveStorage {
        let resolvedURI = spaceURI ?? defaultSpaceURI
        let resolvedCache = vaultCache ?? SpaceVaultCache(spaceURI: resolvedURI, lockRegistry: lockRegistry)
        return SpaceDriveStorage(
            access: access,
            wire: .init(
                policy: { await self.policy },
                latest: { await self.latest() },
                read: { collection, key in try await self.read(collection, key) },
                create: { collection, key, record in try await self.create(collection, key, record) },
                applyWrites: { operations in try await self.applyWrites(operations) },
                latestRevisionNumber: {
                    let latest = await self.latest()
                    return latest.flatMap { Int($0.key) } ?? 0
                },
                vault: { try await self.getVault() }
            ),
            spaceURI: resolvedURI,
            vaultStore: vaultStore,
            lockRegistry: lockRegistry,
            vaultCache: resolvedCache,
            rotationLockURL: rotationLockURL
        )
    }
}

struct DriveEncryptedSpaceTests {
    private static let spaceURI = "at:space/did:plc:alice/blue.catbird.drive.library/self"
    private static let otherURI = "at:space/did:plc:bob/blue.catbird.drive.library/self"

    @Test func cipherAndRecordKeysBindCodeSaltSpaceURIAndAAD() throws {
        let code1 = try DriveSpaceCipher.generateRecoveryCode()
        let code2 = try DriveSpaceCipher.generateRecoveryCode()
        let desc = try DriveSpaceCipher.makeDescriptor(spaceURI: Self.spaceURI, recoveryCode: code1)

        try DriveSpaceCipher.verify(descriptor: desc, spaceURI: Self.spaceURI, recoveryCode: code1)
        #expect(throws: DriveError.invalidCode) {
            try DriveSpaceCipher.verify(descriptor: desc, spaceURI: Self.spaceURI, recoveryCode: code2)
        }
        #expect(throws: DriveError.invalidCode) {
            try DriveSpaceCipher.verify(descriptor: desc, spaceURI: Self.otherURI, recoveryCode: code1)
        }

        let plain = Data("sensitive-file-contents".utf8)
        let plainDigest = DriveFormat.digest(plain)
        let rkey1 = try DriveSpaceCipher.remoteBlockKey(plainDigest: plainDigest, descriptor: desc, spaceURI: Self.spaceURI, recoveryCode: code1)
        let rkey2 = try DriveSpaceCipher.remoteBlockKey(plainDigest: plainDigest, descriptor: desc, spaceURI: Self.spaceURI, recoveryCode: code1)
        #expect(rkey1 == rkey2)
        #expect(rkey1 != plainDigest)
        #expect(DriveFormat.isDigest(rkey1))

        let sealed1 = try DriveSpaceCipher.sealBlock(plain, remoteKey: rkey1, descriptor: desc, spaceURI: Self.spaceURI, recoveryCode: code1)
        let sealed2 = try DriveSpaceCipher.sealBlock(plain, remoteKey: rkey1, descriptor: desc, spaceURI: Self.spaceURI, recoveryCode: code1)
        #expect(sealed1 != sealed2)
        #expect(sealed1.count == plain.count + DriveSpaceCipher.overhead)
        #expect(try DriveSpaceCipher.openBlock(sealed1, remoteKey: rkey1, descriptor: desc, spaceURI: Self.spaceURI, recoveryCode: code1) == plain)

        #expect(throws: DriveError.invalidCode) {
            _ = try DriveSpaceCipher.openBlock(sealed1, remoteKey: rkey1, descriptor: desc, spaceURI: Self.spaceURI, recoveryCode: code2)
        }
        #expect(throws: DriveError.invalidCode) {
            _ = try DriveSpaceCipher.openBlock(sealed1, remoteKey: String(repeating: "0", count: 64), descriptor: desc, spaceURI: Self.spaceURI, recoveryCode: code1)
        }
        // Reject v3 server-assisted recovery codes (non-V2).
        #expect(throws: DriveError.invalidCode) {
            _ = try DriveSpaceCipher.makeDescriptor(spaceURI: Self.spaceURI, recoveryCode: "LAB3-AAAA-BBBB-CCCC")
        }
    }

    @Test func encryptedSpaceRoundTripHidesPlaintextAndEnforcesLock() async throws {
        let server = MockEncryptedSpaceServer()
        let ownerStore = InMemoryDriveVaultKeyStore()
        let code = try DriveSpaceCipher.generateRecoveryCode()
        let storage = server.makeStorage(vaultStore: ownerStore)

        try await storage.initializeEncryption(recoveryCode: code)
        #expect(try await storage.isEncrypted())

        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("ATD-EncTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }

        let secretFilename = "SuperSecretBlueprint.bin"
        let secretMarker = Data("TOP-SECRET-MARKER-9876543210".utf8)
        var payload = Data(repeating: 0x41, count: DriveFormat.blockSize + 123)
        payload.replaceSubrange(10..<(10 + secretMarker.count), with: secretMarker)
        let fileURL = temp.appendingPathComponent(secretFilename)
        try payload.write(to: fileURL)

        let base = try await storage.load()
        let imported = try await DriveFiles.importItems([fileURL], into: nil, catalog: base, storage: storage)
        guard let itemID = imported.selection.first,
              let item = imported.catalog.items[itemID],
              let version = item.current
        else {
            Issue.record("Missing imported item")
            return
        }

        // Verify raw server records contain format 2, no plaintext digests, no filenames, and no marker bytes.
        let latest = await server.latest()
        #expect(latest != nil)
        if let latest, case .object(let fields) = try latest.value.toData() {
            #expect(fields["format"]?.intValue == 2)
        }
        let rawBlockKeys = await server.rawCreatedKeys.filter { $0.collection == SpaceDriveStorage.blockCollection }.map(\.key)
        for plainKey in version.blocks ?? [] {
            #expect(!rawBlockKeys.contains(plainKey))
        }
        for json in try await server.allRawJSONStrings() {
            #expect(!json.contains(secretFilename))
            #expect(!json.contains("TOP-SECRET-MARKER"))
        }
        for rawBytes in try await server.allRawBytes() {
            #expect(rawBytes.range(of: secretMarker) == nil)
        }

        // Folder + rename + version + Trash round trip.
        var draft = imported.catalog
        let folderID = try draft.createFolder(named: "PrivateFolder", parent: nil)
        try draft.move([itemID], into: folderID)
        try draft.rename(itemID, to: "RenamedSecret.bin")
        let moved = try await storage.save(draft)
        var updatedPayload = payload
        updatedPayload.append(0x7F)
        try updatedPayload.write(to: fileURL)
        let versioned = try await DriveFiles.importItems([fileURL], into: folderID, catalog: moved, storage: storage, replacing: itemID)
        var trashDraft = versioned.catalog
        try trashDraft.trash([itemID])
        let trashed = try await storage.save(trashDraft)
        var restoreDraft = trashed
        try restoreDraft.restore([itemID])
        let restored = try await storage.save(restoreDraft)

        // Fresh device without key must fail closed with vaultLocked.
        let secondStore = InMemoryDriveVaultKeyStore()
        let secondStorage = server.makeStorage(vaultStore: secondStore)
        await #expect(throws: DriveError.vaultLocked) {
            _ = try await secondStorage.load()
        }
        let wrongCode = try DriveSpaceCipher.generateRecoveryCode()
        await #expect(throws: DriveError.invalidCode) {
            try await secondStorage.unlock(with: wrongCode)
        }
        try await secondStorage.unlock(with: code)
        let loaded = try await secondStorage.load()
        #expect(loaded == restored)
        let fetched = loaded.items[itemID]
        #expect(fetched?.name == "RenamedSecret.bin")
        #expect(fetched?.versions.count == 2)
        if let v0 = fetched?.versions[0], let v1 = fetched?.versions[1] {
            #expect(try await DriveFiles.read(v0, from: secondStorage, maximum: payload.count) == payload)
            #expect(try await DriveFiles.read(v1, from: secondStorage, maximum: updatedPayload.count) == updatedPayload)
        }
    }

    @Test func encryptedSpaceRejectsDowngradeToFormatOne() async throws {
        let server = MockEncryptedSpaceServer()
        let store = InMemoryDriveVaultKeyStore()
        let code = try DriveSpaceCipher.generateRecoveryCode()
        let storage = server.makeStorage(vaultStore: store)
        try await storage.initializeEncryption(recoveryCode: code)

        // Inject a rogue format:1 revision at 000000000001.
        let fakeDigest = String(repeating: "a", count: 64)
        await server.inject(SpaceDriveStorage.revisionCollection, SpaceDriveStorage.revisionKey(1), ATProtocolUnknown(data: .object([
            "$type": .string(SpaceDriveStorage.revisionCollection),
            "format": .integer(1),
            "revision": .integer(1),
            "blocks": .array([.string(fakeDigest)]),
        ])))
        await #expect(throws: DriveError.invalidData) {
            _ = try await storage.load()
        }

        // Inject a rogue plaintext block where encrypted block is expected.
        let plain = Data("spoofed".utf8)
        let plainDigest = DriveFormat.digest(plain)
        let desc = try #require(try await storage.encryptionDescriptor())
        let remoteKey = try DriveSpaceCipher.remoteBlockKey(plainDigest: plainDigest, descriptor: desc, spaceURI: server.defaultSpaceURI, recoveryCode: code)
        await server.inject(SpaceDriveStorage.blockCollection, remoteKey, ATProtocolUnknown(data: .object([
            "$type": .string(SpaceDriveStorage.blockCollection),
            "data": .bytes(Bytes(data: plain)),
        ])))
        await #expect(throws: DriveError.invalidBlock) {
            _ = try await storage.get(plainDigest)
        }
    }

    /// The host is the party encryption protects against, so its silence about
    /// `vault/self` must never turn a known encrypted drive into a plaintext one.
    @Test func hostHidingTheVaultCannotTriggerPlaintextWrites() async throws {
        let server = MockEncryptedSpaceServer()
        let store = InMemoryDriveVaultKeyStore()
        let code = try DriveSpaceCipher.generateRecoveryCode()
        try await server.makeStorage(vaultStore: store).initializeEncryption(recoveryCode: code)
        await server.hideVault()

        let secret = Data("must never reach the host".utf8)
        for locked in [false, true] {
            if locked { try store.removeRecoveryCode(for: server.defaultSpaceURI) }
            let relaunched = server.makeStorage(vaultStore: store)
            await #expect(throws: (any Error).self) { _ = try await relaunched.load() }
            await #expect(throws: (any Error).self) {
                try await relaunched.put(secret, key: DriveFormat.digest(secret))
            }
            await #expect(throws: (any Error).self) {
                try await relaunched.commit(DriveCatalog().nextRevision(), replacing: 0)
            }
        }
        #expect(try await server.allRawBytes().allSatisfy { $0.range(of: secret) == nil })
    }

    @Test func interruptedUpgradeFinishesOnTheNextLoad() async throws {
        let server = MockEncryptedSpaceServer()
        let store = InMemoryDriveVaultKeyStore()
        let storage = server.makeStorage(vaultStore: store)
        let before = try await DriveFiles.text("Keep me", named: "Notes.txt", parent: nil,
                                               catalog: storage.load(), storage: storage).catalog
        let code = try DriveSpaceCipher.generateRecoveryCode()

        // The connection drops after vault/self is stored and before the encrypted revision.
        await server.refuseCreates(in: SpaceDriveStorage.revisionCollection)
        await #expect(throws: (any Error).self) { _ = try await storage.upgradeToEncrypted(recoveryCode: code) }
        #expect(try await server.getVault() != nil)
        await server.refuseCreates(in: nil)

        let resumed = try await server.makeStorage(vaultStore: store).load()
        #expect(resumed.items == before.items)
        #expect(resumed.revision == before.revision + 1)

        // Another Mac only ever sees a complete encrypted drive.
        let other = server.makeStorage(vaultStore: InMemoryDriveVaultKeyStore())
        try await other.unlock(with: code)
        #expect(try await other.load() == resumed)
    }

    @Test func plaintextSpaceUpgradesInPlaceToLabyrinthEncryption() async throws {
        let server = MockEncryptedSpaceServer()
        let store = InMemoryDriveVaultKeyStore()
        let storage = server.makeStorage(vaultStore: store)

        let initial = try await storage.load()
        let created = try await DriveFiles.text("Plaintext before upgrade", named: "Legacy.txt", parent: nil, catalog: initial, storage: storage)
        guard let itemID = created.selection.first else {
            Issue.record("Missing legacy item")
            return
        }
        let v2 = try await DriveFiles.text("Updated before upgrade", named: "Legacy.txt", parent: nil, catalog: created.catalog, storage: storage, replacing: itemID)
        var trashDraft = v2.catalog
        let trashedFile = try await DriveFiles.text("In trash", named: "Old.txt", parent: nil, catalog: trashDraft, storage: storage)
        guard let trashedID = trashedFile.selection.first else {
            Issue.record("Missing trashed item")
            return
        }
        trashDraft = trashedFile.catalog
        try trashDraft.trash([trashedID])
        let beforeUpgrade = try await storage.save(trashDraft)
        #expect(try await storage.isEncrypted() == false)

        let code = try DriveSpaceCipher.generateRecoveryCode()
        let upgraded = try await storage.upgradeToEncrypted(recoveryCode: code)
        #expect(upgraded.revision == beforeUpgrade.revision + 1)
        #expect(try await storage.isEncrypted())

        // Fresh reader must need the recovery code and then read every version + trashed file cleanly.
        let readerStore = InMemoryDriveVaultKeyStore()
        let reader = server.makeStorage(vaultStore: readerStore)
        await #expect(throws: DriveError.vaultLocked) {
            _ = try await reader.load()
        }
        try await reader.unlock(with: code)
        let loaded = try await reader.load()
        #expect(loaded == upgraded)
        #expect(loaded.items[itemID]?.versions.count == 2)
        if let firstV = loaded.items[itemID]?.versions[0],
           let secondV = loaded.items[itemID]?.versions[1],
           let trashV = loaded.items[trashedID]?.current {
            #expect(try await DriveFiles.read(firstV, from: reader, maximum: 256) == Data("Plaintext before upgrade".utf8))
            #expect(try await DriveFiles.read(secondV, from: reader, maximum: 256) == Data("Updated before upgrade".utf8))
            #expect(try await DriveFiles.read(trashV, from: reader, maximum: 256) == Data("In trash".utf8))
        }
    }

    @Test func finderEngineAndBackgroundRunnerSurfaceVaultLockedAndHydrateAfterUnlock() async throws {
        let server = MockEncryptedSpaceServer()
        let ownerStore = InMemoryDriveVaultKeyStore()
        let ownerStorage = server.makeStorage(vaultStore: ownerStore)
        let code = try DriveSpaceCipher.generateRecoveryCode()
        try await ownerStorage.initializeEncryption(recoveryCode: code)

        let base = try await ownerStorage.load()
        let added = try await DriveFiles.text("Encrypted cloud Finder note", named: "SecretFinder.txt", parent: nil, catalog: base, storage: ownerStorage)
        let itemID = try #require(added.selection.first)

        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("ATD-EncFP-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }

        let configStore = DriveSharedConfigStore(root: temp.appendingPathComponent("SyncState"))
        let accountDID = "did:plc:alice-\(UUID().uuidString.lowercased())"
        try await configStore.saveAccounts([DrivePersistedAccountRecord(id: accountDID, handle: "alice.test", authMode: "publicOAuth")])
        try await configStore.saveConfig(DriveFinderConfig(enabledAccountDIDs: [accountDID], accountHandles: [accountDID: "alice.test"], localDriveEnabled: false, backgroundSyncEnabled: true, showMenuBarExtra: false, syncPaused: false, pollIntervalSeconds: 60))

        let sharedClientStore = InMemoryDriveVaultKeyStore()
        let clientStorage = server.makeStorage(vaultStore: sharedClientStore)
        let domainID = DriveDomainDescriptor.domainRawID(forAccountDID: accountDID)
        let replica = DriveReplica(root: temp.appendingPathComponent("Offline"), account: accountDID)
        let stateStore = DriveDomainStateStore(domainID: domainID, root: configStore.root)

        let runner = DriveBackgroundSyncRunner(
            configStore: configStore,
            offlineRoot: temp.appendingPathComponent("Offline"),
            locksRoot: temp.appendingPathComponent("Locks"),
            storageFactory: { _ in clientStorage },
            signalDomain: { _ in }
        )

        // While locked, background runner records .vaultLocked health state.
        let lockedStatuses = await runner.syncAll(force: true)
        #expect(lockedStatuses.first?.state == .vaultLocked)

        // Engine maps vaultLocked to NSFileProviderError.notAuthenticated.
        let engine = DriveFileProviderEngine(
            domainID: domainID,
            displayName: "My Drive - alice.test",
            backend: .cloud(
                accountDID: accountDID,
                replica: replica,
                remoteProvider: { clientStorage },
                remoteLockURL: temp.appendingPathComponent("Locks/remote.lock")
            ),
            stateStore: stateStore,
            configStore: configStore,
            onNotifyChange: { _, _ in }
        )
        let mapped = await engine.mapToFileProviderError(DriveError.vaultLocked) as? NSFileProviderError
        #expect(mapped?.code == .notAuthenticated)

        // Unlocking resumes background sync and enables on-demand decryption via fetchContents.
        try await clientStorage.unlock(with: code)
        let unlockedStatuses = await runner.syncAll(force: true)
        #expect(unlockedStatuses.first?.state == .upToDate)

        let fetched = try await engine.fetchContents(
            for: NSFileProviderItemIdentifier(itemID.uuidString.lowercased()),
            requestedVersion: nil,
            destinationDirectory: temp.appendingPathComponent("Fetch"),
            progress: Progress()
        )
        let content = try Data(contentsOf: fetched.url)
        #expect(content == Data("Encrypted cloud Finder note".utf8))
    }

    @Test func keychainWritesAlwaysTargetDataProtectionWithDeviceOnlyAccessibilityAndAccessGroup() throws {
        let backend = MockDriveKeychainBackend()
        let accessGroup = "44U2ZPNQPK.blue.catbird.atprotodrive"
        let store = KeychainDriveVaultKeyStore(accessGroup: accessGroup, backend: backend)
        let markStore = KeychainDriveV3MarkStore(accessGroup: accessGroup, backend: backend)
        let code = try DriveSpaceCipher.generateRecoveryCode()
        let mark = DriveV3Mark(sequence: 7, digest: Data([1, 2, 3, 4]))

        try store.setRecoveryCode(code, for: Self.spaceURI)
        try store.setVaultState(.encrypted, for: Self.spaceURI)
        try markStore.setMark(mark, for: Self.spaceURI)

        let addOps = backend.recordedOperations.filter { $0.kind == .add }
        #expect(addOps.count == 3)
        for op in addOps {
            #expect(op.dataProtection == true)
            #expect(op.accessGroup == accessGroup)
            #expect(op.accessible == (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String))
        }
        #expect(backend.dataProtectionItem(service: KeychainDriveVaultKeyStore.service, account: Self.spaceURI, accessGroup: accessGroup) == Data(code.utf8))
        #expect(backend.dataProtectionItem(service: KeychainDriveVaultKeyStore.stateService, account: Self.spaceURI, accessGroup: accessGroup) == Data("encrypted".utf8))
        #expect(backend.dataProtectionItem(service: KeychainDriveV3MarkStore.service, account: Self.spaceURI, accessGroup: accessGroup) != nil)
        #expect(backend.legacyItemCount == 0)
    }

    @Test func lazyMigrationPromotesLegacyItemsWriteBeforeDeleteAndNeverDowngrades() throws {
        let backend = MockDriveKeychainBackend()
        let accessGroup = "44U2ZPNQPK.blue.catbird.atprotodrive"
        let store = KeychainDriveVaultKeyStore(accessGroup: accessGroup, backend: backend)
        let markStore = KeychainDriveV3MarkStore(accessGroup: accessGroup, backend: backend)
        let legacyCode = try DriveSpaceCipher.generateRecoveryCode()
        let legacyMark = DriveV3Mark(sequence: 4, digest: Data([9, 8, 7]))
        let encodedMark = try JSONEncoder().encode(legacyMark)

        // Seed legacy login.keychain-db items without kSecUseDataProtectionKeychain.
        backend.seedLegacy(service: KeychainDriveVaultKeyStore.service, account: Self.spaceURI, accessGroup: accessGroup, data: Data(legacyCode.utf8))
        backend.seedLegacy(service: KeychainDriveVaultKeyStore.stateService, account: Self.spaceURI, accessGroup: accessGroup, data: Data("encrypted".utf8))
        backend.seedLegacy(service: KeychainDriveV3MarkStore.service, account: Self.spaceURI, accessGroup: accessGroup, data: encodedMark)

        // First read promotes recovery code: read DP (miss) -> read legacy (hit) -> write DP -> delete legacy.
        let readCode = try store.recoveryCode(for: Self.spaceURI)
        #expect(readCode == legacyCode)
        #expect(backend.dataProtectionItem(service: KeychainDriveVaultKeyStore.service, account: Self.spaceURI, accessGroup: accessGroup) == Data(legacyCode.utf8))
        #expect(backend.legacyItem(service: KeychainDriveVaultKeyStore.service, account: Self.spaceURI, accessGroup: accessGroup) == nil)

        let codeOps = backend.recordedOperations.filter { $0.service == KeychainDriveVaultKeyStore.service }
        let writeIndex = try #require(codeOps.firstIndex(where: { $0.kind == .add && $0.dataProtection }))
        let legacyDeleteIndex = try #require(codeOps.firstIndex(where: { $0.kind == .delete && !$0.dataProtection }))
        #expect(writeIndex < legacyDeleteIndex)

        // Vault state and V3 mark also lazily promote on first read.
        #expect(try store.vaultState(for: Self.spaceURI) == .encrypted)
        #expect(try markStore.mark(for: Self.spaceURI) == legacyMark)
        #expect(backend.legacyItemCount == 0)

        // Subsequent read hits Data Protection Keychain directly and never consults legacy Keychain.
        let staleLegacyCode = try DriveSpaceCipher.generateRecoveryCode()
        backend.seedLegacy(service: KeychainDriveVaultKeyStore.service, account: Self.spaceURI, accessGroup: accessGroup, data: Data(staleLegacyCode.utf8))
        backend.clearRecordedOperations()
        #expect(try store.recoveryCode(for: Self.spaceURI) == legacyCode)
        #expect(backend.recordedOperations.allSatisfy { $0.dataProtection })
    }

    /// Uses the real Keychain with made-up items, because the fake one cannot show how macOS reads a query.
    @Test(.enabled(if: DriveSharedContainer.keychainAccessGroup != nil, "Needs a build signed for the Keychain group"))
    func theRealKeychainKeepsWhatWasSaved() throws {
        let store = KeychainDriveVaultKeyStore(), marks = KeychainDriveV3MarkStore()
        let space = "test://\(UUID().uuidString)"
        defer {
            try? store.removeRecoveryCode(for: space)
            try? store.setVaultState(nil, for: space)
            try? marks.setMark(nil, for: space)
        }
        let code = try DriveSpaceCipher.generateRecoveryCode()
        let mark = DriveV3Mark(sequence: 2, digest: Data([1, 2]))

        try store.setRecoveryCode(code, for: space)
        try store.setVaultState(.encrypted, for: space)
        try marks.setMark(mark, for: space)

        #expect(try KeychainDriveVaultKeyStore().recoveryCode(for: space) == code)
        #expect(try KeychainDriveVaultKeyStore().vaultState(for: space) == .encrypted)
        #expect(try KeychainDriveV3MarkStore().mark(for: space) == mark)

        try store.removeRecoveryCode(for: space)
        #expect(try store.recoveryCode(for: space) == nil)
    }

    @Test func writingToDataProtectionRemovesStaleLegacyCopy() throws {
        let backend = MockDriveKeychainBackend()
        let accessGroup = "44U2ZPNQPK.blue.catbird.atprotodrive"
        let store = KeychainDriveVaultKeyStore(accessGroup: accessGroup, backend: backend)
        let markStore = KeychainDriveV3MarkStore(accessGroup: accessGroup, backend: backend)
        let staleCode = try DriveSpaceCipher.generateRecoveryCode()
        let freshCode = try DriveSpaceCipher.generateRecoveryCode()
        let freshMark = DriveV3Mark(sequence: 9, digest: Data([9, 8, 7]))

        backend.seedLegacy(service: KeychainDriveVaultKeyStore.service, account: Self.spaceURI, accessGroup: accessGroup, data: Data(staleCode.utf8))
        backend.seedLegacy(service: KeychainDriveVaultKeyStore.stateService, account: Self.spaceURI, accessGroup: accessGroup, data: Data("upgrading".utf8))
        backend.seedLegacy(service: KeychainDriveV3MarkStore.service, account: Self.spaceURI, accessGroup: accessGroup, data: Data([0]))

        try store.setRecoveryCode(freshCode, for: Self.spaceURI)
        try store.setVaultState(.encrypted, for: Self.spaceURI)
        try markStore.setMark(freshMark, for: Self.spaceURI)

        #expect(backend.legacyItemCount == 0)
        #expect(try store.recoveryCode(for: Self.spaceURI) == freshCode)
        #expect(try store.vaultState(for: Self.spaceURI) == .encrypted)
        #expect(try markStore.mark(for: Self.spaceURI) == freshMark)
    }

    @Test func lazyMigrationLeavesLegacyItemIntactWhenDataProtectionWriteFails() throws {
        let backend = MockDriveKeychainBackend()
        let accessGroup = "44U2ZPNQPK.blue.catbird.atprotodrive"
        let store = KeychainDriveVaultKeyStore(accessGroup: accessGroup, backend: backend)
        let legacyCode = try DriveSpaceCipher.generateRecoveryCode()

        backend.seedLegacy(service: KeychainDriveVaultKeyStore.service, account: Self.spaceURI, accessGroup: accessGroup, data: Data(legacyCode.utf8))
        backend.nextAddStatus = errSecMissingEntitlement

        #expect(throws: DriveKeychainError.entitlementMissing(errSecMissingEntitlement)) {
            _ = try store.recoveryCode(for: Self.spaceURI)
        }
        // Legacy item must still be present and untouched.
        #expect(backend.legacyItem(service: KeychainDriveVaultKeyStore.service, account: Self.spaceURI, accessGroup: accessGroup) == Data(legacyCode.utf8))
        #expect(backend.dataProtectionItem(service: KeychainDriveVaultKeyStore.service, account: Self.spaceURI, accessGroup: accessGroup) == nil)
    }

    @Test func dualStoreDeletionClearsBothKeychainsAndRemoveAllPreservesStateAndMarks() throws {
        let backend = MockDriveKeychainBackend()
        let accessGroup = "44U2ZPNQPK.blue.catbird.atprotodrive"
        let store = KeychainDriveVaultKeyStore(accessGroup: accessGroup, backend: backend)
        let markStore = KeychainDriveV3MarkStore(accessGroup: accessGroup, backend: backend)
        let code1 = try DriveSpaceCipher.generateRecoveryCode()
        let code2 = try DriveSpaceCipher.generateRecoveryCode()
        let mark = DriveV3Mark(sequence: 3, digest: Data([4, 5, 6]))

        // Seed both stores for spaceURI and otherURI.
        try store.setRecoveryCode(code1, for: Self.spaceURI)
        backend.seedLegacy(service: KeychainDriveVaultKeyStore.service, account: Self.spaceURI, accessGroup: accessGroup, data: Data(code1.utf8))
        try store.setVaultState(.encrypted, for: Self.spaceURI)
        try markStore.setMark(mark, for: Self.spaceURI)

        try store.removeRecoveryCode(for: Self.spaceURI)
        #expect(backend.dataProtectionItem(service: KeychainDriveVaultKeyStore.service, account: Self.spaceURI, accessGroup: accessGroup) == nil)
        #expect(backend.legacyItem(service: KeychainDriveVaultKeyStore.service, account: Self.spaceURI, accessGroup: accessGroup) == nil)
        #expect(try store.recoveryCode(for: Self.spaceURI) == nil)

        // Seed multiple items across both stores and verify removeAllRecoveryCodes purges only vault.v2.
        try store.setRecoveryCode(code1, for: Self.spaceURI)
        try store.setRecoveryCode(code2, for: Self.otherURI)
        backend.seedLegacy(service: KeychainDriveVaultKeyStore.service, account: Self.spaceURI, accessGroup: accessGroup, data: Data(code1.utf8))
        backend.seedLegacy(service: KeychainDriveVaultKeyStore.service, account: Self.otherURI, accessGroup: accessGroup, data: Data(code2.utf8))

        try store.removeAllRecoveryCodes()
        #expect(try store.recoveryCode(for: Self.spaceURI) == nil)
        #expect(try store.recoveryCode(for: Self.otherURI) == nil)
        #expect(backend.legacyItemCount == 0)
        // Non-secret vault state and V3 anti-rollback marks must survive.
        #expect(try store.vaultState(for: Self.spaceURI) == .encrypted)
        #expect(try markStore.mark(for: Self.spaceURI) == mark)
    }

    @Test func recoveryCodeThrowsTypedKeychainErrorsAndSpaceDriveStorageDoesNotMaskThemAsVaultLocked() async throws {
        let backend = MockDriveKeychainBackend()
        let accessGroup = "44U2ZPNQPK.blue.catbird.atprotodrive"
        let store = KeychainDriveVaultKeyStore(accessGroup: accessGroup, backend: backend)

        // Missing item in both stores returns nil.
        #expect(try store.recoveryCode(for: Self.spaceURI) == nil)

        // Locked Keychain throws DriveKeychainError.locked instead of nil.
        backend.nextCopyMatchingStatus = errSecInteractionNotAllowed
        #expect(throws: DriveKeychainError.locked(errSecInteractionNotAllowed)) {
            _ = try store.recoveryCode(for: Self.spaceURI)
        }

        // Auth failure throws DriveKeychainError.authenticationFailed.
        backend.nextCopyMatchingStatus = errSecAuthFailed
        #expect(throws: DriveKeychainError.authenticationFailed(errSecAuthFailed)) {
            _ = try store.recoveryCode(for: Self.spaceURI)
        }

        // Missing entitlement throws DriveKeychainError.entitlementMissing.
        backend.nextCopyMatchingStatus = errSecMissingEntitlement
        #expect(throws: DriveKeychainError.entitlementMissing(errSecMissingEntitlement)) {
            _ = try store.recoveryCode(for: Self.spaceURI)
        }

        // Corrupt UTF-8 payload throws DriveKeychainError.invalidPayload.
        backend.seedDataProtection(service: KeychainDriveVaultKeyStore.service, account: Self.spaceURI, accessGroup: accessGroup, data: Data([0xFF, 0xFE]))
        #expect(throws: DriveKeychainError.invalidPayload) {
            _ = try store.recoveryCode(for: Self.spaceURI)
        }

        // SpaceDriveStorage propagates DriveKeychainError instead of misclassifying as DriveError.vaultLocked.
        let server = MockEncryptedSpaceServer()
        let ownerStore = InMemoryDriveVaultKeyStore()
        let code = try DriveSpaceCipher.generateRecoveryCode()
        try await server.makeStorage(vaultStore: ownerStore).initializeEncryption(recoveryCode: code)

        let failingStore = InMemoryDriveVaultKeyStore()
        failingStore.setRecoveryCodeErrorForTesting(DriveKeychainError.locked(errSecInteractionNotAllowed))
        let storage = server.makeStorage(vaultStore: failingStore)
        await #expect(throws: DriveKeychainError.locked(errSecInteractionNotAllowed)) {
            _ = try await storage.load()
        }
        #expect(throws: DriveKeychainError.locked(errSecInteractionNotAllowed)) {
            _ = try storage.storedRecoveryCode()
        }
    }

    @Test func finderEngineAndBackgroundRunnerFailClosedWhenLockedEvenWithStaleReplica() async throws {
        let server = MockEncryptedSpaceServer()
        let accountDID = "did:plc:alice-\(UUID().uuidString.lowercased())"
        let spaceURI = try SpaceDriveStorage.personalSpaceURI(forAccountDID: accountDID)
        let sharedStore = InMemoryDriveVaultKeyStore()
        let storage = server.makeStorage(spaceURI: spaceURI, vaultStore: sharedStore)
        let code = try DriveSpaceCipher.generateRecoveryCode()
        try await storage.initializeEncryption(recoveryCode: code)

        let base = try await storage.load()
        let added = try await DriveFiles.text("Cached plaintext block", named: "Confidential.txt", parent: nil, catalog: base, storage: storage)
        let itemID = try #require(added.selection.first)

        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("ATD-LockFailClosed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }

        let offlineRoot = temp.appendingPathComponent("Offline")
        let locksRoot = temp.appendingPathComponent("Locks")
        let configStore = DriveSharedConfigStore(root: temp.appendingPathComponent("SyncState"))
        try await configStore.saveAccounts([DrivePersistedAccountRecord(id: accountDID, handle: "alice.test", authMode: "publicOAuth")])
        try await configStore.saveConfig(DriveFinderConfig(
            enabledAccountDIDs: [accountDID],
            accountHandles: [accountDID: "alice.test"],
            localDriveEnabled: false,
            backgroundSyncEnabled: true,
            showMenuBarExtra: false,
            syncPaused: false,
            pollIntervalSeconds: 60
        ))

        let replica = DriveReplica(root: offlineRoot, account: accountDID)
        _ = try await replica.sync(with: storage, owner: accountDID, enable: true, downloadAllBlocks: true)
        #expect(try await replica.snapshot() != nil)

        // Remove recovery code from vaultStore while leaving the stale plaintext replica on disk.
        try storage.lockLocally()
        #expect(try sharedStore.vaultState(for: spaceURI) == .encrypted)
        #expect(try sharedStore.recoveryCode(for: spaceURI) == nil)

        let domainID = DriveDomainDescriptor.domainRawID(forAccountDID: accountDID)
        let stateStore = DriveDomainStateStore(domainID: domainID, root: configStore.root)
        let engine = DriveFileProviderEngine(
            domainID: domainID,
            displayName: "My Drive - alice.test",
            backend: .cloud(
                accountDID: accountDID,
                replica: replica,
                remoteProvider: { storage },
                remoteLockURL: DriveCrossProcessLock.remoteLockURL(forAccountDID: accountDID, locksRoot: locksRoot)
            ),
            stateStore: stateStore,
            configStore: configStore,
            vaultStore: sharedStore,
            onNotifyChange: { _, _ in }
        )

        let fpItemID = NSFileProviderItemIdentifier(itemID.uuidString.lowercased())
        await #expect(throws: DriveError.vaultLocked) {
            _ = try await engine.loadLocalSnapshot()
        }
        await #expect(throws: DriveError.vaultLocked) {
            _ = try await engine.item(for: fpItemID)
        }
        await #expect(throws: DriveError.vaultLocked) {
            _ = try await engine.enumerateItems(container: .workingSet)
        }
        await #expect(throws: DriveError.vaultLocked) {
            _ = try await engine.fetchContents(for: fpItemID, destinationDirectory: temp.appendingPathComponent("Fetch"))
        }
        await #expect(throws: DriveError.vaultLocked) {
            _ = try await engine.fetchThumbnail(for: fpItemID, requestedSize: CGSize(width: 128, height: 128))
        }
        await #expect(throws: DriveError.vaultLocked) {
            _ = try await engine.syncWithRemote(force: false)
        }
        let mapped = await engine.mapToFileProviderError(DriveError.vaultLocked) as? NSFileProviderError
        #expect(mapped?.code == .notAuthenticated)

        let runner = DriveBackgroundSyncRunner(
            configStore: configStore,
            offlineRoot: offlineRoot,
            locksRoot: locksRoot,
            vaultStore: sharedStore,
            storageFactory: { _ in storage },
            signalDomain: { _ in }
        )
        let unpausedStatuses = await runner.syncAll(force: false)
        #expect(unpausedStatuses.first?.state == .vaultLocked)

        // Even when sync is paused, runner must fail closed and never read the stale replica.
        _ = try await configStore.updateConfig { $0.syncPaused = true }
        let pausedStatuses = await runner.syncAll(force: false)
        #expect(pausedStatuses.first?.state == .vaultLocked)
    }

    @MainActor @Test func lockVaultLocallyPurgesReplicaPreviewsThumbnailsDomainStateAndBlocksReload() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("ATD-LockPurge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }

        let accountDID = "did:plc:alice-\(UUID().uuidString.lowercased())"
        let spaceURI = try SpaceDriveStorage.personalSpaceURI(forAccountDID: accountDID)
        let server = MockEncryptedSpaceServer()
        let vaultStore = InMemoryDriveVaultKeyStore()
        let storage = server.makeStorage(spaceURI: spaceURI, vaultStore: vaultStore)
        let code = try DriveSpaceCipher.generateRecoveryCode()
        try await storage.initializeEncryption(recoveryCode: code)

        // Minimal valid 1x1 PNG for thumbnail cache verification.
        let oneByOnePNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+X2dIAAAAASUVORK5CYII=")!
        let pngURL = temp.appendingPathComponent("secret.png")
        try oneByOnePNG.write(to: pngURL)

        let base = try await storage.load()
        let added = try await DriveFiles.importItems([pngURL], into: nil, catalog: base, storage: storage)
        let itemID = try #require(added.selection.first)

        let library = DriveLibrary(root: temp.appendingPathComponent("Library"), isSample: true)
        let replica = library.replica(for: accountDID)
        _ = try await replica.sync(with: storage, owner: accountDID, enable: true, downloadAllBlocks: true)

        let locksRoot = temp.appendingPathComponent("Locks")
        let syncStateRoot = temp.appendingPathComponent("SyncState")
        let configStore = DriveSharedConfigStore(root: syncStateRoot)
        let domainID = DriveDomainDescriptor.domainRawID(forAccountDID: accountDID)
        let stateStore = DriveDomainStateStore(domainID: domainID, root: syncStateRoot)
        let stamp = DriveItemStamp(
            parentRawID: NSFileProviderItemIdentifier.rootContainer.rawValue,
            name: "secret.png",
            contentVersion: Data("v1".utf8),
            metadataVersion: Data("m1".utf8),
            isTrashed: false,
            isFolder: false,
            isHidden: false
        )
        try await stateStore.recordSnapshot(generation: 1, items: [itemID: stamp])
        #expect(await stateStore.snapshot(forGeneration: 1) != nil)

        let client = await ATProtoClient(baseURL: try #require(URL(string: "https://example.invalid")))
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: client))
        let credentials = SpaceCredentialManager(client: client, resolver: resolver)
        let account = AccountStore.Account(
            id: accountDID,
            handle: "alice.test",
            client: client,
            credentials: credentials,
            authMode: .publicOAuth
        )

        let finderController = DriveFinderController(library: library, configStore: configStore, isDisabled: true)
        let browser = DriveBrowser(
            storage: storage,
            library: library,
            account: account,
            queue: .inMemory(),
            locksRoot: locksRoot,
            syncStateRoot: syncStateRoot
        )
        browser.onVaultLocked = { did in
            guard let did else { return }
            await finderController.handleVaultLocked(did: did)
        }
        defer { browser.clearPreview() }

        await browser.load(synchronize: false)
        #expect(browser.loaded)
        #expect(!browser.vaultLocked)
        #expect(browser.offlineStatus != nil)

        let item = try #require(browser.catalog.items[itemID])
        browser.selection = [itemID]
        #expect(browser.quickLook(item))
        #expect(browser.busy == nil)
        let previewDeadline = ContinuousClock.now + .seconds(5)
        while browser.isPreparingPreview && ContinuousClock.now < previewDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let previewDir = try #require(browser.previewDirectory)
        #expect(FileManager.default.fileExists(atPath: previewDir.path))

        let thumb = try await browser.thumbnails.image(item, from: browser.storage)
        #expect(thumb != nil)
        #expect(await browser.thumbnails.hasCachedImage(for: item))

        let replicaDir = temp.appendingPathComponent("Library/Offline").appendingPathComponent(DriveFormat.digest(Data(accountDID.utf8)))
        #expect(FileManager.default.fileExists(atPath: replicaDir.appendingPathComponent("state.json").path))

        // Lock locally and verify every plaintext artifact is permanently purged.
        let locked = await browser.lockVaultLocally()
        #expect(locked)
        #expect(browser.vaultLocked)
        #expect(!browser.loaded)
        #expect(browser.catalog.items.isEmpty)
        #expect(browser.offlineStatus == nil)
        #expect(!browser.offlineConflict)
        #expect(browser.preview == nil)
        #expect(browser.previewDirectory == nil)
        #expect(try vaultStore.recoveryCode(for: spaceURI) == nil)
        #expect(try vaultStore.vaultState(for: spaceURI) == .encrypted)
        #expect(!FileManager.default.fileExists(atPath: replicaDir.path))
        #expect(!FileManager.default.fileExists(atPath: previewDir.path))
        #expect(!(await browser.thumbnails.hasCachedImage(for: item)))
        #expect(await stateStore.snapshot(forGeneration: 1) == nil)
        #expect(finderController.status(for: accountDID)?.state == .vaultLocked)

        // Even if a stale plaintext replica is artificially placed back on disk, load() must fail closed.
        let separateStore = InMemoryDriveVaultKeyStore()
        let separateStorage = server.makeStorage(spaceURI: spaceURI, vaultStore: separateStore)
        try await separateStorage.unlock(with: code)
        _ = try await replica.sync(with: separateStorage, owner: accountDID, enable: true, downloadAllBlocks: true)
        #expect(try await replica.snapshot() != nil)

        await browser.load(synchronize: false)
        #expect(browser.vaultLocked)
        #expect(!browser.loaded)
        #expect(browser.catalog.items.isEmpty)
        #expect(browser.offlineStatus == nil)

        let relaunched = DriveBrowser(
            storage: storage,
            library: library,
            account: account,
            queue: .inMemory(),
            locksRoot: locksRoot,
            syncStateRoot: syncStateRoot
        )
        await relaunched.load(synchronize: false)
        #expect(relaunched.vaultLocked)
        #expect(!relaunched.loaded)
        #expect(relaunched.catalog.items.isEmpty)

        // Unlocking with the valid recovery code restores access.
        try await storage.unlock(with: code)
        await browser.load(synchronize: false)
        #expect(!browser.vaultLocked)
        #expect(browser.loaded)
        #expect(browser.catalog.items[itemID]?.name == "secret.png")
    }

    @MainActor @Test func lockVaultLocallyProtectsPendingOfflineEditsUntilExplicitlyDiscarded() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("ATD-LockPending-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }

        let accountDID = "did:plc:alice-\(UUID().uuidString.lowercased())"
        let spaceURI = try SpaceDriveStorage.personalSpaceURI(forAccountDID: accountDID)
        let server = MockEncryptedSpaceServer()
        let vaultStore = InMemoryDriveVaultKeyStore()
        let storage = server.makeStorage(spaceURI: spaceURI, vaultStore: vaultStore)
        let code = try DriveSpaceCipher.generateRecoveryCode()
        try await storage.initializeEncryption(recoveryCode: code)

        let initial = try await DriveFiles.text("base", named: "Draft.txt", parent: nil, catalog: storage.load(), storage: storage)
        let itemID = try #require(initial.selection.first)

        let library = DriveLibrary(root: temp.appendingPathComponent("Library"), isSample: true)
        let replica = library.replica(for: accountDID)
        let synced = try await replica.sync(with: storage, owner: accountDID, enable: true, downloadAllBlocks: true)
        _ = try await DriveFiles.text("unsynced edit", named: "Draft.txt", parent: nil, catalog: synced.catalog, storage: replica, replacing: itemID)
        #expect(!(try await replica.pendingItemIDs().isEmpty))

        await #expect(throws: DriveError.pendingChanges) {
            try await replica.purgePermanently(discardingPendingEdits: false)
        }

        let client = await ATProtoClient(baseURL: try #require(URL(string: "https://example.invalid")))
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: client))
        let credentials = SpaceCredentialManager(client: client, resolver: resolver)
        let account = AccountStore.Account(
            id: accountDID,
            handle: "alice.test",
            client: client,
            credentials: credentials,
            authMode: .publicOAuth
        )
        let browser = DriveBrowser(
            storage: storage,
            library: library,
            account: account,
            queue: .inMemory(),
            locksRoot: temp.appendingPathComponent("Locks"),
            syncStateRoot: temp.appendingPathComponent("SyncState")
        )
        await browser.load(synchronize: false)
        #expect(browser.loaded)
        #expect(await browser.hasPendingOfflineEdits())

        // Without explicit discard confirmation, locking must refuse and preserve edits + Keychain code.
        let blocked = await browser.lockVaultLocally()
        #expect(!blocked)
        #expect(!browser.vaultLocked)
        #expect(browser.loaded)
        #expect(browser.problem != nil)
        #expect(try vaultStore.recoveryCode(for: spaceURI) != nil)
        #expect(try await replica.snapshot()?.status.pending == true)

        // With explicit discard confirmation, locking purges the replica and removes the Keychain code.
        let forced = await browser.lockVaultLocally(discardingPendingEdits: true)
        #expect(forced)
        #expect(browser.vaultLocked)
        #expect(!browser.loaded)
        #expect(try vaultStore.recoveryCode(for: spaceURI) == nil)
        #expect(try await replica.snapshot() == nil)
    }

    @Test func encryptedSessionCachesRecoveryCodeOnceAndLockLocallyFailsImmediately() async throws {
        final class CountingVaultKeyStore: DriveVaultKeyStore, @unchecked Sendable {
            private let inner = InMemoryDriveVaultKeyStore()
            private let lock = NSLock()
            private var lookups = 0

            var recoveryCodeLookups: Int { lock.withLock { lookups } }

            func vaultState(for spaceURI: String) throws -> DriveVaultState? {
                try inner.vaultState(for: spaceURI)
            }

            func setVaultState(_ state: DriveVaultState?, for spaceURI: String) throws {
                try inner.setVaultState(state, for: spaceURI)
            }

            func recoveryCode(for spaceURI: String) throws -> String? {
                lock.withLock { lookups += 1 }
                return try inner.recoveryCode(for: spaceURI)
            }

            func setRecoveryCode(_ code: String, for spaceURI: String) throws {
                try inner.setRecoveryCode(code, for: spaceURI)
            }

            func removeRecoveryCode(for spaceURI: String) throws {
                try inner.removeRecoveryCode(for: spaceURI)
            }

            func removeAllRecoveryCodes() throws {
                try inner.removeAllRecoveryCodes()
            }
        }

        let server = MockEncryptedSpaceServer()
        let setupStore = InMemoryDriveVaultKeyStore()
        let code = try DriveSpaceCipher.generateRecoveryCode()
        try await server.makeStorage(vaultStore: setupStore).initializeEncryption(recoveryCode: code)

        // Fresh storage instance backed by a store that already holds the recovery code.
        let countingStore = CountingVaultKeyStore()
        try countingStore.setVaultState(.encrypted, for: server.defaultSpaceURI)
        try countingStore.setRecoveryCode(code, for: server.defaultSpaceURI)
        let storage = server.makeStorage(vaultStore: countingStore)

        var blocks: [(key: String, data: Data)] = []
        for index in 0..<8 {
            let data = Data(repeating: UInt8(index + 1), count: 1024)
            let key = DriveFormat.digest(data)
            blocks.append((key: key, data: data))
            try await storage.put(data, key: key)
        }
        for block in blocks {
            let loaded = try await storage.get(block.key)
            #expect(loaded == block.data)
        }
        #expect(countingStore.recoveryCodeLookups == 1)

        // Locking locally clears the in-memory unlock cache immediately.
        try storage.lockLocally()
        await #expect(throws: DriveError.vaultLocked) {
            _ = try await storage.get(blocks[0].key)
        }
        let extra = Data("blocked-write".utf8)
        await #expect(throws: DriveError.vaultLocked) {
            try await storage.put(extra, key: DriveFormat.digest(extra))
        }

        // Unlocking restores access and forgetEncryption clears cached state.
        try await storage.unlock(with: code)
        #expect(try await storage.get(blocks[0].key) == blocks[0].data)
        try storage.forgetEncryption()
        await #expect(throws: DriveError.vaultLocked) {
            _ = try await storage.get(blocks[0].key)
        }
    }

    @Test func upgradeToEncryptedBoundsConcurrencyAndReassemblesByteIdentically() async throws {
        final class ProgressRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [Int64] = []
            func record(_ completed: Int64) { lock.withLock { values.append(completed) } }
            var recorded: [Int64] { lock.withLock { values } }
        }

        let server = MockEncryptedSpaceServer()
        let store = InMemoryDriveVaultKeyStore()
        let storage = server.makeStorage(vaultStore: store)

        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("ATD-UpgradeConc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }

        var payload = Data(capacity: 10 * DriveFormat.blockSize + 77)
        for index in 0..<10 {
            var block = Data(repeating: UInt8(index + 1), count: DriveFormat.blockSize)
            block[0] = UInt8(index)
            payload.append(block)
        }
        payload.append(Data(repeating: 0xCC, count: 77))
        let fileURL = temp.appendingPathComponent("UpgradeTarget.bin")
        try payload.write(to: fileURL)

        let imported = try await DriveFiles.importItems([fileURL], into: nil, catalog: storage.load(), storage: storage)
        let itemID = try #require(imported.selection.first)

        await server.setBlockDelay(.milliseconds(25))
        let progress = ProgressRecorder()
        let code = try DriveSpaceCipher.generateRecoveryCode()
        let upgraded = try await storage.upgradeToEncrypted(recoveryCode: code) { done, _ in
            progress.record(done)
        }

        let peak = await server.peakBlockConcurrency()
        #expect(peak <= DriveBlockRunner.defaultMaxConcurrency)
        #expect(peak > 1)
        #expect(progress.recorded.last == Int64(payload.count))
        #expect(zip(progress.recorded, progress.recorded.dropFirst()).allSatisfy { $0 <= $1 })

        await server.setBlockDelay(nil)
        let reader = server.makeStorage(vaultStore: InMemoryDriveVaultKeyStore())
        try await reader.unlock(with: code)
        let loaded = try await reader.load()
        #expect(loaded == upgraded)
        let version = try #require(loaded.items[itemID]?.current)
        #expect(try await DriveFiles.read(version, from: reader, maximum: payload.count) == payload)
    }

    @Test func invalidateUnlockedCacheEvictsCachedRecoveryCodeAfterExternalLock() async throws {
        let server = MockEncryptedSpaceServer()
        let store = InMemoryDriveVaultKeyStore()
        let spaceURI = "at://did:plc:alice-\(UUID().uuidString.lowercased())/blue.catbird.space.definition/personal"
        let storage = server.makeStorage(spaceURI: spaceURI, vaultStore: store)
        let code = try DriveSpaceCipher.generateRecoveryCode()
        try await storage.initializeEncryption(recoveryCode: code)
        let saved = try await DriveFiles.text("secret", named: "Note.txt", parent: nil, catalog: storage.load(), storage: storage)
        let blockKey = try #require(saved.catalog.items.values.first?.current?.blocks?.first)

        // Warm the unlocked vault cache.
        _ = try await storage.get(blockKey)

        // Simulate another process removing the Keychain recovery code and evicting the cached storage.
        try store.removeRecoveryCode(for: spaceURI)
        storage.invalidateUnlockedCache()

        await #expect(throws: DriveError.vaultLocked) {
            _ = try await storage.get(blockKey)
        }
    }

    @MainActor @Test func lockVaultLocallyProtectsUnresolvedConflictsUntilExplicitlyDiscarded() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("ATD-LockConflict-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }

        let accountDID = "did:plc:alice-\(UUID().uuidString.lowercased())"
        let spaceURI = try SpaceDriveStorage.personalSpaceURI(forAccountDID: accountDID)
        let server = MockEncryptedSpaceServer()
        let vaultStore = InMemoryDriveVaultKeyStore()
        let storage = server.makeStorage(spaceURI: spaceURI, vaultStore: vaultStore)
        let code = try DriveSpaceCipher.generateRecoveryCode()
        try await storage.initializeEncryption(recoveryCode: code)

        let initial = try await DriveFiles.text("base", named: "Conflict.txt", parent: nil, catalog: storage.load(), storage: storage)
        let itemID = try #require(initial.selection.first)

        let library = DriveLibrary(root: temp.appendingPathComponent("Library"), isSample: true)
        let replica = library.replica(for: accountDID)
        let synced = try await replica.sync(with: storage, owner: accountDID, enable: true, downloadAllBlocks: true)

        // Edit both local replica and remote server to create a per-item conflict (edits becomes nil while conflicts holds the local copy).
        _ = try await DriveFiles.text("local version", named: "Conflict.txt", parent: nil, catalog: synced.catalog, storage: replica, replacing: itemID)
        _ = try await DriveFiles.text("remote version", named: "Conflict.txt", parent: nil, catalog: initial.catalog, storage: storage, replacing: itemID)

        let conflicted = try await replica.sync(with: storage, owner: accountDID)
        #expect(!conflicted.status.pending)
        #expect(conflicted.status.hasConflicts)

        await #expect(throws: DriveError.pendingChanges) {
            try await replica.purgePermanently(discardingPendingEdits: false)
        }

        let client = await ATProtoClient(baseURL: try #require(URL(string: "https://example.invalid")))
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: client))
        let credentials = SpaceCredentialManager(client: client, resolver: resolver)
        let account = AccountStore.Account(
            id: accountDID,
            handle: "alice.test",
            client: client,
            credentials: credentials,
            authMode: .publicOAuth
        )
        let browser = DriveBrowser(
            storage: storage,
            library: library,
            account: account,
            queue: .inMemory(),
            locksRoot: temp.appendingPathComponent("Locks"),
            syncStateRoot: temp.appendingPathComponent("SyncState")
        )
        await browser.load(synchronize: false)
        #expect(browser.loaded)
        #expect(!browser.offlineConflicts.isEmpty)
        #expect(await browser.hasPendingOfflineEdits())

        // Without explicit discard confirmation, locking must refuse and keep conflict copies + Keychain code intact.
        let blocked = await browser.lockVaultLocally(discardingPendingEdits: false)
        #expect(!blocked)
        #expect(!browser.vaultLocked)
        #expect(browser.loaded)
        #expect(browser.problem != nil)
        #expect(try vaultStore.recoveryCode(for: spaceURI) != nil)
        #expect(try await replica.snapshot()?.status.hasConflicts == true)

        // With explicit discard confirmation, locking purges the replica and removes the Keychain code.
        let forced = await browser.lockVaultLocally(discardingPendingEdits: true)
        #expect(forced)
        #expect(browser.vaultLocked)
        #expect(!browser.loaded)
        #expect(try vaultStore.recoveryCode(for: spaceURI) == nil)
        #expect(try await replica.snapshot() == nil)
    }

    @Test func rotateRecoveryCodeReencryptsBlocksUpdatesVaultAndInvalidatesOldCode() async throws {
        let server = MockEncryptedSpaceServer()
        let store = InMemoryDriveVaultKeyStore()
        let storage = server.makeStorage(vaultStore: store)

        let oldCode = try DriveSpaceCipher.generateRecoveryCode()
        try await storage.initializeEncryption(recoveryCode: oldCode)
        let oldDescriptor = try #require(try await storage.encryptionDescriptor())

        let initial = try await storage.load()
        let created = try await DriveFiles.text("Version 1 secret", named: "Secret.txt", parent: nil, catalog: initial, storage: storage)
        let itemID = try #require(created.selection.first)
        let updated = try await DriveFiles.text("Version 2 secret", named: "Secret.txt", parent: nil, catalog: created.catalog, storage: storage, replacing: itemID)
        let trashed = try await DriveFiles.text("Trashed note", named: "Trash.txt", parent: nil, catalog: updated.catalog, storage: storage)
        let trashedID = try #require(trashed.selection.first)
        var draft = trashed.catalog
        try draft.trash([trashedID])
        let beforeRotation = try await storage.save(draft)

        let newCode = try DriveSpaceCipher.generateRecoveryCode()
        final class ProgressTracker: @unchecked Sendable {
            private let lock = NSLock()
            var lastDone: Int64 = 0
            var lastTotal: Int64 = 0
            func record(_ done: Int64, _ total: Int64?) {
                lock.withLock {
                    lastDone = done
                    lastTotal = total ?? 0
                }
            }
        }
        let tracker = ProgressTracker()

        let rotated = try await storage.rotateRecoveryCode(to: newCode) { done, total in
            tracker.record(done, total)
        }

        #expect(rotated.revision == beforeRotation.revision + 1)
        #expect(rotated.items == beforeRotation.items)
        #expect(tracker.lastDone > 0)
        #expect(tracker.lastDone == tracker.lastTotal)
        #expect(try store.vaultState(for: server.defaultSpaceURI) == .encrypted)
        #expect(try store.rotationStage(for: server.defaultSpaceURI) == nil)
        #expect(try store.recoveryCode(for: server.defaultSpaceURI) == newCode)

        let newDescriptor = try #require(try await storage.encryptionDescriptor())
        #expect(newDescriptor.salt != oldDescriptor.salt)
        #expect(newDescriptor.verifier != oldDescriptor.verifier)

        // Old recovery code must fail verification and unlock on another Mac.
        let otherMac = server.makeStorage(vaultStore: InMemoryDriveVaultKeyStore())
        await #expect(throws: DriveError.invalidCode) {
            try await otherMac.unlock(with: oldCode)
        }

        // New recovery code unlocks cleanly and reads every file version and trashed item.
        try await otherMac.unlock(with: newCode)
        let loadedOnOther = try await otherMac.load()
        #expect(loadedOnOther == rotated)
        let v1 = try #require(loadedOnOther.items[itemID]?.versions[0])
        let v2 = try #require(loadedOnOther.items[itemID]?.versions[1])
        let trashV = try #require(loadedOnOther.items[trashedID]?.current)
        #expect(try await DriveFiles.read(v1, from: otherMac, maximum: 256) == Data("Version 1 secret".utf8))
        #expect(try await DriveFiles.read(v2, from: otherMac, maximum: 256) == Data("Version 2 secret".utf8))
        #expect(try await DriveFiles.read(trashV, from: otherMac, maximum: 256) == Data("Trashed note".utf8))
    }

    @Test func interruptedRotationAfterAtomicCommitPreservesOldCodeAndResumesOnNextLoad() async throws {
        let server = MockEncryptedSpaceServer()
        let store = InMemoryDriveVaultKeyStore()
        let storage = server.makeStorage(vaultStore: store)

        let oldCode = try DriveSpaceCipher.generateRecoveryCode()
        try await storage.initializeEncryption(recoveryCode: oldCode)
        let before = try await DriveFiles.text("Keep during crash", named: "Resume.txt", parent: nil, catalog: storage.load(), storage: storage).catalog
        let itemID = try #require(before.items.keys.first)

        let newCode = try DriveSpaceCipher.generateRecoveryCode()

        // Simulate atomic applyWrites succeeding on the server, followed by total network loss
        // so both the applyWrites response and immediate reconciliation fail.
        await server.setFailAfterApplyWrites(true)
        await server.setBeforeApplyWrites {
            await server.setRefuseVaultReads(true)
        }
        await #expect(throws: (any Error).self) {
            _ = try await storage.rotateRecoveryCode(to: newCode)
        }
        await server.setRefuseVaultReads(false)

        // Old code must still be preserved in Keychain while state is .rotating.
        #expect(try store.vaultState(for: server.defaultSpaceURI) == .rotating)
        #expect(try store.recoveryCode(for: server.defaultSpaceURI) == oldCode)
        #expect(try store.rotationStage(for: server.defaultSpaceURI)?.newRecoveryCode == newCode)

        // Next load() on a fresh storage instance reconciles and finalizes the rotation automatically.
        let resumedStorage = server.makeStorage(vaultStore: store)
        let resumed = try await resumedStorage.load()
        #expect(resumed.revision == before.revision + 1)
        #expect(resumed.items == before.items)
        #expect(try store.vaultState(for: server.defaultSpaceURI) == .encrypted)
        #expect(try store.rotationStage(for: server.defaultSpaceURI) == nil)
        #expect(try store.recoveryCode(for: server.defaultSpaceURI) == newCode)

        // Another Mac unlocks with the new code and rejects the old code.
        let otherMac = server.makeStorage(vaultStore: InMemoryDriveVaultKeyStore())
        await #expect(throws: DriveError.invalidCode) {
            try await otherMac.unlock(with: oldCode)
        }
        try await otherMac.unlock(with: newCode)
        let loaded = try await otherMac.load()
        let version = try #require(loaded.items[itemID]?.current)
        #expect(try await DriveFiles.read(version, from: otherMac, maximum: 256) == Data("Keep during crash".utf8))
    }

    @Test func interruptedRotationBeforeAtomicCommitResumesOnNextLoad() async throws {
        let server = MockEncryptedSpaceServer()
        let store = InMemoryDriveVaultKeyStore()
        let storage = server.makeStorage(vaultStore: store)

        let oldCode = try DriveSpaceCipher.generateRecoveryCode()
        try await storage.initializeEncryption(recoveryCode: oldCode)
        let before = try await DriveFiles.text("Before vault put", named: "PrePut.txt", parent: nil, catalog: storage.load(), storage: storage).catalog
        let itemID = try #require(before.items.keys.first)

        let newCode = try DriveSpaceCipher.generateRecoveryCode()

        // Fail atomic applyWrites AND subsequent vault read (total network drop after staging .rotating).
        await server.setRefuseApplyWrites(true)
        await server.setBeforeApplyWrites {
            await server.setRefuseVaultReads(true)
        }
        await #expect(throws: (any Error).self) {
            _ = try await storage.rotateRecoveryCode(to: newCode)
        }
        await server.setRefuseApplyWrites(false)
        await server.setRefuseVaultReads(false)

        #expect(try store.vaultState(for: server.defaultSpaceURI) == .rotating)
        #expect(try store.recoveryCode(for: server.defaultSpaceURI) == oldCode)

        // Next load() completes the staged rotation end-to-end via atomic applyWrites.
        let resumed = try await server.makeStorage(vaultStore: store).load()
        #expect(resumed.revision == before.revision + 1)
        #expect(try store.vaultState(for: server.defaultSpaceURI) == .encrypted)
        #expect(try store.rotationStage(for: server.defaultSpaceURI) == nil)
        #expect(try store.recoveryCode(for: server.defaultSpaceURI) == newCode)

        let otherMac = server.makeStorage(vaultStore: InMemoryDriveVaultKeyStore())
        try await otherMac.unlock(with: newCode)
        let loaded = try await otherMac.load()
        let version = try #require(loaded.items[itemID]?.current)
        #expect(try await DriveFiles.read(version, from: otherMac, maximum: 256) == Data("Before vault put".utf8))
    }

    @Test func concurrentWriterDuringRotationAbortsAtomicallyWithoutBrickingSpace() async throws {
        let server = MockEncryptedSpaceServer()
        let store = InMemoryDriveVaultKeyStore()
        let registry = SpaceVaultLockRegistry(notificationCenter: NotificationCenter())
        let storage = server.makeStorage(vaultStore: store, lockRegistry: registry)

        let oldCode = try DriveSpaceCipher.generateRecoveryCode()
        try await storage.initializeEncryption(recoveryCode: oldCode)
        let oldDescriptor = try #require(try await storage.encryptionDescriptor())
        let initial = try await DriveFiles.text("Initial secret", named: "Base.txt", parent: nil, catalog: storage.load(), storage: storage).catalog

        // Separate device commits revision + 1 under oldDescriptor right before applyWrites fires.
        let otherDeviceStore = InMemoryDriveVaultKeyStore()
        let otherDevice = server.makeStorage(
            vaultStore: otherDeviceStore,
            lockRegistry: SpaceVaultLockRegistry(notificationCenter: NotificationCenter())
        )
        try await otherDevice.unlock(with: oldCode)

        await server.setBeforeApplyWrites {
            _ = try await DriveFiles.text(
                "Concurrent edit",
                named: "Concurrent.txt",
                parent: nil,
                catalog: initial,
                storage: otherDevice
            )
        }

        let newCode = try DriveSpaceCipher.generateRecoveryCode()
        await #expect(throws: DriveError.conflict) {
            _ = try await storage.rotateRecoveryCode(to: newCode)
        }

        // Atomic applyWrites must have left vault/self at oldDescriptor and rolled back local staging.
        #expect(try store.vaultState(for: server.defaultSpaceURI) == .encrypted)
        #expect(try store.rotationStage(for: server.defaultSpaceURI) == nil)
        #expect(try store.recoveryCode(for: server.defaultSpaceURI) == oldCode)
        #expect(try await storage.encryptionDescriptor() == oldDescriptor)

        // Space is NOT bricked: oldCode still decrypts the concurrent writer's revision + 1.
        let loaded = try await storage.load()
        #expect(loaded.revision == initial.revision + 1)
        let concurrentItem = try #require(loaded.items.values.first(where: { $0.name == "Concurrent.txt" })?.current)
        #expect(try await DriveFiles.read(concurrentItem, from: storage, maximum: 256) == Data("Concurrent edit".utf8))
    }

    @Test func lostResponseAfterAtomicRotationReconcilesImmediately() async throws {
        let server = MockEncryptedSpaceServer()
        let store = InMemoryDriveVaultKeyStore()
        let registry = SpaceVaultLockRegistry(notificationCenter: NotificationCenter())
        let storage = server.makeStorage(vaultStore: store, lockRegistry: registry)

        let oldCode = try DriveSpaceCipher.generateRecoveryCode()
        try await storage.initializeEncryption(recoveryCode: oldCode)
        let before = try await DriveFiles.text("Reconcile me", named: "LostResponse.txt", parent: nil, catalog: storage.load(), storage: storage).catalog
        let newCode = try DriveSpaceCipher.generateRecoveryCode()

        // Server commits applyWrites atomically, drops the response, but remains reachable for read-back.
        await server.setFailAfterApplyWrites(true)
        let rotated = try await storage.rotateRecoveryCode(to: newCode)
        #expect(rotated.revision == before.revision + 1)
        #expect(try store.vaultState(for: server.defaultSpaceURI) == .encrypted)
        #expect(try store.rotationStage(for: server.defaultSpaceURI) == nil)
        #expect(try store.recoveryCode(for: server.defaultSpaceURI) == newCode)
    }

    @Test func siblingStorageAfterRotationRejectsStaleCommitAndRefreshesOnLoadAndGet() async throws {
        let spaceURI = "at:space/did:plc:rotate-\(UUID().uuidString.lowercased())/blue.catbird.drive.library/self"
        let server = MockEncryptedSpaceServer()
        let sharedStore = InMemoryDriveVaultKeyStore()
        let appRegistry = SpaceVaultLockRegistry(notificationCenter: NotificationCenter())
        let extensionRegistry = SpaceVaultLockRegistry(notificationCenter: NotificationCenter())
        let otherMacRegistry = SpaceVaultLockRegistry(notificationCenter: NotificationCenter())

        let appStorage = server.makeStorage(spaceURI: spaceURI, vaultStore: sharedStore, lockRegistry: appRegistry)
        let extensionStorage = server.makeStorage(spaceURI: spaceURI, vaultStore: sharedStore, lockRegistry: extensionRegistry)
        let otherMacStore = InMemoryDriveVaultKeyStore()
        let otherMacStorage = server.makeStorage(spaceURI: spaceURI, vaultStore: otherMacStore, lockRegistry: otherMacRegistry)

        let oldCode = try DriveSpaceCipher.generateRecoveryCode()
        try await appStorage.initializeEncryption(recoveryCode: oldCode)
        let seeded = try await DriveFiles.text("Cross-process secret", named: "Shared.txt", parent: nil, catalog: appStorage.load(), storage: appStorage)
        let blockKey = try #require(seeded.catalog.items.values.first?.current?.blocks?.first)

        // Warm caches in the simulated File Provider / Sync Agent process AND on another Mac.
        let extensionSnapshot = try await extensionStorage.load()
        #expect(try await extensionStorage.get(blockKey) == Data("Cross-process secret".utf8))
        try await otherMacStorage.unlock(with: oldCode)
        _ = try await otherMacStorage.load()

        // Rotate in the Main App.
        let newCode = try DriveSpaceCipher.generateRecoveryCode()
        let rotated = try await appStorage.rotateRecoveryCode(to: newCode)
        #expect(rotated.revision == extensionSnapshot.revision + 1)

        // Simulated extension process with stale cached descriptor must reject stale-key commit().
        await #expect(throws: DriveError.conflict) {
            try await extensionStorage.commit(extensionSnapshot.nextRevision(), replacing: extensionSnapshot.revision)
        }

        // Simulated extension process transparently refreshes descriptor & Keychain on load() and get().
        let refreshedCatalog = try await extensionStorage.load()
        #expect(refreshedCatalog.revision == rotated.revision)
        #expect(try await extensionStorage.get(blockKey) == Data("Cross-process secret".utf8))

        // Another Mac whose Keychain still has oldCode fails cleanly with DriveError.vaultLocked.
        await #expect(throws: DriveError.vaultLocked) {
            _ = try await otherMacStorage.load()
        }
    }

    @Test func rotationLockFileSerializesConcurrentRotationAndLoad() async throws {
        let spaceURI = "at:space/did:plc:lock-\(UUID().uuidString.lowercased())/blue.catbird.drive.library/self"
        let lockDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ATProtoDriveRotationLockTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: lockDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: lockDir) }
        let lockURL = DriveCrossProcessLock.vaultRotationLockURL(forSpaceURI: spaceURI, locksRoot: lockDir)

        let server = MockEncryptedSpaceServer()
        let store = InMemoryDriveVaultKeyStore()
        let registry = SpaceVaultLockRegistry(notificationCenter: NotificationCenter())
        let storageA = server.makeStorage(spaceURI: spaceURI, vaultStore: store, lockRegistry: registry, rotationLockURL: lockURL)
        let storageB = server.makeStorage(spaceURI: spaceURI, vaultStore: store, lockRegistry: registry, rotationLockURL: lockURL)

        let oldCode = try DriveSpaceCipher.generateRecoveryCode()
        try await storageA.initializeEncryption(recoveryCode: oldCode)
        let seeded = try await DriveFiles.text("Serialized rotation", named: "Locked.txt", parent: nil, catalog: storageA.load(), storage: storageA)
        let newCode = try DriveSpaceCipher.generateRecoveryCode()

        let rotated = try await storageA.rotateRecoveryCode(to: newCode)
        let loadedByB = try await storageB.load()
        #expect(rotated.revision == seeded.catalog.revision + 1)
        #expect(loadedByB == rotated)
        #expect(FileManager.default.fileExists(atPath: lockURL.path))
    }

    @Test func lockLocallyOnOneStorageImmediatelyRevokesSiblingInstanceForSameSpace() async throws {
        let spaceURI = "at:space/did:plc:alice-\(UUID().uuidString)/blue.catbird.drive.library/self"
        let server = MockEncryptedSpaceServer()
        let sharedStore = InMemoryDriveVaultKeyStore()
        let code = try DriveSpaceCipher.generateRecoveryCode()

        let storageA = server.makeStorage(spaceURI: spaceURI, vaultStore: sharedStore)
        let storageB = server.makeStorage(spaceURI: spaceURI, vaultStore: sharedStore)

        try await storageA.initializeEncryption(recoveryCode: code)
        let seeded = try await DriveFiles.text("Shared vault secret", named: "Secret.txt", parent: nil, catalog: storageA.load(), storage: storageA)
        let blockKey = try #require(seeded.catalog.items.values.first?.current?.blocks?.first)

        // Warm both instance caches.
        let loadedA = try await storageA.load()
        let loadedB = try await storageB.load()
        #expect(loadedA == loadedB)
        #expect(try await storageA.get(blockKey) == Data("Shared vault secret".utf8))
        #expect(try await storageB.get(blockKey) == Data("Shared vault secret".utf8))

        // Lock via instance A; instance B must fail closed on every operation immediately.
        try storageA.lockLocally()

        await #expect(throws: DriveError.vaultLocked) {
            _ = try await storageB.load()
        }
        await #expect(throws: DriveError.vaultLocked) {
            _ = try await storageB.get(blockKey)
        }
        let extra = Data("blocked-sibling-write".utf8)
        await #expect(throws: DriveError.vaultLocked) {
            try await storageB.put(extra, key: DriveFormat.digest(extra))
        }
        await #expect(throws: DriveError.vaultLocked) {
            try await storageB.commit(loadedB.nextRevision(), replacing: loadedB.revision)
        }
    }

    @Test func sharedAuthClientCachedStorageFailsClosedImmediatelyAfterExternalSpaceLock() async throws {
        let accountDID = "did:plc:shared-\(UUID().uuidString.lowercased())"
        let spaceURI = try SpaceDriveStorage.personalSpaceURI(forAccountDID: accountDID)
        let server = MockEncryptedSpaceServer()
        let sharedStore = InMemoryDriveVaultKeyStore()
        let code = try DriveSpaceCipher.generateRecoveryCode()

        let windowStorage = server.makeStorage(spaceURI: spaceURI, vaultStore: sharedStore)
        try await windowStorage.initializeEncryption(recoveryCode: code)
        let seeded = try await DriveFiles.text("Sync cached secret", named: "Synced.txt", parent: nil, catalog: windowStorage.load(), storage: windowStorage)
        let blockKey = try #require(seeded.catalog.items.values.first?.current?.blocks?.first)

        let client = await ATProtoClient(baseURL: try #require(URL(string: "https://example.invalid")))
        let syncStorage = server.makeStorage(spaceURI: spaceURI, vaultStore: sharedStore)
        let cachedStorage = try await DriveSharedAuthClient.makePersonalStorage(
            for: accountDID,
            acquireAuthLock: false,
            builder: {
                DriveSharedAuthClient.CachedPersonalStorage(
                    client: client,
                    storage: syncStorage,
                    authMode: "publicOAuth"
                )
            }
        )
        defer {
            Task { await DriveSharedAuthClient.invalidateCachedStorage(for: accountDID) }
        }

        // Warm the DriveSharedAuthClient-cached SpaceDriveStorage instance.
        let cachedSpace = try #require(cachedStorage as? SpaceDriveStorage)
        let loaded = try await cachedSpace.load()
        #expect(try await cachedSpace.get(blockKey) == Data("Sync cached secret".utf8))

        // Lock via the separate Drive window's SpaceDriveStorage instance.
        try windowStorage.lockLocally()

        // The cached sync storage must fail closed immediately without explicit eviction.
        await #expect(throws: DriveError.vaultLocked) {
            _ = try await cachedSpace.load()
        }
        await #expect(throws: DriveError.vaultLocked) {
            _ = try await cachedSpace.get(blockKey)
        }
        let blocked = Data("blocked-sync-write".utf8)
        await #expect(throws: DriveError.vaultLocked) {
            try await cachedSpace.put(blocked, key: DriveFormat.digest(blocked))
        }
        await #expect(throws: DriveError.vaultLocked) {
            try await cachedSpace.commit(loaded.nextRevision(), replacing: loaded.revision)
        }
    }

    @Test func zeroizableSecretBufferAndSpaceVaultCacheZeroBytesOnInvalidationAndDeinit() async throws {
        final class ClearRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var _calls = 0
            private var _clearedCount = 0
            private var _allZeroAfterClear = false

            var calls: Int { lock.withLock { _calls } }
            var clearedCount: Int { lock.withLock { _clearedCount } }
            var allZeroAfterClear: Bool { lock.withLock { _allZeroAfterClear } }

            func record(ptr: UnsafeMutablePointer<UInt8>?, count: Int) {
                ZeroizableSecretBuffer.defaultClear(ptr, count)
                let allZero: Bool
                if let ptr, count > 0 {
                    allZero = UnsafeBufferPointer(start: ptr, count: count).allSatisfy { $0 == 0 }
                } else {
                    allZero = true
                }
                lock.withLock {
                    _calls += 1
                    _clearedCount = count
                    _allZeroAfterClear = allZero
                }
            }
        }

        let code = try DriveSpaceCipher.generateRecoveryCode()
        let spaceURI = "at:space/did:plc:zero-\(UUID().uuidString)/blue.catbird.drive.library/self"
        let descriptor = try DriveSpaceCipher.makeDescriptor(spaceURI: spaceURI, recoveryCode: code)

        // Direct clear() zeroes underlying bytes via atd_labyrinth_clear.
        let direct = ZeroizableSecretBuffer(normalizing: code)
        #expect(!direct.isCleared)
        #expect(direct.byteCount == code.utf8.count)
        direct.clear()
        #expect(direct.isCleared)
        #expect(direct.byteCount == 0)
        #expect(direct.rawBytesForTesting.count == code.utf8.count)
        #expect(direct.rawBytesForTesting.allSatisfy { $0 == 0 })
        #expect(throws: DriveError.vaultLocked) {
            _ = try direct.withBytes { $0.count }
        }

        // deinit zeroes underlying bytes via atd_labyrinth_clear.
        let deinitRecorder = ClearRecorder()
        do {
            let scoped = ZeroizableSecretBuffer(normalizing: code) { ptr, count in
                deinitRecorder.record(ptr: ptr, count: count)
            }
            #expect(scoped.byteCount == code.utf8.count)
        }
        #expect(deinitRecorder.calls == 1)
        #expect(deinitRecorder.clearedCount == code.utf8.count)
        #expect(deinitRecorder.allZeroAfterClear)

        // SpaceVaultCache.invalidateUnlocked() and invalidateAll() synchronously wipe cached buffers
        // and SpaceVaultLockRegistry prunes deallocated caches without retaining them.
        let registry = SpaceVaultLockRegistry()
        do {
            let cache = SpaceVaultCache(spaceURI: spaceURI, lockRegistry: registry)
            registry.register(cache, for: spaceURI)
            #expect(registry.registeredCacheCount(for: spaceURI) == 1)

            let secret1 = ZeroizableSecretBuffer(normalizing: code)
            await cache.setUnlocked(secret1, for: descriptor, spaceURI: spaceURI)
            cache.invalidateUnlocked()
            #expect(secret1.isCleared)
            #expect(secret1.rawBytesForTesting.allSatisfy { $0 == 0 })
            #expect(throws: DriveError.vaultLocked) {
                _ = try secret1.withBytes { $0.count }
            }

            let secret2 = ZeroizableSecretBuffer(normalizing: code)
            await cache.setUnlocked(secret2, for: descriptor, spaceURI: spaceURI)
            cache.invalidateAll()
            #expect(secret2.isCleared)
            #expect(secret2.rawBytesForTesting.allSatisfy { $0 == 0 })
            #expect(throws: DriveError.vaultLocked) {
                _ = try secret2.withBytes { $0.count }
            }
        }
        for _ in 0..<50 where registry.registeredCacheCount(for: spaceURI) != 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(registry.registeredCacheCount(for: spaceURI) == 0)
    }

    @MainActor @Test func secondaryDriveBrowserTearsDownEditorStageAndDeletesPreviewDirectoryOnVaultLock() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("ATD-BrowserLock-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }

        let accountDID = "did:plc:multiwin-\(UUID().uuidString.lowercased())"
        let spaceURI = try SpaceDriveStorage.personalSpaceURI(forAccountDID: accountDID)
        let server = MockEncryptedSpaceServer()
        let sharedStore = InMemoryDriveVaultKeyStore()
        let code = try DriveSpaceCipher.generateRecoveryCode()

        let windowAStorage = server.makeStorage(spaceURI: spaceURI, vaultStore: sharedStore, lockRegistry: .shared)
        let windowBStorage = server.makeStorage(spaceURI: spaceURI, vaultStore: sharedStore, lockRegistry: .shared)
        try await windowAStorage.initializeEncryption(recoveryCode: code)
        let seeded = try await DriveFiles.text("Confidential draft", named: "Plan.md", parent: nil, catalog: windowAStorage.load(), storage: windowAStorage)
        let itemID = try #require(seeded.selection.first)

        let client = await ATProtoClient(baseURL: try #require(URL(string: "https://example.invalid")))
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: client))
        let credentials = SpaceCredentialManager(client: client, resolver: resolver)
        let account = AccountStore.Account(
            id: accountDID,
            handle: "alice.test",
            client: client,
            credentials: credentials,
            authMode: .publicOAuth
        )
        let library = DriveLibrary(root: temp.appendingPathComponent("Library"), isSample: true)
        let browserB = DriveBrowser(
            storage: windowBStorage,
            library: library,
            account: account,
            queue: .inMemory(),
            locksRoot: temp.appendingPathComponent("Locks"),
            syncStateRoot: temp.appendingPathComponent("SyncState")
        )

        await browserB.load(synchronize: false)
        #expect(browserB.loaded)
        let item = try #require(browserB.catalog.items[itemID])
        browserB.selection = [itemID]

        // Start an inline preview so an ATD-preview-<UUID> directory is materialized on disk.
        browserB.openInlinePreview(for: item)
        for _ in 0..<100 where browserB.previewDirectory == nil || browserB.isPreparingPreview {
            try await Task.sleep(for: .milliseconds(20))
        }
        let previewDir = try #require(browserB.previewDirectory)
        #expect(previewDir.lastPathComponent.hasPrefix("ATD-preview-"))
        #expect(FileManager.default.fileExists(atPath: previewDir.path))

        // Open an active Document Studio editor stage in the secondary window.
        browserB.stage = .document(DriveTextDraft(item: item, value: "Unsaved confidential edit"))
        #expect(browserB.hasActiveEditorStage)

        // Locking from Window A must immediately tear down Window B's editor stage, preview, and catalog.
        try windowAStorage.lockLocally()
        let browserLocked = await waitUntil(timeout: .seconds(5)) { browserB.vaultLocked }
        #expect(browserLocked)

        #expect(browserB.vaultLocked)
        #expect(!browserB.loaded)
        #expect(browserB.stage == nil)
        #expect(!browserB.hasActiveEditorStage)
        #expect(browserB.catalog.items.isEmpty)
        #expect(browserB.selection.isEmpty)
        #expect(browserB.preview == nil)
        #expect(browserB.previewDirectory == nil)
        #expect(!FileManager.default.fileExists(atPath: previewDir.path))

        // Verify .vaultLocked thrown inside run(_:_:) also triggers unified teardown even with an open editor stage.
        try await windowBStorage.unlock(with: code)
        await browserB.load(synchronize: false)
        #expect(browserB.loaded)
        let reloadedItem = try #require(browserB.catalog.items[itemID])
        browserB.selection = [itemID]
        browserB.stage = .document(DriveTextDraft(item: reloadedItem, value: "Edit before error"))
        browserB.run("Simulated locked action") {
            throw DriveError.vaultLocked
        }
        for _ in 0..<100 where browserB.busy != nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(browserB.vaultLocked)
        #expect(browserB.stage == nil)
        #expect(browserB.catalog.items.isEmpty)
        #expect(browserB.selection.isEmpty)
    }
}

final class MockDriveKeychainBackend: DriveKeychainBackend, @unchecked Sendable {
    enum OperationKind: Equatable {
        case copyMatching, add, update, delete
    }

    struct RecordedOperation {
        let kind: OperationKind
        let service: String?
        let account: String?
        let accessGroup: String?
        let dataProtection: Bool
        let accessible: String?
    }

    private struct Key: Hashable {
        let service: String
        let account: String
        let accessGroup: String
    }

    private let lock = NSLock()
    private var dataProtectionItems: [Key: Data] = [:]
    private var legacyItems: [Key: Data] = [:]
    private var operations: [RecordedOperation] = []

    var nextCopyMatchingStatus: OSStatus? {
        get { lock.withLock { _nextCopyMatchingStatus } }
        set { lock.withLock { _nextCopyMatchingStatus = newValue } }
    }
    private var _nextCopyMatchingStatus: OSStatus?

    var nextAddStatus: OSStatus? {
        get { lock.withLock { _nextAddStatus } }
        set { lock.withLock { _nextAddStatus = newValue } }
    }
    private var _nextAddStatus: OSStatus?

    var recordedOperations: [RecordedOperation] {
        lock.withLock { operations }
    }

    var legacyItemCount: Int {
        lock.withLock { legacyItems.count }
    }

    func clearRecordedOperations() {
        lock.withLock { operations.removeAll() }
    }

    func seedLegacy(service: String, account: String, accessGroup: String?, data: Data) {
        lock.withLock {
            legacyItems[Key(service: service, account: account, accessGroup: accessGroup ?? "")] = data
        }
    }

    func seedDataProtection(service: String, account: String, accessGroup: String?, data: Data) {
        lock.withLock {
            dataProtectionItems[Key(service: service, account: account, accessGroup: accessGroup ?? "")] = data
        }
    }

    func legacyItem(service: String, account: String, accessGroup: String?) -> Data? {
        lock.withLock {
            legacyItems[Key(service: service, account: account, accessGroup: accessGroup ?? "")]
        }
    }

    func dataProtectionItem(service: String, account: String, accessGroup: String?) -> Data? {
        lock.withLock {
            dataProtectionItems[Key(service: service, account: account, accessGroup: accessGroup ?? "")]
        }
    }

    private func record(_ kind: OperationKind, query: [String: Any], values: [String: Any]? = nil) {
        operations.append(RecordedOperation(
            kind: kind,
            service: query[kSecAttrService as String] as? String,
            account: query[kSecAttrAccount as String] as? String,
            accessGroup: query[kSecAttrAccessGroup as String] as? String,
            dataProtection: (query[kSecUseDataProtectionKeychain as String] as? Bool) == true,
            accessible: (values?[kSecAttrAccessible as String] ?? query[kSecAttrAccessible as String]) as? String
        ))
    }

    /// Like macOS, a query that does not say which Keychain it means reaches both.
    private func targets(_ query: [String: Any]) -> (modern: Bool, legacy: Bool) {
        guard let modern = query[kSecUseDataProtectionKeychain as String] as? Bool else { return (true, true) }
        return (modern, !modern)
    }

    private func key(from query: [String: Any]) -> Key? {
        guard let service = query[kSecAttrService as String] as? String,
              let account = query[kSecAttrAccount as String] as? String else { return nil }
        let group = query[kSecAttrAccessGroup as String] as? String ?? ""
        return Key(service: service, account: account, accessGroup: group)
    }

    func copyMatching(_ query: [String: Any]) -> (OSStatus, Any?) {
        lock.withLock {
            record(.copyMatching, query: query)
            if let forced = _nextCopyMatchingStatus {
                _nextCopyMatchingStatus = nil
                return (forced, nil)
            }
            guard let k = key(from: query) else { return (errSecParam, nil) }
            let (modern, legacy) = targets(query)
            guard let data = (modern ? dataProtectionItems[k] : nil) ?? (legacy ? legacyItems[k] : nil) else {
                return (errSecItemNotFound, nil)
            }
            return (errSecSuccess, data)
        }
    }

    func add(_ attributes: [String: Any]) -> OSStatus {
        lock.withLock {
            record(.add, query: attributes)
            if let forced = _nextAddStatus {
                _nextAddStatus = nil
                return forced
            }
            guard let k = key(from: attributes), let data = attributes[kSecValueData as String] as? Data else {
                return errSecParam
            }
            let isDP = (attributes[kSecUseDataProtectionKeychain as String] as? Bool) == true
            if isDP {
                if dataProtectionItems[k] != nil { return errSecDuplicateItem }
                dataProtectionItems[k] = data
            } else {
                if legacyItems[k] != nil { return errSecDuplicateItem }
                legacyItems[k] = data
            }
            return errSecSuccess
        }
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        lock.withLock {
            record(.update, query: query, values: attributes)
            guard let k = key(from: query), let data = attributes[kSecValueData as String] as? Data else {
                return errSecParam
            }
            let isDP = (query[kSecUseDataProtectionKeychain as String] as? Bool) == true
            if isDP {
                guard dataProtectionItems[k] != nil else { return errSecItemNotFound }
                dataProtectionItems[k] = data
            } else {
                guard legacyItems[k] != nil else { return errSecItemNotFound }
                legacyItems[k] = data
            }
            return errSecSuccess
        }
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        lock.withLock {
            record(.delete, query: query)
            guard let service = query[kSecAttrService as String] as? String else { return errSecParam }
            let group = query[kSecAttrAccessGroup as String] as? String ?? ""
            let (modern, legacy) = targets(query)

            if let account = query[kSecAttrAccount as String] as? String {
                let k = Key(service: service, account: account, accessGroup: group)
                let removedModern = modern && dataProtectionItems.removeValue(forKey: k) != nil
                let removedLegacy = legacy && legacyItems.removeValue(forKey: k) != nil
                return removedModern || removedLegacy ? errSecSuccess : errSecItemNotFound
            }

            // Bulk delete by service + accessGroup.
            if modern {
                let matching = dataProtectionItems.keys.filter { $0.service == service && $0.accessGroup == group }
                guard !matching.isEmpty else { return errSecItemNotFound }
                for k in matching { dataProtectionItems.removeValue(forKey: k) }
                return errSecSuccess
            } else {
                // Simulate legacy macOS Keychain deleting one matching item per SecItemDelete call.
                guard let first = legacyItems.keys.first(where: { $0.service == service && $0.accessGroup == group }) else {
                    return errSecItemNotFound
                }
                legacyItems.removeValue(forKey: first)
                return errSecSuccess
            }
        }
    }
}
