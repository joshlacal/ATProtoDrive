import FileProvider
import Foundation
import Petrel
import Testing
@testable import ATProtoDrive

@Suite("Team Shared Drives")
struct TeamDriveTests {
    private static let groupDID = "did:plc:teamdrivegroup000000000000"
    private static let accountDID = "did:plc:teamdrivemember00000000000"
    private static let spaceURI = "at:space/\(groupDID)/\(DriveV3GroupHost.teamDriveSpaceType)/design-docs"

    private static func makeSpaceRef() throws -> SpaceRef {
        try SpaceRef(uriString: spaceURI)
    }

    private static func makeGroupPolicy(
        publicRead: Bool = false,
        unlisted: Bool = true,
        grants: [[String: ATProtoData]] = [
            ["role": .string("admin"), "read": .bool(true), "write": .bool(true)],
            ["role": .string("member"), "read": .bool(true), "write": .bool(true)],
        ]
    ) -> ComAtprotoSpaceGetSpace.OutputPolicyUnion {
        .unexpected(ATProtocolUnknown(data: .object([
            "$type": .string("org.atgrp.policy"),
            "publicRead": .bool(publicRead),
            "unlisted": .bool(unlisted),
            "grants": .array(grants.map { .object($0) }),
        ])))
    }

    // MARK: - TeamDriveStorage Labyrinth E2EE Round-Trip & Fail-Closed Policy

    @Test("TeamDriveStorage encrypts files end-to-end and shares across unlocked members")
    func teamDriveStorageE2EERoundTrip() async throws {
        let space = try Self.makeSpaceRef()
        let calls = TeamDriveTestCalls(policy: Self.makeGroupPolicy(publicRead: false))

        let aliceStorage = try TeamDriveStorage(
            space: space,
            groupDID: Self.groupDID,
            calls: calls,
            vaultStore: InMemoryDriveVaultKeyStore(),
            marks: InMemoryDriveV3MarkStore()
        )
        let recoveryCode = try DriveSpaceCipher.generateRecoveryCode()
        var catalog = try await aliceStorage.initializeVault(recoveryCode: recoveryCode)
        #expect(catalog.revision == 1)
        #expect(catalog.items.isEmpty)

        // Upload an encrypted file inside a folder (v3 commits folders first, then uploaded file contents).
        let before = catalog
        let folderID = try catalog.createFolder(named: "Specs", parent: nil)
        let payload = Data("Confidential team architecture notes".utf8)
        let source = DriveMemoryBlocks(payload)
        let version = DriveVersion(size: Int64(payload.count), blocks: source.keys)
        try catalog.insert(DriveItem(parent: folderID, name: "Roadmap.md", kind: .file, versions: [version]))
        catalog = try await aliceStorage.save(catalog, replacing: before, from: source)
        #expect(catalog.revision == 3)

        // Stored remote records and blobs must never contain plaintext payload or recovery code
        let rawDump = try await calls.serializedPayloadString()
        #expect(!rawDump.contains("Confidential team architecture notes"))
        #expect(!rawDump.contains(recoveryCode))

        // Locking locally clears keys and forces vaultLocked on subsequent load
        try await aliceStorage.lockLocally()
        #expect(try await aliceStorage.storedRecoveryCode() == nil)
        await #expect(throws: DriveError.vaultLocked) {
            _ = try await aliceStorage.load()
        }

