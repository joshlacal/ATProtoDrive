import Foundation
import Petrel

/// No public repository requests or ambient active-account fallback are used by Drive.
struct DriveSpaces: Sendable {
    let account: AccountStore.Account

    private func checkAccount() async throws {
        try Task.checkCancellation()
        let (did, _, _) = await account.client.getActiveAccountInfo()
        guard did == account.id else { throw DriveError.accountChanged }
    }

    func personal() throws -> SpaceDriveStorage {
        try storage(for: DriveLocator.currentSpace(account.id),
                    access: .personal, vaultStore: KeychainDriveVaultKeyStore())
    }

    /// Makes the Space for a new storage v3 drive, then the drive in it.
    func createPersonal(_ drive: DriveV3Storage, recoveryCode: String) async throws {
        let ref = try DriveLocator.v3Space(account.id)
        guard drive.spaceURI == ref.uriString() else { throw DriveError.accountChanged }
        let creation = DriveCreation(
            locator: .live(client: account.client, did: account.id),
            canUpload: { await account.canUpload() },
            createSpace: { _ = try await create(type: ref.spaceType, key: ref.skey, policy: .personal) }
        )
        try await creation.create(drive, recoveryCode: recoveryCode)
    }

    func openShare(_ address: String) throws -> SpaceDriveStorage {
        let ref = try SpaceRef(uriString: address.trimmingCharacters(in: .whitespacesAndNewlines))
        guard ref.spaceType == SpaceDriveStorage.shareType else { throw DriveError.wrongPolicy }
        return try storage(for: ref, access: .reader)
    }

    func resolveReaders(_ input: String) async throws -> DriveReaders {
        try await checkAccount()
        return try await DriveReaders.resolve(input, owner: account.id) { handle in
            try await checkAccount()
            return try await account.client.resolveHandleToDID(handle: handle)
        }
    }

    func resolveReadersDetailed(_ input: String, existingDIDs: Set<String> = []) async throws -> DriveReaderResolution {
        try await checkAccount()
        return try await DriveReaders.resolveDetailed(input, owner: account.id, existingDIDs: existingDIDs) { handle in
            try await checkAccount()
            return try await account.client.resolveHandleToDID(handle: handle)
        }
    }

    func shareSummary(for ref: SpaceRef) async throws -> DriveShareSummary {
        let storage = try openShare(ref.uriString())
        let catalog = try await storage.load()
        return DriveShareSummary(catalog: catalog, fallbackKey: ref.skey)
    }

    /// Publish the selected current versions to an empty restricted Space,
    /// confirm the catalog, and only then grant the reviewed recipients access.
    func share(selection: Set<UUID>, catalog: DriveCatalog, from source: any DriveStorage,
               with readers: DriveReaders, progress: @escaping DriveProgress = { _, _ in }) async throws -> SpaceRef {
        guard readers.owner == account.id else { throw DriveError.accountChanged }
        let subset = try catalog.projection(of: selection)
        let ref = try await create(type: SpaceDriveStorage.shareType, key: UUID().uuidString.lowercased(), policy: .memberList)
        let target = try storage(for: ref, access: .outgoing)
        let access = try access(to: ref)
        _ = try await access.publish(subset, from: source, to: target, readers: readers, progress: progress) { input in
            try await checkAccount()
            let status = try await account.client.com.atproto.memberspace.putMembers(input: input)
            guard (200...299).contains(status) else { throw DriveError.unsupportedServer }
        }
        return ref
    }

    func access(to ref: SpaceRef) throws -> DriveShareAccess {
        let drive = try storage(for: ref, access: .outgoing)
        return try DriveShareAccess(ref: ref, owner: account.id, validate: { try await drive.checkPolicy() }, list: { input in
            try await checkAccount()
            let (status, output) = try await account.client.com.atproto.memberspace.listMembers(input: input)
            guard (200...299).contains(status), let output else { throw DriveError.unsupportedServer }
            return output
        }, put: { input in
            try await checkAccount()
            let status = try await account.client.com.atproto.memberspace.putMembers(input: input)
            guard (200...299).contains(status) else { throw DriveError.unsupportedServer }
        }, remove: { input in
            try await checkAccount()
            let status = try await account.client.com.atproto.memberspace.removeMembers(input: input)
            guard (200...299).contains(status) else { throw DriveError.unsupportedServer }
        })
    }

