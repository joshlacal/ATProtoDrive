import Foundation
import Petrel
import SwanSpaces

enum DriveLocation: Equatable, Sendable {
    /// Storage v3, in its own Space.
    case v3
    /// The format before it.
    case current
    case none
}

/// What an account server says about a person's drives. Anything but a clear answer is thrown.
protocol DriveLocatorServer: Sendable {
    /// The format of the current drive's newest revision, or nil if there is no such drive.
    func currentFormat() async throws -> Int?
    func hasV3Vault() async throws -> Bool
}

/// Decides which drive an account opens. "None" offers setup, so it is only said when nothing contradicts it.
struct DriveLocator: Sendable {
    /// The format of a revision that says the drive has moved to v3.
    static let movedFormat = 3

    private let did: String
    private let vaultStore: any DriveVaultKeyStore
    private let marks: any DriveV3MarkStore
    private let server: any DriveLocatorServer

    init(did: String, vaultStore: any DriveVaultKeyStore, marks: any DriveV3MarkStore, server: any DriveLocatorServer) {
        self.did = did
        self.vaultStore = vaultStore
        self.marks = marks
        self.server = server
    }

    static func currentSpace(_ did: String) throws -> SpaceRef {
        try SpaceRef(spaceDID: did, spaceType: SpaceDriveStorage.personalType, skey: "self")
    }

    static func v3Space(_ did: String) throws -> SpaceRef {
        try SpaceRef(spaceDID: did, spaceType: SpaceDriveStorage.personalType, skey: "main")
    }

    /// `hasCurrentCopy` means this Mac keeps an offline copy of the current drive, which has to open without a server.
    func locate(hasCurrentCopy: Bool = false) async throws -> DriveLocation {
        let space = try Self.v3Space(did).uriString()
        // Set once this Mac has created or opened a v3 drive. Both outlive the account's removal.
        if try marks.mark(for: space) != nil || vaultStore.vaultState(for: space) == .encrypted { return .v3 }
        if hasCurrentCopy { return .current }
        if let format = try await server.currentFormat() { return format == Self.movedFormat ? .v3 : .current }
        guard try vaultStore.vaultState(for: Self.currentSpace(did).uriString()) != .encrypted else { throw DriveError.vaultMissing }
        return try await server.hasV3Vault() ? .v3 : .none
    }

    /// For an account being removed from this Mac. What this Mac knows about its drives stays.
    static func forgetCodes(for did: String, in store: any DriveVaultKeyStore) {
        for space in [try? currentSpace(did), try? v3Space(did)].compactMap({ $0 }) {
            try? store.removeRecoveryCode(for: space.uriString())
        }
    }
}

/// Makes a v3 drive for an account that has none. Every step can be repeated.
struct DriveCreation: Sendable {
    let locator: DriveLocator
    let canUpload: @Sendable () async -> Bool
    let createSpace: @Sendable () async throws -> Void

    func create(_ drive: DriveV3Storage, recoveryCode: String) async throws {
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
}

/// The account's own server.
struct DriveAccountServer: DriveLocatorServer {
    let calls: any DriveV3Calls
    let did: String

