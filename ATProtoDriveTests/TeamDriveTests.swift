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
            marks: InMemoryDriveV3MarkStore(),
            lockRegistry: SpaceVaultLockRegistry(notificationCenter: NotificationCenter())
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
            marks: InMemoryDriveV3MarkStore(),
            lockRegistry: SpaceVaultLockRegistry(notificationCenter: NotificationCenter())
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
            marks: InMemoryDriveV3MarkStore(),
            lockRegistry: SpaceVaultLockRegistry(notificationCenter: NotificationCenter())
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
            marks: InMemoryDriveV3MarkStore(),
            lockRegistry: SpaceVaultLockRegistry(notificationCenter: NotificationCenter())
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
            marks: InMemoryDriveV3MarkStore(),
            lockRegistry: SpaceVaultLockRegistry(notificationCenter: NotificationCenter())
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

    // MARK: - Lock Registry Integration (#140)

    @Test("SpaceVaultLockRegistry.shared.lockSpace invalidates cached keys and opened parts on live TeamDriveStorage")
    func backgroundSyncLockSpaceInvalidatesLiveTeamDriveStorage() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let uniqueURI = "at:space/\(Self.groupDID)/\(DriveV3GroupHost.teamDriveSpaceType)/sync-lock-\(UUID().uuidString.lowercased())"
        let space = try SpaceRef(uriString: uniqueURI)
        let calls = TeamDriveTestCalls(policy: Self.makeGroupPolicy(publicRead: false))
        let vaultStore = InMemoryDriveVaultKeyStore()

        let storage = try TeamDriveStorage(
            space: space,
            groupDID: Self.groupDID,
            calls: calls,
            vaultStore: vaultStore,
            marks: InMemoryDriveV3MarkStore(),
            journal: try DriveV3Journal(file: directory.root.appendingPathComponent("uploads.json"))
        )
        let recoveryCode = try DriveSpaceCipher.generateRecoveryCode()
        var catalog = try await storage.initializeVault(recoveryCode: recoveryCode)

        // Upload a file larger than one inline block so reading it populates DriveV3Store.openedParts.
        let before = catalog
        let payload = Data(repeating: 0x5A, count: DriveFormat.blockSize + 1_024)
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

    // MARK: - Authority-Session Validation & Error Mapping (#118)

    @MainActor
    @Test("TeamDrivesModel resolves signing authority account and rejects missing group session with groupAuthorityRequired")
    func authoritySessionValidationAndErrorMapping() async throws {
        let memberClient = await ATProtoClient(baseURL: try #require(URL(string: "https://example.invalid")))
        let memberResolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: memberClient))
        let memberAccount = AccountStore.Account(
            id: Self.accountDID,
            handle: "member.example",
            client: memberClient,
            credentials: SpaceCredentialManager(client: memberClient, resolver: memberResolver),
            authMode: .publicOAuth
        )

        let groupClient = await ATProtoClient(baseURL: try #require(URL(string: "https://example.invalid")))
        let groupResolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: groupClient))
        let groupAccount = AccountStore.Account(
            id: Self.groupDID,
            handle: "eng.groups.example",
            client: groupClient,
            credentials: SpaceCredentialManager(client: groupClient, resolver: groupResolver),
            authMode: .publicOAuth
        )

        // When only the personal member account is connected, resolving the group DID returns nil
        #expect(
            TeamDrivesModel.resolveSigningAccount(
                for: Self.groupDID,
                currentAccount: memberAccount,
                availableAccounts: [memberAccount]
            ) == nil
        )
        // Resolving the current account DID returns the current account
        #expect(
            TeamDrivesModel.resolveSigningAccount(
                for: Self.accountDID,
                currentAccount: memberAccount,
                availableAccounts: [memberAccount]
            )?.id == Self.accountDID
        )
        // When the group authority account is also signed in, resolution selects it explicitly
        #expect(
            TeamDrivesModel.resolveSigningAccount(
                for: Self.groupDID,
                currentAccount: memberAccount,
                availableAccounts: [memberAccount, groupAccount]
            )?.id == Self.groupDID
        )

        // Attempting to create a Team Drive without a connected group authority session throws
        // DriveError.groupAuthorityRequired (never DriveError.accountChanged)
        let suiteName = "TeamDriveTests.authority.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = TeamDrivesModel(userDefaults: defaults)
        let recoveryCode = try DriveSpaceCipher.generateRecoveryCode()
        await #expect(throws: DriveError.groupAuthorityRequired) {
            _ = try await model.createTeamDrive(
                groupDID: Self.groupDID,
                groupHandle: "eng.groups.example",
                groupDisplayName: "Engineering",
                driveName: "Engineering Docs",
                skey: "design-docs",
                drafts: TeamDriveRoleGrantDraft.defaultDrafts,
                unlisted: true,
                recoveryCode: recoveryCode,
                account: memberAccount,
                availableAccounts: [memberAccount]
            )
        }

        // DriveV3TeamDriveBridge.createTeamDriveSpace also throws groupAuthorityRequired when activeDID != groupDID
        let bridge = DriveV3TeamDriveBridge(client: memberClient)
        await #expect(throws: DriveError.groupAuthorityRequired) {
            _ = try await bridge.createTeamDriveSpace(
                groupDID: Self.groupDID,
                skey: "design-docs",
                roles: DriveV3TeamDriveBridge.defaultTeamRoles,
                unlisted: true
            )
        }
        #expect(DriveError.groupAuthorityRequired.localizedDescription != DriveError.accountChanged.localizedDescription)
    }

    // MARK: - Per-Account Local Persistence (#118)

    @MainActor
    @Test("TeamDriveLocalStore persists display names and custom Team Drive URIs per account across reloads")
    func localPersistenceOfDisplayNamesAndCustomURIs() async throws {
        let suiteName = "TeamDriveTests.persistence.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let space = try Self.makeSpaceRef()
        let legacyURI = "at://\(Self.groupDID)/space/\(DriveV3GroupHost.teamDriveSpaceType)/design-docs"
        let otherAccountDID = "did:plc:otherteamdrivemember0000000"

        // Persist custom URI using legacy alpha format and verify normalization + SpaceListModel sync
        TeamDriveLocalStore.addCustomSpaceURI(
            legacyURI,
            for: Self.accountDID,
            syncSpaceList: true,
            userDefaults: defaults
        )
        #expect(TeamDriveLocalStore.loadCustomSpaceURIs(for: Self.accountDID, userDefaults: defaults) == [Self.spaceURI])
        #expect(SpaceListModel.loadCustomSpaceURIs(for: Self.accountDID, userDefaults: defaults) == [Self.spaceURI])
        #expect(TeamDriveLocalStore.loadCustomSpaceURIs(for: otherAccountDID, userDefaults: defaults).isEmpty)

        // Persist custom display name and verify per-account isolation and fallback
        TeamDriveLocalStore.saveDisplayName(
            "  Engineering Docs  ",
            for: legacyURI,
            accountDID: Self.accountDID,
            userDefaults: defaults
        )
        #expect(
            TeamDriveLocalStore.resolvedDisplayName(for: space, accountDID: Self.accountDID, userDefaults: defaults)
                == "Engineering Docs"
        )
        #expect(
            TeamDriveLocalStore.resolvedDisplayName(for: space, accountDID: otherAccountDID, userDefaults: defaults)
                == TeamDriveDiscoveryParser.defaultDriveName(forSkey: space.skey)
        )

        // Simulate reload / app restart with a fresh TeamDrivesModel sharing the same UserDefaults
        let reloadedModel = TeamDrivesModel(userDefaults: defaults)
        let calls = TeamDriveTestCalls(policy: Self.makeGroupPolicy(publicRead: false))
        let group = DiscoveredAtmosphereGroup(
            did: Self.groupDID,
            handle: "eng.groups.example",
            displayName: "Engineering",
            description: nil,
            roles: ["member"],
            spaceURIs: [Self.spaceURI]
        )
        let inspected = await reloadedModel.inspectTeamDriveSpace(
            ref: space,
            group: group,
            calls: calls,
            accountDID: Self.accountDID
        )
        #expect(inspected.driveName == "Engineering Docs")
        #expect(inspected.metadata.displayTitle == "Engineering Docs")
        #expect(inspected.inspectionStatus == .valid)
    }

    // MARK: - Role-Based Read-Only Gating & E2EE Vault Unlock (#118)

    @Test("Role-based canWrite derivation, legacy metadata decoding, and viewer Labyrinth vault unlock")
    func roleBasedReadOnlyAndVaultUnlock() async throws {
        let grants = [
            SpaceGroupRoleGrant(role: "admin", read: true, write: true),
            SpaceGroupRoleGrant(role: "viewer", read: true, write: false),
        ]
        #expect(TeamDrivesModel.effectiveCanWrite(memberRoles: ["admin"], roleGrants: grants) == true)
        #expect(TeamDrivesModel.effectiveCanWrite(memberRoles: ["viewer", "admin"], roleGrants: grants) == true)
        #expect(TeamDrivesModel.effectiveCanWrite(memberRoles: ["viewer"], roleGrants: grants) == false)
        #expect(TeamDrivesModel.effectiveCanWrite(memberRoles: [], roleGrants: grants) == false)
        #expect(TeamDrivesModel.effectiveCanWrite(memberRoles: ["admin"], roleGrants: []) == false)

        // Legacy TeamDriveMetadata JSON without canWrite defaults safely to false (read-only)
        let legacyMetadataJSON = Data("""
        {
          "spaceURI": "\(Self.spaceURI)",
          "groupDID": "\(Self.groupDID)",
          "groupHandle": "eng.groups.example",
          "groupDisplayName": "Engineering",
          "driveName": "Engineering Docs",
          "roleGrants": [
            { "role": "viewer", "read": true, "write": false, "permissions": [] }
          ],
          "publicRead": false,
          "unlisted": true
        }
        """.utf8)
        let decodedLegacy = try JSONDecoder().decode(TeamDriveMetadata.self, from: legacyMetadataJSON)
        #expect(decodedLegacy.canWrite == false)
        #expect(decodedLegacy.driveName == "Engineering Docs")

        // Initialize an encrypted Team Drive as an admin, then unlock and read it as a viewer
        let space = try Self.makeSpaceRef()
        let calls = TeamDriveTestCalls(policy: Self.makeGroupPolicy(
            publicRead: false,
            grants: [
                ["role": .string("admin"), "read": .bool(true), "write": .bool(true)],
                ["role": .string("viewer"), "read": .bool(true), "write": .bool(false)],
            ]
        ))
        let recoveryCode = try DriveSpaceCipher.generateRecoveryCode()
        let writerStorage = try TeamDriveStorage(
            space: space,
            groupDID: Self.groupDID,
            calls: calls,
            vaultStore: InMemoryDriveVaultKeyStore(),
            marks: InMemoryDriveV3MarkStore(),
            lockRegistry: SpaceVaultLockRegistry(notificationCenter: NotificationCenter())
        )
        var catalog = try await writerStorage.initializeVault(recoveryCode: recoveryCode)
        let before = catalog
        _ = try catalog.createFolder(named: "Quarterly Reports", parent: nil)
        _ = try await writerStorage.save(catalog, replacing: before)

        let viewerVaultStore = InMemoryDriveVaultKeyStore()
        let viewerStorage = try TeamDriveStorage(
            space: space,
            groupDID: Self.groupDID,
            calls: calls,
            vaultStore: viewerVaultStore,
            marks: InMemoryDriveV3MarkStore(),
            lockRegistry: SpaceVaultLockRegistry(notificationCenter: NotificationCenter())
        )
        await #expect(throws: DriveError.vaultLocked) {
            _ = try await viewerStorage.load()
        }
        try await viewerStorage.unlock(with: recoveryCode)
        let loadedCatalog = try await viewerStorage.load()
        #expect(loadedCatalog.items.values.contains { $0.name == "Quarterly Reports" })
    }

    // MARK: - Typed Space Inspection States & Inline Retry (#118)

    @MainActor
    @Test("inspectTeamDriveSpace classifies policy violations vs fetch failures and retryInspection recovers")
    func typedInspectionStatesAndRetry() async throws {
        let suiteName = "TeamDriveTests.inspection.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let space = try Self.makeSpaceRef()
        TeamDriveLocalStore.saveDisplayName("Design Docs", for: Self.spaceURI, accountDID: Self.accountDID, userDefaults: defaults)
        let model = TeamDrivesModel(userDefaults: defaults)
        let viewerGroup = DiscoveredAtmosphereGroup(
            did: Self.groupDID,
            handle: "eng.groups.example",
            displayName: "Engineering",
            description: nil,
            roles: ["viewer"],
            spaceURIs: [Self.spaceURI]
        )

        // 1. Public-read group policy -> .policyInvalid
        let publicCalls = TeamDriveTestCalls(policy: Self.makeGroupPolicy(publicRead: true))
        let publicInspected = await model.inspectTeamDriveSpace(
            ref: space,
            group: viewerGroup,
            calls: publicCalls,
            accountDID: Self.accountDID
        )
        if case .policyInvalid = publicInspected.inspectionStatus {
            #expect(publicInspected.canWrite == false)
        } else {
            Issue.record("Expected .policyInvalid for publicRead == true, got \(publicInspected.inspectionStatus)")
        }

        // 2. Empty grants -> .policyInvalid
        let emptyGrantsCalls = TeamDriveTestCalls(policy: Self.makeGroupPolicy(publicRead: false, grants: []))
        let emptyInspected = await model.inspectTeamDriveSpace(
            ref: space,
            group: viewerGroup,
            calls: emptyGrantsCalls,
            accountDID: Self.accountDID
        )
        if case .policyInvalid = emptyInspected.inspectionStatus {
            #expect(emptyInspected.canWrite == false)
        } else {
            Issue.record("Expected .policyInvalid for empty grants, got \(emptyInspected.inspectionStatus)")
        }

        // 3. Non-group policy -> .policyInvalid
        let nonGroupPolicy: ComAtprotoSpaceGetSpace.OutputPolicyUnion = .unexpected(
            ATProtocolUnknown(data: .object(["$type": .string("com.example.custom.policy")]))
        )
        let nonGroupCalls = TeamDriveTestCalls(policy: nonGroupPolicy)
        let nonGroupInspected = await model.inspectTeamDriveSpace(
            ref: space,
            group: viewerGroup,
            calls: nonGroupCalls,
            accountDID: Self.accountDID
        )
        if case .policyInvalid = nonGroupInspected.inspectionStatus {
            #expect(nonGroupInspected.canWrite == false)
        } else {
            Issue.record("Expected .policyInvalid for non-group policy, got \(nonGroupInspected.inspectionStatus)")
        }

        // 4. DriveError.wrongPolicy thrown by transport -> .policyInvalid
        let wrongPolicyCalls = TeamDriveTestCalls(policy: Self.makeGroupPolicy(), getSpaceError: DriveError.wrongPolicy)
        let wrongPolicyInspected = await model.inspectTeamDriveSpace(
            ref: space,
            group: viewerGroup,
            calls: wrongPolicyCalls,
            accountDID: Self.accountDID
        )
        if case .policyInvalid = wrongPolicyInspected.inspectionStatus {
            #expect(wrongPolicyInspected.canWrite == false)
        } else {
            Issue.record("Expected .policyInvalid for DriveError.wrongPolicy, got \(wrongPolicyInspected.inspectionStatus)")
        }

        // 5. Transient network / offline failure -> .fetchFailed with diagnostic text, then retry recovers
        let transientError = URLError(.notConnectedToInternet)
        let flakyCalls = TeamDriveTestCalls(policy: Self.makeGroupPolicy(
            publicRead: false,
            grants: [
                ["role": .string("admin"), "read": .bool(true), "write": .bool(true)],
                ["role": .string("viewer"), "read": .bool(true), "write": .bool(false)],
            ]
        ), getSpaceError: transientError)

        await model.retryInspection(for: Self.spaceURI, accountDID: Self.accountDID, calls: flakyCalls)
        let failedRow = try #require(model.drive(for: Self.spaceURI))
        if case let .fetchFailed(message) = failedRow.inspectionStatus {
            #expect(message == DriveBrowser.describe(transientError))
            #expect(failedRow.driveName == "Design Docs")
            #expect(failedRow.canWrite == false)
        } else {
            Issue.record("Expected .fetchFailed for URLError.notConnectedToInternet, got \(failedRow.inspectionStatus)")
        }

        // Clear transient error and retry the same row -> transitions cleanly to .valid
        await flakyCalls.setGetSpaceError(nil)
        await model.retryInspection(for: Self.spaceURI, accountDID: Self.accountDID, calls: flakyCalls)
        let recoveredRow = try #require(model.drive(for: Self.spaceURI))
        #expect(recoveredRow.inspectionStatus == .valid)
        #expect(recoveredRow.driveName == "Design Docs")
        #expect(!model.retryingSpaceURIs.contains(Self.spaceURI))
    }

    @Test("Space authority retains write access without group role list while non-authority fails closed")
    @MainActor
    func spaceAuthorityRetainsWriteAccessWithoutGroupRolesWhileNonAuthorityFailsClosed() async throws {
        let grants = [
            SpaceGroupRoleGrant(role: "admin", read: true, write: true),
            SpaceGroupRoleGrant(role: "viewer", read: true, write: false),
        ]

        // Direct helper checks: authority gets write access even with empty roles; non-authority fails closed.
        #expect(TeamDrivesModel.effectiveCanWrite(
            accountDID: Self.groupDID,
            spaceDID: Self.groupDID,
            memberRoles: [],
            roleGrants: grants
        ) == true)
        #expect(TeamDrivesModel.effectiveCanWrite(
            accountDID: Self.accountDID,
            spaceDID: Self.groupDID,
            memberRoles: [],
            roleGrants: grants
        ) == false)
        #expect(TeamDrivesModel.effectiveCanWrite(
            accountDID: Self.accountDID,
            spaceDID: Self.groupDID,
            memberRoles: ["viewer"],
            roleGrants: grants
        ) == false)
        #expect(TeamDrivesModel.effectiveCanWrite(
            accountDID: Self.accountDID,
            spaceDID: Self.groupDID,
            memberRoles: ["admin"],
            roleGrants: grants
        ) == true)

        let suiteName = "TeamDriveTests.authorityWrite.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = TeamDrivesModel(userDefaults: defaults)
        let space = try SpaceRef(uriString: Self.spaceURI)
        let validCalls = TeamDriveTestCalls(policy: Self.makeGroupPolicy(
            publicRead: false,
            grants: [
                ["role": .string("admin"), "read": .bool(true), "write": .bool(true)],
                ["role": .string("viewer"), "read": .bool(true), "write": .bool(false)],
            ]
        ))

        // 1. Authority with nil group (un-discovered / custom group DID) and valid policy -> canWrite == true
        let authorityWithoutGroup = await model.inspectTeamDriveSpace(
            ref: space,
            group: nil,
            calls: validCalls,
            accountDID: Self.groupDID
        )
        #expect(authorityWithoutGroup.inspectionStatus == .valid)
        #expect(authorityWithoutGroup.canWrite == true)

        // 2. Authority with local-store fallback group (roles: []) and valid policy -> canWrite == true
        let fallbackGroup = DiscoveredAtmosphereGroup(
            did: Self.groupDID,
            handle: "group.test",
            displayName: "Group",
            description: nil,
            roles: [],
            spaceURIs: [Self.spaceURI]
        )
        let authorityWithFallback = await model.inspectTeamDriveSpace(
            ref: space,
            group: fallbackGroup,
            calls: validCalls,
            accountDID: Self.groupDID
        )
        #expect(authorityWithFallback.inspectionStatus == .valid)
        #expect(authorityWithFallback.canWrite == true)

        // 3. Authority with invalid policy (publicRead == true) still fails closed -> canWrite == false
        let invalidCalls = TeamDriveTestCalls(policy: Self.makeGroupPolicy(publicRead: true))
        let authorityInvalidPolicy = await model.inspectTeamDriveSpace(
            ref: space,
            group: fallbackGroup,
            calls: invalidCalls,
            accountDID: Self.groupDID
        )
        if case .policyInvalid = authorityInvalidPolicy.inspectionStatus {
            #expect(authorityInvalidPolicy.canWrite == false)
        } else {
            Issue.record("Expected .policyInvalid for publicRead Team Drive, got \(authorityInvalidPolicy.inspectionStatus)")
        }

        // 4. Non-authority member with empty fallback roles and valid policy stays fail-closed -> canWrite == false
        let nonAuthorityFallback = await model.inspectTeamDriveSpace(
            ref: space,
            group: fallbackGroup,
            calls: validCalls,
            accountDID: Self.accountDID
        )
        #expect(nonAuthorityFallback.inspectionStatus == .valid)
        #expect(nonAuthorityFallback.canWrite == false)
    }

    // MARK: - DriveReplica Persistence, Local Store Removal, Policy Update & Member Parsing

    @Test("TeamDriveStorage backed by DriveReplica stores state inside replica directory without temp journal fallback")
    func teamDriveStorageWithReplicaAvoidsTempJournalFallback() async throws {
        let space = try Self.makeSpaceRef()
        let calls = TeamDriveTestCalls(policy: Self.makeGroupPolicy(publicRead: false))
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("team-replica-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let digest = DriveFormat.digest(Data(Self.spaceURI.utf8))
        let fallbackTempJournal = FileManager.default.temporaryDirectory
            .appendingPathComponent("atprotodrive-team-journal-\(digest).json")
        try? FileManager.default.removeItem(at: fallbackTempJournal)

        let replica = DriveReplica(root: root, account: TeamDriveMetadata.replicaKey(for: Self.spaceURI))
        let storage = try TeamDriveStorage(
            space: space,
            groupDID: Self.groupDID,
            calls: calls,
            vaultStore: InMemoryDriveVaultKeyStore(),
            marks: InMemoryDriveV3MarkStore(),
            replica: replica,
            lockRegistry: SpaceVaultLockRegistry(notificationCenter: NotificationCenter())
        )
        let recoveryCode = try DriveSpaceCipher.generateRecoveryCode()
        var catalog = try await storage.initializeVault(recoveryCode: recoveryCode)
        let before = catalog
        let payload = Data("Replica-backed team file".utf8)
        let source = DriveMemoryBlocks(payload)
        let version = DriveVersion(size: Int64(payload.count), blocks: source.keys)
        try catalog.insert(DriveItem(parent: nil, name: "Notes.txt", kind: .file, versions: [version]))
        catalog = try await storage.save(catalog, replacing: before, from: source)
        #expect(catalog.revision == 2)

        #expect(FileManager.default.fileExists(atPath: replica.stateFile.path))
        #expect(!FileManager.default.fileExists(atPath: fallbackTempJournal.path))
    }

    @Test("TeamDriveLocalStore removeCustomSpaceURI and saveDisplayName persist and sync with SpaceListModel")
    func localStoreRenameAndRemovePersistence() throws {
        let suiteName = "team-drive-local-store-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        TeamDriveLocalStore.addCustomSpaceURI(
            Self.spaceURI,
            for: Self.accountDID,
            syncSpaceList: true,
            userDefaults: defaults
        )
        TeamDriveLocalStore.saveDisplayName(
            "Design Specs",
            for: Self.spaceURI,
            accountDID: Self.accountDID,
            userDefaults: defaults
        )

        #expect(TeamDriveLocalStore.loadCustomSpaceURIs(for: Self.accountDID, userDefaults: defaults) == [Self.spaceURI])
        #expect(SpaceListModel.loadCustomSpaceURIs(for: Self.accountDID, userDefaults: defaults).contains(Self.spaceURI))
        #expect(TeamDriveLocalStore.displayName(for: Self.spaceURI, accountDID: Self.accountDID, userDefaults: defaults) == "Design Specs")

        TeamDriveLocalStore.saveDisplayName(
            "Design Architecture",
            for: Self.spaceURI,
            accountDID: Self.accountDID,
            userDefaults: defaults
        )
        #expect(TeamDriveLocalStore.displayName(for: Self.spaceURI, accountDID: Self.accountDID, userDefaults: defaults) == "Design Architecture")

        TeamDriveLocalStore.removeCustomSpaceURI(
            Self.spaceURI,
            for: Self.accountDID,
            syncSpaceList: true,
            userDefaults: defaults
        )
        TeamDriveLocalStore.removeDisplayName(
            for: Self.spaceURI,
            accountDID: Self.accountDID,
            userDefaults: defaults
        )

        #expect(TeamDriveLocalStore.loadCustomSpaceURIs(for: Self.accountDID, userDefaults: defaults).isEmpty)
        #expect(!SpaceListModel.loadCustomSpaceURIs(for: Self.accountDID, userDefaults: defaults).contains(Self.spaceURI))
        #expect(TeamDriveLocalStore.displayName(for: Self.spaceURI, accountDID: Self.accountDID, userDefaults: defaults) == nil)
    }

    @Test("DriveV3TeamDriveBridge.makeUpdateSpaceInput enforces private org.atgrp.policy invariants")
    func updateSpaceInputEnforcesPrivatePolicy() throws {
        let space = try Self.makeSpaceRef()
        let validGrants = [
            SpaceGroupRoleGrant(role: "admin", read: true, write: true),
            SpaceGroupRoleGrant(role: "viewer", read: true, write: false),
        ]
        let input = try DriveV3TeamDriveBridge.makeUpdateSpaceInput(
            space: space,
            roles: validGrants,
            unlisted: true
        )
        #expect(input.space == space)

        #expect(throws: DriveError.wrongPolicy) {
            _ = try DriveV3TeamDriveBridge.makeUpdateSpaceInput(space: space, roles: [], unlisted: true)
        }
        #expect(throws: DriveError.wrongPolicy) {
            _ = try DriveV3TeamDriveBridge.makeUpdateSpaceInput(
                space: space,
                roles: [SpaceGroupRoleGrant(role: "viewer", read: false, write: false)],
                unlisted: true
            )
        }
        #expect(throws: DriveError.wrongPolicy) {
            _ = try DriveV3TeamDriveBridge.makeUpdateSpaceInput(
                space: space,
                roles: [
                    SpaceGroupRoleGrant(role: "member", read: true, write: true),
                    SpaceGroupRoleGrant(role: "member", read: true, write: false),
                ],
                unlisted: true
            )
        }
        let nonTeamSpace = try SpaceRef(uriString: "at:space/\(Self.groupDID)/blue.catbird.drive.folder/other")
        #expect(throws: DriveError.wrongPolicy) {
            _ = try DriveV3TeamDriveBridge.makeUpdateSpaceInput(space: nonTeamSpace, roles: validGrants, unlisted: true)
        }
    }

    @Test("TeamDriveDiscoveryParser.parseGroupMembers parses and deduplicates Atmosphere Group members")
    func parseGroupMembersDecodesAndDeduplicates() throws {
        let json = """
        {
            "members": [
                {
                    "actor": { "did": "did:plc:bob0000000000000000000000", "handle": "bob.bsky.social" },
                    "roles": [{ "role": "editor" }]
                },
                {
                    "actor": { "did": "did:plc:alice000000000000000000000", "handle": "alice.bsky.social" },
                    "roles": [{ "role": "admin" }, { "role": "member" }]
                },
                {
                    "actor": { "did": "did:plc:bob0000000000000000000000", "handle": "bob.bsky.social" },
                    "roles": [{ "role": "duplicate" }]
                }
            ]
        }
        """
        let members = TeamDriveDiscoveryParser.parseGroupMembers(from: Data(json.utf8))
        #expect(members.count == 2)
        #expect(members[0].did == "did:plc:alice000000000000000000000")
        #expect(members[0].displayLabel == "@alice.bsky.social")
        #expect(members[0].roles == ["admin", "member"])
        #expect(members[1].did == "did:plc:bob0000000000000000000000")
        #expect(members[1].roles == ["editor"])
    }

    // MARK: - Versioned Per-Member Hybrid Key Wrapping & Rotation

    @Test("Legacy Team Drive upgrades non-destructively to per-member hybrid key wrapping and rotates cleanly on removal")
    func perMemberHybridKeyWrappingUpgradeAndRotation() async throws {
        let space = try Self.makeSpaceRef()
        let calls = TeamDriveTestCalls(policy: Self.makeGroupPolicy(publicRead: false))

        let aliceDID = "did:plc:alice000000000000000000000"
        let bobDID = "did:plc:bob0000000000000000000000"
        let carolDID = "did:plc:carol000000000000000000000"
        let daveUnenrolledDID = "did:plc:dave0000000000000000000000"

        let aliceIdentity = try DriveV3Keys.generate(space: "personal-\(aliceDID)").sharingIdentity()
        let bobIdentity = try DriveV3Keys.generate(space: "personal-\(bobDID)").sharingIdentity()
        let carolIdentity = try DriveV3Keys.generate(space: "personal-\(carolDID)").sharingIdentity()
        let publicDirectory: [String: DriveSharingPublicKey] = [
            aliceDID: aliceIdentity.publicKey,
            bobDID: bobIdentity.publicKey,
            carolDID: carolIdentity.publicKey,
        ]

        // 1. Alice creates a legacy Team Drive with only a static recovery code and uploads an epoch-1 file
        let aliceStorage = try TeamDriveStorage(
            space: space,
            groupDID: Self.groupDID,
            calls: calls,
            vaultStore: InMemoryDriveVaultKeyStore(),
            marks: InMemoryDriveV3MarkStore(),
            lockRegistry: SpaceVaultLockRegistry(notificationCenter: NotificationCenter())
        )
        let recoveryCode = try DriveSpaceCipher.generateRecoveryCode()
        var catalog = try await aliceStorage.initializeVault(recoveryCode: recoveryCode)
        let beforeLegacy = catalog
        let legacyPayload = Data("Epoch 1 historical team spec".utf8)
        let legacySource = DriveMemoryBlocks(legacyPayload)
        let legacyVersion = DriveVersion(size: Int64(legacyPayload.count), blocks: legacySource.keys)
        try catalog.insert(DriveItem(parent: nil, name: "LegacySpec.md", kind: .file, versions: [legacyVersion]))
        catalog = try await aliceStorage.save(catalog, replacing: beforeLegacy, from: legacySource)

        #expect(try await aliceStorage.keyWrappingStatus() == .legacyRecoveryCode)

        // 2. Non-destructively upgrade legacy drive to Epoch 1 per-member hybrid key wrapping
        let upgradeResult = try await aliceStorage.enableKeyWrapping(
            ownerDID: aliceDID,
            ownerHandle: "alice.test",
            ownerIdentity: aliceIdentity,
            recipients: [
                TeamDriveKeyWrappingRecipient(did: bobDID, handle: "bob.test", role: .edit, publicKey: bobIdentity.publicKey),
                TeamDriveKeyWrappingRecipient(did: carolDID, handle: "carol.test", role: .edit, publicKey: carolIdentity.publicKey),
            ],
            skippedUnenrolledDIDs: [daveUnenrolledDID]
        )
        #expect(upgradeResult.epoch == 1)
        #expect(Set(upgradeResult.wrappedMemberDIDs) == Set([aliceDID, bobDID, carolDID]))
        #expect(upgradeResult.skippedUnenrolledDIDs == [daveUnenrolledDID])

        let statusEpoch1 = try await aliceStorage.keyWrappingStatus()
        if case let .wrapped(epoch, owner, recipients) = statusEpoch1 {
            #expect(epoch == 1)
            #expect(owner == aliceDID)
            #expect(Set(recipients) == Set([aliceDID, bobDID, carolDID]))
        } else {
            Issue.record("Expected wrapped status at epoch 1, got \(statusEpoch1)")
        }

        // 3. Bob opens the upgraded drive automatically via per-member hybrid unwrap WITHOUT entering the recovery code
        let bobProvider = TeamDriveKeyWrappingProvider(
            recipientDID: bobDID,
            identityProvider: { bobIdentity },
            publicKeyFetcher: { publicDirectory[$0] }
        )
        let bobStorageEpoch1 = try TeamDriveStorage(
            space: space,
            groupDID: Self.groupDID,
            calls: calls,
            vaultStore: InMemoryDriveVaultKeyStore(),
            marks: InMemoryDriveV3MarkStore(),
            lockRegistry: SpaceVaultLockRegistry(notificationCenter: NotificationCenter()),
            memberKeyProvider: bobProvider
        )
        let bobLoadedEpoch1 = try await bobStorageEpoch1.load()
        #expect(bobLoadedEpoch1.items.values.contains { $0.name == "LegacySpec.md" })

        // 4. Carol is removed; Alice rotates the drive key to Epoch 2 for Alice + Bob only
        let rotationResult = try await aliceStorage.rotateDriveKey(
            ownerDID: aliceDID,
            ownerHandle: "alice.test",
            ownerIdentity: aliceIdentity,
            activeRecipients: [
                TeamDriveKeyWrappingRecipient(did: bobDID, handle: "bob.test", role: .edit, publicKey: bobIdentity.publicKey),
            ],
            skippedUnenrolledDIDs: [daveUnenrolledDID]
        )
        #expect(rotationResult.epoch == 2)
        #expect(Set(rotationResult.wrappedMemberDIDs) == Set([aliceDID, bobDID]))
        #expect(!rotationResult.wrappedMemberDIDs.contains(carolDID))
        #expect(rotationResult.skippedUnenrolledDIDs == [daveUnenrolledDID])

        // 5. Alice commits a new file sealed under Epoch 2
        var afterRotation = try await aliceStorage.load()
        let beforePostRotation = afterRotation
        let secretPayload = Data("Epoch 2 confidential launch plan".utf8)
        let secretSource = DriveMemoryBlocks(secretPayload)
        let secretVersion = DriveVersion(size: Int64(secretPayload.count), blocks: secretSource.keys)
        try afterRotation.insert(DriveItem(parent: nil, name: "LaunchPlan.md", kind: .file, versions: [secretVersion]))
        afterRotation = try await aliceStorage.save(afterRotation, replacing: beforePostRotation, from: secretSource)

        // 6. Bob unwraps Epoch 2 automatically (without re-entering recovery code) and reads BOTH old & new files
        let bobStorageEpoch2 = try TeamDriveStorage(
            space: space,
            groupDID: Self.groupDID,
            calls: calls,
            vaultStore: InMemoryDriveVaultKeyStore(),
            marks: InMemoryDriveV3MarkStore(),
            lockRegistry: SpaceVaultLockRegistry(notificationCenter: NotificationCenter()),
            memberKeyProvider: bobProvider
        )
        let bobLoadedEpoch2 = try await bobStorageEpoch2.load()
        let loadedLegacy = try #require(bobLoadedEpoch2.items.values.first { $0.name == "LegacySpec.md" })
        let loadedSecret = try #require(bobLoadedEpoch2.items.values.first { $0.name == "LaunchPlan.md" })
        let legacyPart = try #require(try await bobStorageEpoch2.parts(of: try #require(loadedLegacy.versions.first)).first)
        let secretPart = try #require(try await bobStorageEpoch2.parts(of: try #require(loadedSecret.versions.first)).first)
        #expect(try await bobStorageEpoch2.get(legacyPart) == legacyPayload)
        #expect(try await bobStorageEpoch2.get(secretPart) == secretPayload)

        // 7. Removed member Carol CANNOT decrypt the rotated Epoch 2 drive (neither via sharing identity nor old recovery code)
        let carolProvider = TeamDriveKeyWrappingProvider(
            recipientDID: carolDID,
            identityProvider: { carolIdentity },
            publicKeyFetcher: { publicDirectory[$0] }
        )
        let carolVault = InMemoryDriveVaultKeyStore()
        try carolVault.setRecoveryCode(recoveryCode, for: Self.spaceURI)
        let carolStorage = try TeamDriveStorage(
            space: space,
            groupDID: Self.groupDID,
            calls: calls,
            vaultStore: carolVault,
            marks: InMemoryDriveV3MarkStore(),
            lockRegistry: SpaceVaultLockRegistry(notificationCenter: NotificationCenter()),
            memberKeyProvider: carolProvider
        )
        await #expect(throws: DriveError.vaultLocked) {
            _ = try await carolStorage.load()
        }
    }

    // MARK: - Storage Caching, Lazy Journal, Incremental State & Single-RPC Policy

    @MainActor
    @Test("DriveLibrary caches TeamDriveStorage per account, client identity, and Space URI and attaches isolated replicas")
    func driveLibraryCachesTeamDriveStorageAndInvalidatesOnClientChange() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let library = DriveLibrary(root: dir.root)
        let model = TeamDrivesModel()
        let clientA = await ATProtoClient(baseURL: try #require(URL(string: "https://example.invalid")))
        let resolverA = SpaceHostResolver(didResolver: ClientDIDResolver(client: clientA))
        let accountA = AccountStore.Account(
            id: Self.accountDID,
            handle: "member.example",
            client: clientA,
            credentials: SpaceCredentialManager(client: clientA, resolver: resolverA),
            authMode: .publicOAuth
        )

        let drive1 = TeamDriveMetadata(
            spaceURI: Self.spaceURI,
            groupDID: Self.groupDID,
            groupHandle: "eng.groups.example",
            groupDisplayName: "Engineering",
            driveName: "Design Docs",
            roleGrants: [SpaceGroupRoleGrant(role: "member", read: true, write: true)],
            publicRead: false,
            unlisted: true,
            canWrite: true
        )
        let drive2URI = "at:space/\(Self.groupDID)/\(DriveV3GroupHost.teamDriveSpaceType)/brand-assets"
        let drive2 = TeamDriveMetadata(
            spaceURI: drive2URI,
            groupDID: Self.groupDID,
            groupHandle: "eng.groups.example",
            groupDisplayName: "Engineering",
            driveName: "Brand Assets",
            roleGrants: [SpaceGroupRoleGrant(role: "member", read: true, write: true)],
            publicRead: false,
            unlisted: true,
            canWrite: true
        )

        // Repeated makeStorage calls (e.g. SwiftUI body re-evaluations) return the exact same actor instance.
        let first = try model.makeStorage(for: drive1, account: accountA, library: library)
        let second = try model.makeStorage(for: drive1, account: accountA, library: library)
        #expect(first === second)
        #expect(library.openTeamDrive(for: Self.spaceURI, account: accountA) === first)

        // Distinct Team Drive Space URIs get isolated storage actors and distinct replicas.
        let otherDrive = try model.makeStorage(for: drive2, account: accountA, library: library)
        #expect(otherDrive !== first)
        #expect(library.replica(forTeamSpaceURI: Self.spaceURI).stateFile != library.replica(forTeamSpaceURI: drive2URI).stateFile)
        #expect(library.replica(forTeamSpaceURI: Self.spaceURI).stateFile != library.replica(for: Self.accountDID).stateFile)

        // Replacing the account's ATProtoClient invalidates the cached TeamDriveStorage.
        let clientB = await ATProtoClient(baseURL: try #require(URL(string: "https://example.invalid")))
        let resolverB = SpaceHostResolver(didResolver: ClientDIDResolver(client: clientB))
        let reconnectedAccount = AccountStore.Account(
            id: Self.accountDID,
            handle: "member.example",
            client: clientB,
            credentials: SpaceCredentialManager(client: clientB, resolver: resolverB),
            authMode: .publicOAuth
        )
        #expect(library.openTeamDrive(for: Self.spaceURI, account: reconnectedAccount) == nil)
        let refreshed = try model.makeStorage(for: drive1, account: reconnectedAccount, library: library)
        #expect(refreshed !== first)
    }

    @Test("DriveV3Journal defers disk loading off init until first actor access")
    func driveV3JournalDefersDiskLoadingUntilFirstActorAccess() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let journalFile = dir.root.appendingPathComponent("lazy-journal.json")
        let keys = DriveV3Keys.generate(space: Self.spaceURI)
        let version = UUID()
        let blob = Blob(ref: ATProtoLink(cid: CID.fromBlob(Data(repeating: 1, count: 64))), mimeType: "application/octet-stream", size: 64)
        let rawKey = Data(repeating: 0x33, count: 32)

        let writer = try DriveV3Journal(file: journalFile)
        try await writer.add(
            DriveV3Upload(version: version, firstBlock: 0, hashes: Data(repeating: 7, count: 32), key: rawKey, blob: blob),
            keys: keys
        )

        // Constructing a new journal does not synchronously read disk in init.
        let lazy = try DriveV3Journal(file: journalFile)
        #expect(await lazy.isLoadedForTesting == false)

        // First actor access loads the persisted sealed entry off the caller's thread.
        let restored = await lazy.uploads(for: version, keys: keys)
        #expect(await lazy.isLoadedForTesting == true)
        #expect(restored.count == 1)
        #expect(restored.first?.key == rawKey)
    }

    @MainActor
    @Test("TeamDriveStorage wired to DriveLibrary replica persists DriveV3StateFile and resumes incrementally across reopens")
    func teamDriveStoragePersistsStateFileAndResumesIncrementallyAcrossReopens() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let library = DriveLibrary(root: dir.root)
        let replica = library.replica(forTeamSpaceURI: Self.spaceURI)
        let space = try Self.makeSpaceRef()
        let calls = TeamDriveTestCalls(policy: Self.makeGroupPolicy(publicRead: false))
        await calls.setLatestCommitRev("3kq2w7hxyzs2a")
        let vaultStore = InMemoryDriveVaultKeyStore()
        let marks = InMemoryDriveV3MarkStore()
        let registry = SpaceVaultLockRegistry(notificationCenter: NotificationCenter())

        // Initial remote writer creates the vault and folder so firstOpen performs a full initial sync
        // and persists both sequence and rev into replica.stateFile.
        let creator = try TeamDriveStorage(
            space: space,
            groupDID: Self.groupDID,
            calls: calls,
            vaultStore: vaultStore,
            marks: marks,
            lockRegistry: registry
        )
        let recoveryCode = try DriveSpaceCipher.generateRecoveryCode()
        var catalog = try await creator.initializeVault(recoveryCode: recoveryCode)
        let before = catalog
        _ = try catalog.createFolder(named: "Architecture", parent: nil)
        _ = try await creator.save(catalog, replacing: before)

        // First open wired to replica: syncs remote state and persists DriveV3StateFile with rev + sequence.
        let firstOpen = try TeamDriveStorage(
            space: space,
            groupDID: Self.groupDID,
            calls: calls,
            vaultStore: vaultStore,
            marks: marks,
            replica: replica,
            lockRegistry: registry
        )
        _ = try await firstOpen.load()

        let persistedState = DriveV3StateFile(url: replica.stateFile, space: Self.spaceURI).read()
        #expect(persistedState?.sequence == 2)
        #expect(persistedState?.rev == "3kq2w7hxyzs2a")

        // Second open (simulating app relaunch): unchanged head reuses persisted DriveV3StateFile with zero item list scans.
        await calls.resetCounters()
        let reopened = try TeamDriveStorage(
            space: space,
            groupDID: Self.groupDID,
            calls: calls,
            vaultStore: vaultStore,
            marks: marks,
            replica: replica,
            lockRegistry: registry
        )
        let reopenedCatalog = try await reopened.load()
        #expect(reopenedCatalog.items.values.contains { $0.name == "Architecture" })
        #expect(await calls.itemListCallCount() == 0)

        // When another member advances the remote head, a fresh reopen consults listRepoOps incrementally.
        let remoteWriter = try TeamDriveStorage(
            space: space,
            groupDID: Self.groupDID,
            calls: calls,
            vaultStore: vaultStore,
            marks: marks,
            lockRegistry: registry
        )
        let current = try await remoteWriter.load()
        var edited = current
        _ = try edited.createFolder(named: "ReleaseNotes", parent: nil)
        await calls.setLatestCommitRev("3kq2w7hxyzs2b")
        _ = try await remoteWriter.save(edited, replacing: current)

        await calls.resetCounters()
        let incrementalReopen = try TeamDriveStorage(
            space: space,
            groupDID: Self.groupDID,
            calls: calls,
            vaultStore: vaultStore,
            marks: marks,
            replica: replica,
            lockRegistry: registry
        )
        let synced = try await incrementalReopen.load()
        #expect(synced.items.values.contains { $0.name == "ReleaseNotes" })
        #expect(await calls.listRepoOpsCallCount() >= 1)
    }

    @MainActor
    @Test("openCustomSpace, initializeVault, multi-block commit, and DriveReplica.exchange avoid duplicate getSpace RPCs within policy TTL")
    func singlePolicyRPCPerOperationWithinTTL() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let suiteName = "TeamDriveTests.singleRPC.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let space = try Self.makeSpaceRef()

        // 1. openCustomSpace issues exactly 1 getSpace RPC and still fails closed on invalid policy.
        let customCalls = TeamDriveTestCalls(policy: Self.makeGroupPolicy(publicRead: false))
        let model = TeamDrivesModel(userDefaults: defaults)
        let opened = try await model.openCustomSpace(uri: Self.spaceURI, accountDID: Self.accountDID, calls: customCalls)
        #expect(opened.inspectionStatus == .valid)
        #expect(await customCalls.getSpaceCallCount() == 1)

        let invalidCustomCalls = TeamDriveTestCalls(policy: Self.makeGroupPolicy(publicRead: true))
        await #expect(throws: DriveError.wrongPolicy) {
            _ = try await model.openCustomSpace(uri: Self.spaceURI, accountDID: Self.accountDID, calls: invalidCustomCalls)
        }
        #expect(await invalidCustomCalls.getSpaceCallCount() == 1)

        // 2. initializeVault issues at most 1 getSpace RPC.
        let vaultCalls = TeamDriveTestCalls(policy: Self.makeGroupPolicy(publicRead: false))
        let replica = DriveReplica(root: dir.root.appendingPathComponent("Offline"), account: TeamDriveMetadata.replicaKey(for: Self.spaceURI))
        let storage = try TeamDriveStorage(
            space: space,
            groupDID: Self.groupDID,
            calls: vaultCalls,
            vaultStore: InMemoryDriveVaultKeyStore(),
            marks: InMemoryDriveV3MarkStore(),
            replica: replica,
            lockRegistry: SpaceVaultLockRegistry(notificationCenter: NotificationCenter()),
            policyCacheTTL: .seconds(30)
        )
        let recoveryCode = try DriveSpaceCipher.generateRecoveryCode()
        var catalog = try await storage.initializeVault(recoveryCode: recoveryCode)
        #expect(await vaultCalls.getSpaceCallCount() == 1)

        // 3. Multi-block commit after cache invalidation issues at most 1 getSpace RPC across prepare + commit batches.
        await storage.invalidatePolicyCache()
        await vaultCalls.resetCounters()
        let before = catalog
        let payload = Data(repeating: 0xAB, count: DriveFormat.blockSize * 2 + 512)
        let source = DriveMemoryBlocks(payload)
        let version = DriveVersion(size: Int64(payload.count), blocks: source.keys)
        try catalog.insert(DriveItem(parent: nil, name: "MultiBlock.bin", kind: .file, versions: [version]))
        catalog = try await storage.save(catalog, replacing: before, from: source)
        #expect(catalog.items.values.contains { $0.name == "MultiBlock.bin" })
        #expect(await vaultCalls.getSpaceCallCount() == 1)

        // 4. DriveReplica.exchange issues at most 1 getSpace RPC within the policy TTL.
        await storage.invalidatePolicyCache()
        await vaultCalls.resetCounters()
        let snapshot = try await replica.sync(
            with: storage,
            owner: replica.ownerKey,
            enable: true,
            downloadAllBlocks: false,
            waitForLock: .seconds(5)
        )
        #expect(snapshot.catalog.items.values.contains { $0.name == "MultiBlock.bin" })
        #expect(await vaultCalls.getSpaceCallCount() == 1)
    }

    @MainActor
    @Test("TeamDrivesModel.load runs bounded parallel discovery off MainActor with deterministic sorting and fail-closed error handling")
    func boundedParallelDiscoveryOffMainActorAndDeterministicSorting() async throws {
        let suiteName = "TeamDriveTests.parallelDiscovery.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        actor ConcurrencyTracker {
            private var activeGroups = 0
            private var peakGroups = 0
            private var groupCallbacksOnMainThread = 0

            func beginGroup(isMainThread: Bool) {
                activeGroups += 1
                peakGroups = max(peakGroups, activeGroups)
                if isMainThread { groupCallbacksOnMainThread += 1 }
            }

            func endGroup() {
                activeGroups -= 1
            }

            func stats() -> (peakGroups: Int, onMainThread: Int) {
                (peakGroups, groupCallbacksOnMainThread)
            }
        }

        let tracker = ConcurrencyTracker()
        let groupSpecs: [(did: String, name: String, skey: String, failInspect: Bool)] = [
            ("did:plc:teamgroup000000000000006", "Zeta Ops", "zeta", false),
            ("did:plc:teamgroup000000000000001", "Alpha Core", "alpha", false),
            ("did:plc:teamgroup000000000000004", "Delta Infra", "delta", true),
            ("did:plc:teamgroup000000000000002", "Beta Design", "beta", false),
            ("did:plc:teamgroup000000000000005", "Epsilon QA", "epsilon", false),
            ("did:plc:teamgroup000000000000003", "Gamma Product", "gamma", false),
        ]

        let baseGroups = groupSpecs.map { spec in
            DiscoveredAtmosphereGroup(
                did: spec.did,
                handle: "\(spec.skey).groups.example",
                displayName: spec.name,
                description: nil,
                roles: ["member"],
                spaceURIs: ["at:space/\(spec.did)/\(DriveV3GroupHost.teamDriveSpaceType)/\(spec.skey)"]
            )
        }

        let failingSpaceURI = "at:space/did:plc:teamgroup000000000000005/\(DriveV3GroupHost.teamDriveSpaceType)/epsilon"
        let publicSpaceURI = "at:space/did:plc:teamgroup000000000000003/\(DriveV3GroupHost.teamDriveSpaceType)/gamma"
        let calls = TeamDriveTestCalls(policy: Self.makeGroupPolicy(publicRead: false))
        await calls.setGetSpaceDelay(.milliseconds(35))
        await calls.setPolicy(Self.makeGroupPolicy(publicRead: true), forSpaceURI: publicSpaceURI)
        await calls.setError(URLError(.timedOut), forSpaceURI: failingSpaceURI)

        let model = TeamDrivesModel(userDefaults: defaults)
        await model.load(
            accountID: Self.accountDID,
            accountHandle: "member.example",
            calls: calls,
            knownSpaces: [],
            maxConcurrency: 3,
            listGroups: { baseGroups },
            inspectGroup: { group in
                await tracker.beginGroup(isMainThread: currentThreadIsMain())
                do {
                    try await Task.sleep(for: .milliseconds(35))
                    if group.did == "did:plc:teamgroup000000000000004" {
                        throw URLError(.networkConnectionLost)
                    }
                    await tracker.endGroup()
                    return group
                } catch {
                    await tracker.endGroup()
                    throw error
                }
            }
        )

        let groupStats = await tracker.stats()
        #expect(groupStats.peakGroups > 1)
        #expect(groupStats.peakGroups <= 3)
        #expect(groupStats.onMainThread == 0)

        let spaceStats = await calls.concurrencyStats()
        #expect(spaceStats.peakGetSpace > 1)
        #expect(spaceStats.peakGetSpace <= 3)
        #expect(spaceStats.getSpaceOnMainThread == 0)

        // Deterministic alphabetical sorting for both groups and drives.
        #expect(model.groups.map(\.displayName) == [
            "Alpha Core",
            "Beta Design",
            "Delta Infra",
            "Epsilon QA",
            "Gamma Product",
            "Zeta Ops",
        ])
        #expect(model.drives.map(\.driveName) == [
            "Team Drive · alpha",
            "Team Drive · beta",
            "Team Drive · delta",
            "Team Drive · epsilon",
            "Team Drive · gamma",
            "Team Drive · zeta",
        ])

        // Individual Space errors fail closed without breaking other discovered drives.
        let alphaDrive = try #require(model.drives.first { $0.driveName == "Team Drive · alpha" })
        #expect(alphaDrive.inspectionStatus == .valid)
        #expect(alphaDrive.canWrite == true)

        let gammaDrive = try #require(model.drive(for: publicSpaceURI))
        if case .policyInvalid = gammaDrive.inspectionStatus {
            #expect(gammaDrive.canWrite == false)
        } else {
            Issue.record("Expected .policyInvalid for publicRead space, got \(gammaDrive.inspectionStatus)")
        }

        let epsilonDrive = try #require(model.drive(for: failingSpaceURI))
        if case .fetchFailed = epsilonDrive.inspectionStatus {
            #expect(epsilonDrive.canWrite == false)
        } else {
            Issue.record("Expected .fetchFailed for timedOut space, got \(epsilonDrive.inspectionStatus)")
        }
    }
}

