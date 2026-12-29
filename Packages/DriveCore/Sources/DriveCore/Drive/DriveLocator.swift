import Foundation
import Petrel

public enum DriveLocation: Equatable, Sendable {
    /// Storage v3, in its own Space.
    case v3
    /// The format before it.
    case current
    case none
}

/// What an account server says about a person's drives. Anything but a clear answer is thrown.
public protocol DriveLocatorServer: Sendable {
    /// The format of the current drive's newest revision, or nil if there is no such drive.
    func currentFormat() async throws -> Int?
    func hasV3Vault() async throws -> Bool
}

/// Decides which drive an account opens. "None" offers setup, so it is only said when nothing contradicts it.
public struct DriveLocator: Sendable {
    /// The format of a revision that says the drive has moved to v3.
    public static let movedFormat = 3

    private let did: String
    private let vaultStore: any DriveVaultKeyStore
    private let marks: any DriveV3MarkStore
    private let server: any DriveLocatorServer

    public init(did: String, vaultStore: any DriveVaultKeyStore, marks: any DriveV3MarkStore, server: any DriveLocatorServer) {
        self.did = did
        self.vaultStore = vaultStore
        self.marks = marks
        self.server = server
    }

    public static func currentSpace(_ did: String) throws -> SpaceRef {
        try SpaceRef(spaceDID: did, spaceType: SpaceDriveStorage.personalType, skey: "self")
    }

    public static func v3Space(_ did: String) throws -> SpaceRef {
        try SpaceRef(spaceDID: did, spaceType: SpaceDriveStorage.personalType, skey: "main")
    }

    /// `hasCurrentCopy` means this Mac keeps an offline copy of the current drive, which has to open without a server.
    public func locate(hasCurrentCopy: Bool = false) async throws -> DriveLocation {
        let space = try Self.v3Space(did).uriString()
        // Set once this Mac has created or opened a v3 drive. Both outlive the account's removal.
        if try marks.mark(for: space) != nil || vaultStore.vaultState(for: space) == .encrypted { return .v3 }
        if hasCurrentCopy { return .current }
        if let format = try await server.currentFormat() { return format == Self.movedFormat ? .v3 : .current }
        guard try vaultStore.vaultState(for: Self.currentSpace(did).uriString()) != .encrypted else { throw DriveError.vaultMissing }
        return try await server.hasV3Vault() ? .v3 : .none
    }

    /// For an account being removed from this Mac. What this Mac knows about its drives stays.
    public static func forgetCodes(for did: String, in store: any DriveVaultKeyStore) {
        for space in [try? currentSpace(did), try? v3Space(did)].compactMap({ $0 }) {
            try? store.removeRecoveryCode(for: space.uriString())
        }
    }
}

/// Makes a v3 drive for an account that has none. Every step can be repeated.
public struct DriveCreation: Sendable {
    public let locator: DriveLocator
    public let canUpload: @Sendable () async -> Bool
    public let createSpace: @Sendable () async throws -> Void

    public func create(_ drive: DriveV3Storage, recoveryCode: String) async throws {
        guard await canUpload() else { throw DriveError.uploadPermissionMissing }
        // Setup may have been open since before another device made a drive.
        guard try await locator.locate() != .current else { throw DriveError.conflict }
        do {
            try await createSpace()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // An earlier attempt may have made the Space. Creating the drive checks its policy.
            do {
                _ = try await drive.create(recoveryCode: recoveryCode)
                return
            } catch DriveError.notConfigured {
                throw error
            }
        }
        _ = try await drive.create(recoveryCode: recoveryCode)
    }

    public init(
        locator: DriveLocator,
        canUpload: @escaping @Sendable () async -> Bool,
        createSpace: @escaping @Sendable () async throws -> Void
    ) {
        self.locator = locator
        self.canUpload = canUpload
        self.createSpace = createSpace
    }
}

/// The account's own server.
public struct DriveAccountServer: DriveLocatorServer {
    public let calls: any DriveV3Calls
    public let did: String

    public func currentFormat() async throws -> Int? {
        let space = try DriveLocator.currentSpace(did), repo = try DID(didString: did)
        do {
            let revisions = try NSID(nsidString: SpaceDriveStorage.revisionCollection)
            let newest = try await SpaceDriveStorage.latestKey { cursor in
                try await calls.listRecords(.init(space: space, repo: repo, collection: revisions, limit: 100,
                                                  cursor: cursor, excludeValues: true))
            }
            if let newest {
                let found = try await calls.getRecord(.init(space: space, repo: repo, collection: revisions,
                                                            rkey: RecordKey(keyString: newest)))
                guard case .object(let fields) = try found.value.toData(), let format = fields["format"]?.intValue else {
                    throw DriveError.invalidData
                }
                return format
            }
            // An encrypted drive that is still empty has only its vault.
            let vaults = try await calls.listRecords(.init(
                space: space, repo: repo, collection: NSID(nsidString: SpaceDriveStorage.vaultCollection),
                limit: 10, cursor: nil, excludeValues: true
            ))
            return vaults.records.contains { $0.rkey.description == DriveSpaceVaultDescriptor.recordKey }
                ? DriveSpaceVaultDescriptor.formatVersion : nil
        } catch let error as any DriveV3ServerError where ["SpaceNotFound", "RepoNotFound"].contains(error.name) {
            return nil
        }
    }

    public func hasV3Vault() async throws -> Bool {
        let host = try DriveV3PetrelHost(calls: calls, owner: did, space: DriveLocator.v3Space(did))
        return try await host.read(.vault, key: DriveV3Vault.recordKey) != nil
    }

    public init(calls: any DriveV3Calls, did: String) {
        self.calls = calls
        self.did = did
    }
}

extension DriveLocator {
    /// This Mac's Keychain and the signed-in account's server.
    public static func live(client: ATProtoClient, did: String) -> DriveLocator {
        DriveLocator(did: did, vaultStore: KeychainDriveVaultKeyStore(), marks: KeychainDriveV3MarkStore(),
                     server: DriveAccountServer(calls: DriveV3ClientCalls(client: client, did: did), did: did))
    }
}

extension DriveV3Storage {
    /// An account's v3 drive, whether or not it has been created yet.
    public static func personal(client: ATProtoClient, did: String, replica: DriveReplica,
                                policy: DriveV3PacedHost.Policy) throws -> DriveV3Storage {
        let space = try DriveLocator.v3Space(did), vaults = KeychainDriveVaultKeyStore()
        let host = try DriveV3PetrelHost(calls: DriveV3ClientCalls(client: client, did: did), owner: did, space: space)
        let store = DriveV3Store(space: space.uriString(), host: DriveV3PacedHost(host, policy: policy),
                                 vaultStore: vaults, marks: KeychainDriveV3MarkStore())
        return try DriveV3Storage(store: store, vaultStore: vaults, journal: DriveV3Journal(file: replica.journalFile),
                              known: DriveV3StateFile(url: replica.stateFile, space: space.uriString()))
    }
}