    func currentFormat() async throws -> Int? {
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

    func hasV3Vault() async throws -> Bool {
        let host = try DriveV3PetrelHost(calls: calls, owner: did, space: DriveLocator.v3Space(did))
        return try await host.read(.vault, key: DriveV3Vault.recordKey) != nil
    }
}

extension DriveLocator {
    /// This Mac's Keychain and the signed-in account's server.
    static func live(client: ATProtoClient, did: String) -> DriveLocator {
        DriveLocator(did: did, vaultStore: KeychainDriveVaultKeyStore(), marks: KeychainDriveV3MarkStore(),
                     server: DriveAccountServer(calls: DriveV3ClientCalls(client: client, did: did), did: did))
    }
}

extension DriveV3Storage {
    /// An account's v3 drive, whether or not it has been created yet.
    static func personal(client: ATProtoClient, did: String, replica: DriveReplica,
                         policy: DriveV3PacedHost.Policy) throws -> DriveV3Storage {
        let space = try DriveLocator.v3Space(did), vaults = KeychainDriveVaultKeyStore()
        let host = try DriveV3PetrelHost(calls: DriveV3ClientCalls(client: client, did: did), owner: did, space: space)
        let store = DriveV3Store(space: space.uriString(), host: DriveV3PacedHost(host, policy: policy),
                                 vaultStore: vaults, marks: KeychainDriveV3MarkStore())
        let sharedHost = DriveSharedClientHost(client: client, did: did)
        let coordinator = DriveSharedFolderCoordinator(
            localDID: did,
            service: DriveSharedFolderService(host: sharedHost)
        )
        return try DriveV3Storage(store: store, vaultStore: vaults, journal: DriveV3Journal(file: replica.journalFile),
                              known: DriveV3StateFile(url: replica.stateFile, space: space.uriString()),
                              sharedCoordinator: coordinator)
    }
}

/// Cross-target `DriveSharedSpaceHost` backed directly by `ATProtoClient` and `SpaceCredentialManager`
/// so App, Finder File Provider, and SyncAgent all sync mounted shared folders identically.
private struct DriveSharedClientHost: DriveSharedSpaceHost {
    private final class Resolver: DIDResolving, @unchecked Sendable {
        let client: ATProtoClient
        init(client: ATProtoClient) { self.client = client }
        func resolveHandleToDID(handle: String) async throws -> String {
            try await client.resolveHandleToDID(handle: handle)
        }
        func resolveDIDToPDSURL(did: String) async throws -> URL {
            try await client.resolveDIDToPDSURL(did: did)
        }
        func resolveDIDToHandleAndPDSURL(did: String) async throws -> (String, URL) {
            let pdsURL = try await client.resolveDIDToPDSURL(did: did)
            return (did, pdsURL)
        }
    }

    private struct ListWritersResponse: Decodable {
        struct Entry: Decodable {
            let repo: String
            let repoRev: String
        }
        let repos: [Entry]
        let cursor: String?
    }

    let client: ATProtoClient
    let did: String
    let credentials: SpaceCredentialManager

    init(client: ATProtoClient, did: String) {
        self.client = client
        self.did = did
        self.credentials = SpaceCredentialManager(client: client, resolver: Resolver(client: client))
    }

    private func checkAccount() async throws {
        try Task.checkCancellation()
        let (activeDID, _, _) = await client.getActiveAccountInfo()
        guard activeDID == did else { throw DriveError.accountChanged }
    }

    func publishSharingKey(_ record: ATProtocolUnknown, for did: String) async throws {
        try await checkAccount()
        guard did == self.did else { throw DriveError.accountChanged }
        let input = ComAtprotoRepoPutRecord.Input(
            repo: .did(try DID(didString: did)),
            collection: try NSID(nsidString: DriveSharingPublicKey.collection),
            rkey: try RecordKey(keyString: DriveSharingPublicKey.recordKey),
            validate: false,
            record: record,
            swapRecord: nil,
            swapCommit: nil
        )
        let (status, _) = try await client.com.atproto.repo.putRecord(input: input)
        guard (200...299).contains(status) else { throw DriveError.unsupportedServer }
    }