    private func create(type: String, key: String, policy: SpacePolicyOption) async throws -> SpaceRef {
        try await checkAccount()
        let input = try SpaceDetailModel.makeCreateSpaceInput(spaceType: type, skey: key, policy: policy)
        let (status, output) = try await account.client.com.atproto.space.createSpace(input: input)
        guard (200...299).contains(status), let ref = output?.space,
              ref.spaceDID == account.id, ref.spaceType == type, ref.skey == key else { throw DriveError.wrongPolicy }
        return ref
    }

    private func storage(
        for ref: SpaceRef,
        access: SpaceDriveStorage.Access,
        vaultStore: any DriveVaultKeyStore = InMemoryDriveVaultKeyStore()
    ) throws -> SpaceDriveStorage {
        let owned = ref.spaceDID == account.id
        guard access == .reader || owned else { throw DriveError.readOnly }
        let policy: @Sendable () async throws -> SpacePolicySummary = {
            try await checkAccount()
            guard owned else { throw DriveError.readOnly }
            do {
                let (status, output) = try await account.client.com.atproto.space.getSpace(input: .init(space: ref))
                guard (200...299).contains(status), let output, output.space == ref else { throw DriveError.wrongPolicy }
                return SpaceDetailModel.summarizePolicy(output.policy)
            } catch let typed as ATProtoError<ComAtprotoSpaceGetSpace.Error> where typed.error == .spaceNotFound {
                throw DriveError.notConfigured
            } catch let xrpc as ATProtoXRPCError where xrpc.error == "SpaceNotFound" {
                throw DriveError.notConfigured
            }
        }
        let getLatestCommit: (@Sendable (ComAtprotoSpaceGetLatestCommit.Parameters) async throws -> ComAtprotoSpaceGetLatestCommit.Output)?
        let listRepoOps: (@Sendable (ComAtprotoSpaceListRepoOps.Parameters) async throws -> ComAtprotoSpaceListRepoOps.Output)?
        if owned {
            getLatestCommit = { input in
                try await checkAccount()
                let (status, output) = try await account.client.com.atproto.space.getLatestCommit(input: input)
                guard (200...299).contains(status), let output else { throw DriveError.unsupportedServer }
                return output
            }
            listRepoOps = { input in
                try await checkAccount()
                let (status, output) = try await account.client.com.atproto.space.listRepoOps(input: input)
                guard (200...299).contains(status), let output else { throw DriveError.unsupportedServer }
                return output
            }
        } else {
            getLatestCommit = nil
            listRepoOps = nil
        }
        return try SpaceDriveStorage.make(ref: ref, access: access, vaultStore: vaultStore, policy: policy, list: { input in
            try await checkAccount()
            if !owned { return try await foreignRead("listRecords", query: input.asQueryItems(), space: ref) }
            do {
                let (status, output) = try await account.client.com.atproto.space.listRecords(input: input)
                guard (200...299).contains(status), let output else { throw DriveError.unsupportedServer }
                return output
            } catch let typed as ATProtoError<ComAtprotoSpaceListRecords.Error> where typed.error == .repoNotFound && input.cursor == nil {
                return .init(records: [])
            } catch let xrpc as ATProtoXRPCError where xrpc.error == "RepoNotFound" && input.cursor == nil {
                return .init(records: [])
            }
        }, get: { input in
            try await checkAccount()
            if !owned { return try await foreignRead("getRecord", query: input.asQueryItems(), space: ref) }
            let (status, output) = try await account.client.com.atproto.space.getRecord(input: input)
            guard (200...299).contains(status), let output else { throw DriveError.invalidBlock }
            return output
        }, create: { input in
            try await checkAccount()
            guard access != .reader, owned else { throw DriveError.readOnly }
            let (status, output) = try await account.client.com.atproto.space.createRecord(input: input)
            guard (200...299).contains(status), let output else { throw DriveError.invalidData }
            return output
        }, getLatestCommit: getLatestCommit, listRepoOps: listRepoOps)
    }

    /// Petrel signs Space requests and checks the response MAC on getRecord.
    private func foreignRead<T: Decodable>(_ method: String, query: [URLQueryItem], space: SpaceRef) async throws -> T {
        try await checkAccount()
        let host = try await account.client.resolveDIDToPDSURL(did: space.spaceDID)
        let path = host.appendingPathComponent("xrpc/com.atproto.space.\(method)")
        guard var parts = URLComponents(url: path, resolvingAgainstBaseURL: false) else { throw DriveError.unsupportedServer }
        parts.queryItems = query
        guard let url = parts.url else { throw DriveError.unsupportedServer }
        let (bytes, response) = try await account.credentials.get(url: url, space: space, audience: space.spaceDID)
        guard (200...299).contains(response.statusCode) else { throw DriveError.unsupportedServer }
        return try JSONDecoder().decode(T.self, from: bytes)
    }
}