private func currentThreadIsMain() -> Bool {
    Thread.isMainThread
}

private actor TeamDriveTestCalls: DriveV3Calls {
    private let policy: ComAtprotoSpaceGetSpace.OutputPolicyUnion
    private var policyBySpaceURI: [String: ComAtprotoSpaceGetSpace.OutputPolicyUnion] = [:]
    private var errorBySpaceURI: [String: any Error] = [:]
    private var getSpaceError: (any Error)?
    private var getSpaceDelay: Duration?
    private var getSpaceCalls = 0
    private var activeGetSpace = 0
    private var peakGetSpace = 0
    private var getSpaceOnMainThread = 0
    private var itemListCalls = 0
    private var listRepoOpsCalls = 0
    private var latestCommitRev: String?
    private var records: [String: (collection: NSID, rkey: RecordKey, value: ATProtocolUnknown)] = [:]
    private var blobs: [String: Data] = [:]
    private var revCounter = 0

    init(
        policy: ComAtprotoSpaceGetSpace.OutputPolicyUnion,
        getSpaceError: (any Error)? = nil
    ) {
        self.policy = policy
        self.getSpaceError = getSpaceError
    }

    func setGetSpaceError(_ error: (any Error)?) {
        self.getSpaceError = error
    }

    func setPolicy(_ policy: ComAtprotoSpaceGetSpace.OutputPolicyUnion, forSpaceURI spaceURI: String) {
        self.policyBySpaceURI[spaceURI] = policy
    }

    func setError(_ error: (any Error)?, forSpaceURI spaceURI: String) {
        self.errorBySpaceURI[spaceURI] = error
    }

    func setGetSpaceDelay(_ delay: Duration?) {
        self.getSpaceDelay = delay
    }

    func setLatestCommitRev(_ rev: String?) {
        self.latestCommitRev = rev
    }

    func resetCounters() {
        getSpaceCalls = 0
        itemListCalls = 0
        listRepoOpsCalls = 0
    }

    func getSpaceCallCount() -> Int { getSpaceCalls }
    func itemListCallCount() -> Int { itemListCalls }
    func listRepoOpsCallCount() -> Int { listRepoOpsCalls }
    func concurrencyStats() -> (peakGetSpace: Int, getSpaceOnMainThread: Int) {
        (peakGetSpace, getSpaceOnMainThread)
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
        getSpaceCalls += 1
        activeGetSpace += 1
        peakGetSpace = max(peakGetSpace, activeGetSpace)
        if currentThreadIsMain() { getSpaceOnMainThread += 1 }
        defer { activeGetSpace -= 1 }
        if let getSpaceDelay {
            try await Task.sleep(for: getSpaceDelay)
        }
        let uri = input.space.uriString()
        if let specificError = errorBySpaceURI[uri] {
            throw specificError
        }
        if let getSpaceError {
            throw getSpaceError
        }
        return ComAtprotoSpaceGetSpace.Output(space: input.space, policy: policyBySpaceURI[uri] ?? policy)
    }

    func listRecords(_ input: ComAtprotoSpaceListRecords.Parameters) async throws -> ComAtprotoSpaceListRecords.Output {
        if input.collection?.description == DriveV3Kind.item.collection {
            itemListCalls += 1
        }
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
        listRepoOpsCalls += 1
        throw ATProtoXRPCError(error: "InvalidCursor", statusCode: 400)
    }

    func getLatestCommit(_ input: ComAtprotoSpaceGetLatestCommit.Parameters) async throws -> ComAtprotoSpaceGetLatestCommit.Output {
        guard let latestCommitRev else {
            throw ATProtoXRPCError(error: "RepoNotFound", statusCode: 404)
        }
        return ComAtprotoSpaceGetLatestCommit.Output(
            commit: ComAtprotoSpaceDefs.Commit(
                ver: 1,
                repo: input.repo,
                space: input.space,
                rev: try TID(tidString: latestCommitRev),
                data: Bytes(data: Data([1]))
            )
        )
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