    func fetchSharingKey(for targetDID: String) async throws -> ATProtocolUnknown? {
        try await checkAccount()
        let pdsURL = try await client.resolveDIDToPDSURL(did: targetDID)
        let path = pdsURL.appendingPathComponent("xrpc/com.atproto.repo.getRecord")
        guard var comps = URLComponents(url: path, resolvingAgainstBaseURL: false) else {
            return nil
        }
        comps.queryItems = [
            URLQueryItem(name: "repo", value: targetDID),
            URLQueryItem(name: "collection", value: DriveSharingPublicKey.collection),
            URLQueryItem(name: "rkey", value: DriveSharingPublicKey.recordKey),
        ]
        guard let url = comps.url else { return nil }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            let output = try JSONDecoder().decode(ComAtprotoRepoGetRecord.Output.self, from: data)
            return output.value
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    func createFolderSpace(skey: String) async throws -> SpaceRef {
        try await checkAccount()
        let input = ComAtprotoSpaceCreateSpace.Input(
            spaceType: try NSID(nsidString: DriveSharedFolder.spaceType),
            skey: try RecordKey(keyString: skey),
            policy: .comAtprotoMemberspacePolicy(ComAtprotoMemberspacePolicy())
        )
        let (status, output) = try await client.com.atproto.space.createSpace(input: input)
        guard (200...299).contains(status), let ref = output?.space,
              ref.spaceDID == did,
              ref.spaceType == DriveSharedFolder.spaceType,
              ref.skey == skey else {
            throw DriveError.wrongPolicy
        }
        return ref
    }

    func putMembers(_ members: [(did: String, read: Bool, write: Bool)], in space: SpaceRef) async throws {
        try await checkAccount()
        guard !members.isEmpty else { return }
        let entries = try members.map { entry in
            ComAtprotoMemberspaceDefs.Member(
                did: try DID(didString: entry.did),
                read: entry.read,
                write: entry.write
            )
        }
        let input = ComAtprotoMemberspacePutMembers.Input(space: space, members: entries)
        let status = try await client.com.atproto.memberspace.putMembers(input: input)
        guard (200...299).contains(status) else { throw DriveError.unsupportedServer }
    }

    func removeMembers(_ dids: [String], from space: SpaceRef) async throws {
        try await checkAccount()
        guard !dids.isEmpty else { return }
        let parsed = try dids.map { try DID(didString: $0) }
        let input = ComAtprotoMemberspaceRemoveMembers.Input(space: space, dids: parsed)
        let status = try await client.com.atproto.memberspace.removeMembers(input: input)
        guard (200...299).contains(status) else { throw DriveError.unsupportedServer }
    }

    func listWriters(in space: SpaceRef) async throws -> [String: String] {
        try await checkAccount()
        let host = try await client.resolveDIDToPDSURL(did: space.spaceDID)
        var result: [String: String] = [:]
        var cursor: String?
        var seenCursors: Set<String> = []
        repeat {
            let path = host.appendingPathComponent("xrpc/com.atproto.space.listWriters")
            guard var comps = URLComponents(url: path, resolvingAgainstBaseURL: false) else {
                throw DriveError.unsupportedServer
            }
            var items = [URLQueryItem(name: "space", value: space.uriString())]
            if let cursor { items.append(URLQueryItem(name: "cursor", value: cursor)) }
            comps.queryItems = items
            guard let url = comps.url else { throw DriveError.unsupportedServer }
            let (bytes, response) = try await credentials.get(url: url, space: space, audience: space.spaceDID)
            guard (200...299).contains(response.statusCode) else { throw DriveError.unsupportedServer }
            let page = try JSONDecoder().decode(ListWritersResponse.self, from: bytes)
            for repo in page.repos {
                result[repo.repo] = repo.repoRev
            }
            cursor = page.cursor
            if let cursor, !seenCursors.insert(cursor).inserted { throw DriveError.invalidData }
        } while cursor != nil
        return result
    }

    func listRecords(in space: SpaceRef, repo: String, kind: DriveV3Kind) async throws -> [DriveV3Listed] {
        try await checkAccount()
        let collection = try NSID(nsidString: kind.collection)
        let repoDID = try DID(didString: repo)
        let owned = space.spaceDID == did
        let foreignHost: URL?
        if owned {
            foreignHost = nil
        } else {
            foreignHost = try await client.resolveDIDToPDSURL(did: space.spaceDID)
        }
        var found: [DriveV3Listed] = []
        var cursor: String?
        var seenCursors: Set<String> = []
        while true {
            let params = ComAtprotoSpaceListRecords.Parameters(
                space: space,
                repo: repoDID,
                collection: collection,
                limit: 1000,
                cursor: cursor,
                excludeValues: false
            )
            let page: ComAtprotoSpaceListRecords.Output
            if owned {
                let (status, output) = try await client.com.atproto.space.listRecords(input: params)
                guard (200...299).contains(status), let output else { throw DriveError.unsupportedServer }
                page = output
            } else {
                guard let host = foreignHost else { throw DriveError.unsupportedServer }
                let path = host.appendingPathComponent("xrpc/com.atproto.space.listRecords")
                guard var comps = URLComponents(url: path, resolvingAgainstBaseURL: false) else {
                    throw DriveError.unsupportedServer
                }
                comps.queryItems = params.asQueryItems()
                guard let url = comps.url else { throw DriveError.unsupportedServer }
                let (bytes, response) = try await credentials.get(url: url, space: space, audience: space.spaceDID)
                guard (200...299).contains(response.statusCode) else { throw DriveError.unsupportedServer }
                page = try JSONDecoder().decode(ComAtprotoSpaceListRecords.Output.self, from: bytes)
            }
            found += page.records.map { DriveV3Listed(key: $0.rkey.description, record: $0.value) }
            cursor = page.cursor
            guard let cursor else { return found }
            guard seenCursors.insert(cursor).inserted else { throw DriveError.invalidData }
        }
    }

    func applyWrites(_ writes: [DriveV3Write], in space: SpaceRef, repo: String) async throws {
        try await checkAccount()
        let input = try DriveV3Wire.input(writes, space: space, repo: try DID(didString: repo))
        let (status, _) = try await client.com.atproto.space.applyWrites(input: input)
        guard (200...299).contains(status) else { throw DriveError.unsupportedServer }
    }

    func downloadBlob(cid: String, in space: SpaceRef, repo: String) async throws -> Data {
        try await checkAccount()
        let params = ComAtprotoSpaceGetBlob.Parameters(
            space: space,
            repo: try DID(didString: repo),
            cid: try CIDString(cidString: cid)
        )
        let bytes: Data
        if space.spaceDID == did {
            let (status, output) = try await client.com.atproto.space.getBlob(input: params)
            guard (200...299).contains(status), let data = output?.data else { throw DriveError.invalidBlock }
            bytes = data
        } else {
            let host = try await client.resolveDIDToPDSURL(did: space.spaceDID)
            let path = host.appendingPathComponent("xrpc/com.atproto.space.getBlob")
            guard var comps = URLComponents(url: path, resolvingAgainstBaseURL: false) else {
                throw DriveError.invalidBlock
            }
            comps.queryItems = [
                URLQueryItem(name: "space", value: space.uriString()),
                URLQueryItem(name: "repo", value: repo),
                URLQueryItem(name: "cid", value: cid),
            ]
            guard let url = comps.url else { throw DriveError.invalidBlock }
            let (data, response) = try await credentials.get(url: url, space: space, audience: space.spaceDID)
            guard (200...299).contains(response.statusCode) else { throw DriveError.invalidBlock }
            bytes = data
        }
        guard CID.fromBlob(bytes).string == cid else { throw DriveError.invalidBlock }
        return bytes
    }

    func uploadBlob(_ bytes: Data) async throws -> Blob {
        try await checkAccount()
        let (status, output) = try await client.com.atproto.repo.uploadBlob(
            data: bytes,
            mimeType: "application/octet-stream",
            stripMetadata: false
        )
        guard (200...299).contains(status), let blob = output?.blob else { throw DriveError.unsupportedServer }
        guard blob.ref?.cid == CID.fromBlob(bytes) else { throw DriveError.invalidBlock }
        return blob
    }
}