        // Second group member unlocks with the recovery code and downloads the file
        let bobStorage = try TeamDriveStorage(
            space: space,
            groupDID: Self.groupDID,
            calls: calls,
            vaultStore: InMemoryDriveVaultKeyStore(),
            marks: InMemoryDriveV3MarkStore()
        )
        try await bobStorage.unlock(with: recoveryCode)
        let loaded = try await bobStorage.load()
        #expect(loaded.revision == catalog.revision)
        let fileItem = try #require(loaded.items.values.first { $0.name == "Roadmap.md" })
        #expect(fileItem.parent == folderID)
        let loadedVersion = try #require(fileItem.versions.first)
        let parts = try await bobStorage.parts(of: loadedVersion)
        let firstPart = try #require(parts.first)
        let downloaded = try await bobStorage.get(firstPart)
        #expect(downloaded == payload)
    }

    @Test("TeamDriveStorage fails closed on public or empty-grant org.atgrp.policy")
    func teamDriveStorageFailsClosedOnInvalidPolicy() async throws {
        let space = try Self.makeSpaceRef()

        let publicCalls = TeamDriveTestCalls(policy: Self.makeGroupPolicy(publicRead: true))
        let publicStorage = try TeamDriveStorage(
            space: space,
            groupDID: Self.groupDID,
            calls: publicCalls,
            vaultStore: InMemoryDriveVaultKeyStore(),
            marks: InMemoryDriveV3MarkStore()
        )
        await #expect(throws: DriveError.wrongPolicy) {
            try await publicStorage.checkPolicy()
        }

        let emptyGrantCalls = TeamDriveTestCalls(policy: Self.makeGroupPolicy(publicRead: false, grants: []))
        let emptyGrantStorage = try TeamDriveStorage(
            space: space,
            groupDID: Self.groupDID,
            calls: emptyGrantCalls,
            vaultStore: InMemoryDriveVaultKeyStore(),
            marks: InMemoryDriveV3MarkStore()
        )
        await #expect(throws: DriveError.wrongPolicy) {
            _ = try await emptyGrantStorage.load()
        }
    }

    // MARK: - Group & Space Discovery Parser

    @Test("TeamDriveDiscoveryParser discovers Atmosphere Groups and filters blue.catbird.drive.team Spaces")
    func discoveryParserFiltersTeamSpaces() throws {
        let listJSON = Data("""
        {
          "groups": [
            {
              "did": "\(Self.groupDID)",
              "handle": "eng.groups.example",
              "displayName": "Engineering",
              "roles": ["admin", "member"],
              "spaces": [
                "\(Self.spaceURI)",
                "at:space/\(Self.groupDID)/blue.catbird.drive.share/personal-legacy",
                "at:space/did:plc:othergroup0000000000000000/\(DriveV3GroupHost.teamDriveSpaceType)/foreign"
              ]
            },
            {
              "did": "\(Self.groupDID)",
              "displayName": "Duplicate Entry"
            }
          ]
        }
        """.utf8)

        let groups = TeamDriveDiscoveryParser.parseActorGroups(from: listJSON)
        #expect(groups.count == 1)
        let group = try #require(groups.first)
        #expect(group.did == Self.groupDID)
        #expect(group.handle == "eng.groups.example")
        #expect(group.displayName == "Engineering")
        #expect(group.roles == ["admin", "member"])
        #expect(group.spaceURIs == [Self.spaceURI])

        let secondSpace = "at:space/\(Self.groupDID)/\(DriveV3GroupHost.teamDriveSpaceType)/assets"
        let detailsJSON = Data("""
        {
          "group": {
            "did": "\(Self.groupDID)",
            "handle": "eng.groups.example",
            "displayName": "Engineering Core",
            "description": "Shared engineering workspace"
          },
          "roles": ["admin", "member", "viewer"],
          "spaces": [
            { "space": "\(secondSpace)" },
            { "uri": "at:space/\(Self.groupDID)/blue.catbird.drive.v1/ignored" }
          ]
        }
        """.utf8)

        let enriched = TeamDriveDiscoveryParser.parseGroupDetails(from: detailsJSON, fallbackGroup: group)
        #expect(enriched.displayName == "Engineering Core")
        #expect(enriched.description == "Shared engineering workspace")
        #expect(enriched.roles == ["admin", "member", "viewer"])
        #expect(enriched.spaceURIs == [secondSpace, Self.spaceURI].sorted())
    }

    // MARK: - Role Grant Validation

    @Test("TeamDriveRoleGrantDraft rejects empty, blank, duplicate, and permissionless roles")
    func roleGrantValidation() throws {
        let valid = try TeamDriveRoleGrantDraft.validatedGrants(from: [
            TeamDriveRoleGrantDraft(role: " admin ", read: true, write: true),
            TeamDriveRoleGrantDraft(role: "viewer", read: true, write: false),
        ])
        #expect(valid == [
            SpaceGroupRoleGrant(role: "admin", read: true, write: true),
            SpaceGroupRoleGrant(role: "viewer", read: true, write: false),
        ])

        #expect(throws: DriveError.wrongPolicy) {
            _ = try TeamDriveRoleGrantDraft.validatedGrants(from: [])
        }
        #expect(throws: DriveError.wrongPolicy) {
            _ = try TeamDriveRoleGrantDraft.validatedGrants(from: [
                TeamDriveRoleGrantDraft(role: "   ", read: true, write: false),
            ])
        }
        #expect(throws: DriveError.wrongPolicy) {
            _ = try TeamDriveRoleGrantDraft.validatedGrants(from: [
                TeamDriveRoleGrantDraft(role: "member", read: true, write: true),
                TeamDriveRoleGrantDraft(role: "member", read: true, write: false),
            ])
        }
        #expect(throws: DriveError.wrongPolicy) {
            _ = try TeamDriveRoleGrantDraft.validatedGrants(from: [
                TeamDriveRoleGrantDraft(role: "guest", read: false, write: false),
            ])
        }
    }

    // MARK: - Finder Domain & Config Compatibility

    @Test("DriveDomainDescriptor and DriveFinderConfig support team domains with legacy JSON compatibility")
    func domainDescriptorAndConfigCompatibility() throws {
        let teamDomainID = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: Self.spaceURI)
        let accountDomainID = DriveDomainDescriptor.domainRawID(forAccountDID: Self.accountDID)
        #expect(teamDomainID.hasPrefix("team-"))
        #expect(teamDomainID != accountDomainID)
        #expect(TeamDriveMetadata.replicaKey(for: Self.spaceURI) == "team|\(Self.spaceURI)")

        let domain = DriveDomainDescriptor.makeTeamDomain(
            spaceURI: Self.spaceURI,
            groupDID: Self.groupDID,
            accountDID: Self.accountDID,
            displayName: "Design / Docs"
        )
        #expect(domain.identifier.rawValue == teamDomainID)
        #expect(domain.displayName == "Team Drive - Design - Docs")
        #expect(domain.userInfo?[DriveDomainDescriptor.userInfoKindKey] as? String == "team")
        #expect(domain.userInfo?[DriveDomainDescriptor.userInfoSpaceURIKey] as? String == Self.spaceURI)
        #expect(domain.userInfo?[DriveDomainDescriptor.userInfoGroupDIDKey] as? String == Self.groupDID)
        #expect(domain.userInfo?[DriveDomainDescriptor.userInfoAccountDIDKey] as? String == Self.accountDID)

        // Legacy config JSON without enabledTeamDrives must decode cleanly
        let legacyJSON = Data("""
        {
          "enabledAccountDIDs": ["\(Self.accountDID)"],
          "accountHandles": {"\(Self.accountDID)": "alice.test"},
          "localDriveEnabled": true,
          "backgroundSyncEnabled": true,
          "showMenuBarExtra": true,
          "syncPaused": false,
          "pollIntervalSeconds": 60
        }
        """.utf8)
        let decoded = try JSONDecoder().decode(DriveFinderConfig.self, from: legacyJSON)
        #expect(decoded.enabledAccountDIDs == [Self.accountDID])
        #expect(decoded.enabledTeamDrives.isEmpty)
    }

    // MARK: - Background Sync Runner & Disabled Controller Guardrail

    @Test("DriveBackgroundSyncRunner syncs enabled Team Shared Drives into isolated replicas")
    func backgroundSyncRunnerSyncsTeamDrive() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let stateRoot = dir.root.appendingPathComponent("SyncState")
        let offlineRoot = dir.root.appendingPathComponent("Offline")
        let locksRoot = dir.root.appendingPathComponent("Locks")
        let configStore = DriveSharedConfigStore(root: stateRoot)

        let space = try Self.makeSpaceRef()
        let calls = TeamDriveTestCalls(policy: Self.makeGroupPolicy(publicRead: false))
        let storage = try TeamDriveStorage(
            space: space,
            groupDID: Self.groupDID,
            calls: calls,
            vaultStore: InMemoryDriveVaultKeyStore(),
            marks: InMemoryDriveV3MarkStore()
        )
        let recoveryCode = try DriveSpaceCipher.generateRecoveryCode()
        var catalog = try await storage.initializeVault(recoveryCode: recoveryCode)
        let before = catalog
        _ = try catalog.createFolder(named: "SharedAssets", parent: nil)
        _ = try await storage.save(catalog, replacing: before)

        let record = DrivePersistedTeamDriveRecord(
            spaceURI: Self.spaceURI,
            groupDID: Self.groupDID,
            accountDID: Self.accountDID,
            displayName: "Design Docs"
        )
        try await configStore.saveConfig(DriveFinderConfig(enabledTeamDrives: [record]))

        let runner = DriveBackgroundSyncRunner(
            configStore: configStore,
            offlineRoot: offlineRoot,
            locksRoot: locksRoot,
            storageFactory: { _ in throw DriveError.accountChanged },
            teamStorageFactory: { requested in
                #expect(requested.spaceURI == Self.spaceURI)
                return storage
            },
            signalDomain: { _ in }
        )

        let statuses = await runner.syncAll(force: true)
        let domainID = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: Self.spaceURI)
        let teamStatus = try #require(statuses.first { $0.domainID == domainID })
        #expect(teamStatus.state == .upToDate)
        #expect(teamStatus.remoteRevision == 2)

        let replica = DriveReplica(root: offlineRoot, account: TeamDriveMetadata.replicaKey(for: Self.spaceURI))
        let snapshot = try #require(try await replica.snapshot())
        #expect(snapshot.catalog.items.values.contains { $0.name == "SharedAssets" })
    }

    @MainActor
    @Test("DriveFinderController(isDisabled: true) keeps team drive Finder calls as safe no-ops")
    func disabledFinderControllerIsNoOpForTeamDrives() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let controller = DriveFinderController(library: DriveLibrary(root: dir.root), isDisabled: true)
        controller.notifyLocalChange(teamSpaceURI: Self.spaceURI)
        await controller.handleVaultUnlocked(teamSpaceURI: Self.spaceURI)
        #expect(!controller.isMounted(forTeamSpaceURI: Self.spaceURI))
        #expect(!controller.isUserEnabled(forTeamSpaceURI: Self.spaceURI))
        #expect(controller.domainID(forTeamSpaceURI: Self.spaceURI) == DriveDomainDescriptor.domainRawID(forTeamSpaceURI: Self.spaceURI))
    }

    @Test("SpaceVaultLockRegistry.shared.lockSpace invalidates cached keys and opened parts on live TeamDriveStorage")
    func backgroundSyncLockSpaceInvalidatesLiveTeamDriveStorage() async throws {
        let uniqueURI = "at:space/\(Self.groupDID)/\(DriveV3GroupHost.teamDriveSpaceType)/sync-lock-\(UUID().uuidString.lowercased())"
        let space = try SpaceRef(uriString: uniqueURI)
        let calls = TeamDriveTestCalls(policy: Self.makeGroupPolicy(publicRead: false))
        let vaultStore = InMemoryDriveVaultKeyStore()

        let storage = try TeamDriveStorage(
            space: space,
            groupDID: Self.groupDID,
            calls: calls,
            vaultStore: vaultStore,
            marks: InMemoryDriveV3MarkStore()
        )
        let recoveryCode = try DriveSpaceCipher.generateRecoveryCode()
        var catalog = try await storage.initializeVault(recoveryCode: recoveryCode)

        // Upload a file larger than one inline block so reading it populates DriveV3Store.openedParts.
        let before = catalog
        let payload = Data(repeating: 0x5A, count: 393_216)
        let source = DriveMemoryBlocks(payload)
        let version = DriveVersion(size: Int64(payload.count), blocks: source.keys)
        try catalog.insert(DriveItem(parent: nil, name: "SharedSpec.bin", kind: .file, versions: [version]))
        catalog = try await storage.save(catalog, replacing: before, from: source)

        let savedVersion = try #require(catalog.items.values.first { $0.name == "SharedSpec.bin" }?.current)
        let parts = try await storage.parts(of: savedVersion)
        let firstPart = try #require(parts.first)
        _ = try await storage.get(firstPart)

        #expect(await storage.store.hasCachedKeysForTesting)
        #expect(await storage.store.openedPartCountForTesting > 0)
        #expect(await storage.v3Storage.hasCachedStateForTesting)

        // Simulate DriveBackgroundSyncRunner locking the Team Drive Space via SpaceVaultLockRegistry.shared.
        try vaultStore.removeRecoveryCode(for: uniqueURI)
        SpaceVaultLockRegistry.shared.lockSpace(uniqueURI)

        await #expect(throws: DriveError.vaultLocked) {
            _ = try await storage.store.keys()
        }
        await #expect(throws: DriveError.vaultLocked) {
            _ = try await storage.load()
        }
        for _ in 0..<100 {
            let keysCleared = !(await storage.store.hasCachedKeysForTesting)
            let partsCleared = await storage.store.openedPartCountForTesting == 0
            let stateCleared = !(await storage.v3Storage.hasCachedStateForTesting)
            if keysCleared && partsCleared && stateCleared {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!(await storage.store.hasCachedKeysForTesting))
        #expect(await storage.store.openedPartCountForTesting == 0)
        #expect(!(await storage.v3Storage.hasCachedStateForTesting))
    }

    @Test("TeamDriveStorage unregisters from SpaceVaultLockRegistry on deallocation")
    func teamDriveStorageUnregistersOnDeallocation() async throws {
        let registry = SpaceVaultLockRegistry(notificationCenter: NotificationCenter())
        let uniqueURI = "at:space/\(Self.groupDID)/\(DriveV3GroupHost.teamDriveSpaceType)/dealloc-\(UUID().uuidString.lowercased())"
        let space = try SpaceRef(uriString: uniqueURI)
        let calls = TeamDriveTestCalls(policy: Self.makeGroupPolicy(publicRead: false))

        do {
            let storage = try TeamDriveStorage(
                space: space,
                groupDID: Self.groupDID,
                calls: calls,
                vaultStore: InMemoryDriveVaultKeyStore(),
                marks: InMemoryDriveV3MarkStore(),
                lockRegistry: registry
            )
            #expect(storage.spaceURI == uniqueURI)
            #expect(registry.registeredCacheCount(for: uniqueURI) == 2)
        }

        for _ in 0..<100 where registry.registeredCacheCount(for: uniqueURI) != 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(registry.registeredCacheCount(for: uniqueURI) == 0)
    }

    @MainActor
    @Test("DriveFinderController.handleAccountRemoved(did:) locks orphaned Team Shared Drive Space URIs")
    func finderControllerHandleAccountRemovedLocksOrphanedTeamDrives() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let removedDID = "did:plc:removed-\(UUID().uuidString.lowercased())"
        let remainingDID = "did:plc:remaining-\(UUID().uuidString.lowercased())"
        let orphanedURI = "at:space/\(Self.groupDID)/\(DriveV3GroupHost.teamDriveSpaceType)/orphan-\(UUID().uuidString.lowercased())"
        let remainingURI = "at:space/\(Self.groupDID)/\(DriveV3GroupHost.teamDriveSpaceType)/keep-\(UUID().uuidString.lowercased())"
        let sharedURI = "at:space/\(Self.groupDID)/\(DriveV3GroupHost.teamDriveSpaceType)/shared-\(UUID().uuidString.lowercased())"

        let configStore = DriveSharedConfigStore(root: dir.root)
        try await configStore.saveConfig(
            DriveFinderConfig(
                enabledAccountDIDs: [removedDID, remainingDID],
                enabledTeamDrives: [
                    DrivePersistedTeamDriveRecord(
                        spaceURI: orphanedURI,
                        groupDID: Self.groupDID,
                        accountDID: removedDID,
                        displayName: "Orphaned Team Drive"
                    ),
                    DrivePersistedTeamDriveRecord(
                        spaceURI: remainingURI,
                        groupDID: Self.groupDID,
                        accountDID: remainingDID,
                        displayName: "Remaining Team Drive"
                    ),
                    DrivePersistedTeamDriveRecord(
                        spaceURI: sharedURI,
                        groupDID: Self.groupDID,
                        accountDID: removedDID,
                        displayName: "Shared Team Drive"
                    ),
                    DrivePersistedTeamDriveRecord(
                        spaceURI: sharedURI,
                        groupDID: Self.groupDID,
                        accountDID: remainingDID,
                        displayName: "Shared Team Drive"
                    ),
                ]
            )
        )

        let registry = SpaceVaultLockRegistry(notificationCenter: NotificationCenter())
        let calls = TeamDriveTestCalls(policy: Self.makeGroupPolicy(publicRead: false))
        let orphanedStorage = try TeamDriveStorage(
            space: try SpaceRef(uriString: orphanedURI),
            groupDID: Self.groupDID,
            calls: calls,
            vaultStore: InMemoryDriveVaultKeyStore(),
            marks: InMemoryDriveV3MarkStore(),
            lockRegistry: registry
        )
        let recoveryCode = try DriveSpaceCipher.generateRecoveryCode()
        _ = try await orphanedStorage.initializeVault(recoveryCode: recoveryCode)
        #expect(await orphanedStorage.store.hasCachedKeysForTesting)

        let controller = DriveFinderController(
            library: DriveLibrary(root: dir.root),
            configStore: configStore,
            isDisabled: true,
            lockRegistry: registry
        )
        await controller.handleAccountRemoved(did: removedDID)

        #expect(registry.currentEpoch(for: orphanedURI) == 1)
        #expect(registry.currentEpoch(for: remainingURI) == 0)
        #expect(registry.currentEpoch(for: sharedURI) == 0)
        for _ in 0..<100 {
            if !(await orphanedStorage.store.hasCachedKeysForTesting) {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!(await orphanedStorage.store.hasCachedKeysForTesting))
    }

    @Test("TeamDrivesModel normalizes HTTPS group hosts, default drive names, and detailed role validation")
    func teamDriveHostNormalizationDefaultNamesAndRoleValidation() {
        #expect(TeamDrivesModel.normalizedGroupHostURL(from: "https://groups.tidder.online")?.absoluteString == "https://groups.tidder.online")
        #expect(TeamDrivesModel.normalizedGroupHostURL(from: "groups.tidder.online")?.absoluteString == "https://groups.tidder.online")
        #expect(TeamDrivesModel.normalizedGroupHostURL(from: "http://groups.tidder.online") == nil)
        #expect(TeamDrivesModel.normalizedGroupHostURL(from: "   ") == nil)

        #expect(TeamDriveDiscoveryParser.defaultDriveName(forSkey: "design-docs") == "Team Drive · design-docs")
        let uuidKey = "12345678-1234-1234-1234-1234567890ab"
        #expect(TeamDriveDiscoveryParser.defaultDriveName(forSkey: uuidKey) == "Team Drive · 12345678")

        #expect(TeamDriveRoleGrantDraft.validationError(for: TeamDriveRoleGrantDraft.defaultDrafts) == nil)
        #expect(TeamDriveRoleGrantDraft.validationError(for: [])?.contains("at least one") == true)
        #expect(TeamDriveRoleGrantDraft.validationError(for: [TeamDriveRoleGrantDraft(role: " ", read: true, write: false)])?.contains("role name") == true)
        #expect(TeamDriveRoleGrantDraft.validationError(for: [
            TeamDriveRoleGrantDraft(role: "member", read: true, write: true),
            TeamDriveRoleGrantDraft(role: "member", read: true, write: false),
        ])?.contains("Duplicate") == true)
        #expect(TeamDriveRoleGrantDraft.validationError(for: [TeamDriveRoleGrantDraft(role: "guest", read: false, write: false)])?.contains("Read, Write") == true)
    }

    @Test("TeamDriveFinderReadiness maps controller and sync health states cleanly")
    func teamDriveFinderReadinessStates() {
        let baseStatus = DriveDomainSyncStatus(
            domainID: "team-test",
            accountDID: Self.accountDID,
            displayName: "Team Drive",
            state: .upToDate,
            pendingChangesCount: 0
        )

        #expect(TeamDriveFinderReadiness.evaluate(isControllerDisabled: true, isMounted: true, isBusy: false, syncStatus: baseStatus) == .unavailable)
        #expect(TeamDriveFinderReadiness.evaluate(isControllerDisabled: false, isMounted: false, isBusy: true, syncStatus: nil) == .mounting)
        #expect(TeamDriveFinderReadiness.evaluate(isControllerDisabled: false, isMounted: false, isBusy: false, syncStatus: nil) == .notMounted)
        #expect(TeamDriveFinderReadiness.evaluate(isControllerDisabled: false, isMounted: true, isBusy: false, syncStatus: baseStatus) == .mountedUpToDate)

        var locked = baseStatus
        locked.state = .vaultLocked
        #expect(TeamDriveFinderReadiness.evaluate(isControllerDisabled: false, isMounted: true, isBusy: false, syncStatus: locked) == .vaultLocked)

        var pending = baseStatus
        pending.state = .pendingUpload
        pending.pendingChangesCount = 3
        #expect(TeamDriveFinderReadiness.evaluate(isControllerDisabled: false, isMounted: true, isBusy: false, syncStatus: pending) == .pendingUpload(3))
    }
}

private actor TeamDriveTestCalls: DriveV3Calls {
    private let policy: ComAtprotoSpaceGetSpace.OutputPolicyUnion
    private var records: [String: (collection: NSID, rkey: RecordKey, value: ATProtocolUnknown)] = [:]
    private var blobs: [String: Data] = [:]
    private var revCounter = 0

    init(policy: ComAtprotoSpaceGetSpace.OutputPolicyUnion) {
        self.policy = policy
    }

    func serializedPayloadString() throws -> String {
        let encodedRecords = try JSONEncoder().encode(Array(records.values.map(\.value)))
        var combined = Data(encodedRecords)
        for blob in blobs.values {
            combined.append(blob)
        }
        return String(decoding: combined, as: UTF8.self)
    }

    func getSpace(_ input: ComAtprotoSpaceGetSpace.Parameters) async throws -> ComAtprotoSpaceGetSpace.Output {
        ComAtprotoSpaceGetSpace.Output(space: input.space, policy: policy)
    }

    func listRecords(_ input: ComAtprotoSpaceListRecords.Parameters) async throws -> ComAtprotoSpaceListRecords.Output {
        let prefix = input.collection.map { "\(input.repo.didString())|\($0.description)|" } ?? "\(input.repo.didString())|"
        let matching = try records
            .filter { $0.key.hasPrefix(prefix) }
            .sorted { $0.key < $1.key }
            .map { _, entry in
                try ComAtprotoSpaceListRecords.Record(
                    collection: entry.collection,
                    rkey: entry.rkey,
                    cid: CIDString(cidString: CID.fromBlob(Data(entry.rkey.description.utf8)).string),
                    value: input.excludeValues == true ? nil : entry.value
                )
            }
        return ComAtprotoSpaceListRecords.Output(cursor: nil, records: matching)
    }

    func getRecord(_ input: ComAtprotoSpaceGetRecord.Parameters) async throws -> ComAtprotoSpaceGetRecord.Output {
        let key = "\(input.repo.didString())|\(input.collection.description)|\(input.rkey.description)"
        guard let entry = records[key] else {
            throw ATProtoXRPCError(error: "RecordNotFound", statusCode: 404)
        }
        let uri = try input.space.recordURI(
            authorDID: input.repo.didString(),
            collection: input.collection.description,
            recordKey: input.rkey.description
        )
        return ComAtprotoSpaceGetRecord.Output(
            uri: uri,
            cid: try CIDString(cidString: CID.fromBlob(Data(key.utf8)).string),
            value: entry.value
        )
    }

    func listRepoOps(_ input: ComAtprotoSpaceListRepoOps.Parameters) async throws -> ComAtprotoSpaceListRepoOps.Output {
        throw ATProtoXRPCError(error: "RepoNotFound", statusCode: 404)
    }

    func getLatestCommit(_ input: ComAtprotoSpaceGetLatestCommit.Parameters) async throws -> ComAtprotoSpaceGetLatestCommit.Output {
        throw ATProtoXRPCError(error: "RepoNotFound", statusCode: 404)
    }

    func applyWrites(_ input: ComAtprotoSpaceApplyWrites.Input) async throws {
        revCounter += 1
        for write in input.writes {
            switch write {
            case let .comAtprotoSpaceApplyWritesCreate(create):
                let rkey = try create.rkey ?? RecordKey(keyString: "auto-\(revCounter)")
                let key = "\(input.repo.didString())|\(create.collection.description)|\(rkey.description)"
                records[key] = (create.collection, rkey, create.value)
            case let .comAtprotoSpaceApplyWritesUpdate(update):
                let key = "\(input.repo.didString())|\(update.collection.description)|\(update.rkey.description)"
                records[key] = (update.collection, update.rkey, update.value)
            case let .comAtprotoSpaceApplyWritesDelete(delete):
                let key = "\(input.repo.didString())|\(delete.collection.description)|\(delete.rkey.description)"
                records.removeValue(forKey: key)
            }
        }
    }

    func uploadBlob(_ bytes: Data) async throws -> ComAtprotoRepoUploadBlob.Output {
        let cid = CID.fromBlob(bytes)
        blobs[cid.string] = bytes
        return ComAtprotoRepoUploadBlob.Output(
            blob: Blob(
                type: "blob",
                ref: ATProtoLink(cid: cid),
                mimeType: "application/octet-stream",
                size: bytes.count
            )
        )
    }

    func getBlob(_ input: ComAtprotoSpaceGetBlob.Parameters) async throws -> Data {
        guard let bytes = blobs[input.cid.string] else {
            throw ATProtoXRPCError(error: "BlobNotFound", statusCode: 404)
        }
        return bytes
    }
}
