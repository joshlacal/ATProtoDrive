import Foundation
import Petrel

/// The requests storage v3 sends. The app sends them as the signed-in account.
public protocol DriveV3Calls: Sendable {
    func getSpace(_ input: ComAtprotoSpaceGetSpace.Parameters) async throws -> ComAtprotoSpaceGetSpace.Output
    func listRecords(_ input: ComAtprotoSpaceListRecords.Parameters) async throws -> ComAtprotoSpaceListRecords.Output
    func getRecord(_ input: ComAtprotoSpaceGetRecord.Parameters) async throws -> ComAtprotoSpaceGetRecord.Output
    func listRepoOps(_ input: ComAtprotoSpaceListRepoOps.Parameters) async throws -> ComAtprotoSpaceListRepoOps.Output
    func getLatestCommit(_ input: ComAtprotoSpaceGetLatestCommit.Parameters) async throws -> ComAtprotoSpaceGetLatestCommit.Output
    func applyWrites(_ input: ComAtprotoSpaceApplyWrites.Input) async throws
    func uploadBlob(_ bytes: Data) async throws -> ComAtprotoRepoUploadBlob.Output
    func getBlob(_ input: ComAtprotoSpaceGetBlob.Parameters) async throws -> Data
}

/// The owner's own Space on their account server.
public struct DriveV3PetrelHost: DriveV3Host {
    private static let pageSize = 1000

    public let calls: any DriveV3Calls
    public let space: SpaceRef
    private let repo: DID

    public init(calls: any DriveV3Calls, owner: String, space: SpaceRef) throws {
        guard space.spaceDID == owner else { throw DriveError.readOnly }
        self.calls = calls
        self.space = space
        repo = try DID(didString: owner)
    }

    public func checkPolicy() async throws {
        do {
            let found = try await calls.getSpace(.init(space: space))
            guard found.space == space, case .comAtprotoPersonalspacePolicy = found.policy else {
                throw DriveError.wrongPolicy
            }
        } catch let error as any DriveV3ServerError where error.name == "SpaceNotFound" {
            throw DriveError.notConfigured
        }
    }

    public func list(_ kind: DriveV3Kind, values: Bool) async throws -> [DriveV3Listed] {
        let collection = try NSID(nsidString: kind.collection)
        var found: [DriveV3Listed] = [], seen: Set<String> = [], cursor: String?, limit = Self.pageSize
        while true {
            do {
                let page = try await calls.listRecords(.init(
                    space: space, repo: repo, collection: collection, limit: limit,
                    cursor: cursor, excludeValues: !values
                ))
                guard page.records.allSatisfy({ $0.collection == collection && (!values || $0.value != nil) }) else {
                    throw DriveError.invalidData
                }
                found += page.records.map { .init(key: $0.rkey.description, record: values ? $0.value : nil) }
                cursor = page.cursor
            } catch let error as any DriveV3ServerError where error.name == "RepoNotFound" && cursor == nil {
                return []
            } catch NetworkError.responseLimitExceeded where limit > 1 {
                // Items with many versions make large pages.
                limit /= 2
                continue
            }
            guard let cursor else { return found }
            guard seen.insert(cursor).inserted else { throw DriveError.invalidData }
        }
    }

    public func read(_ kind: DriveV3Kind, key: String) async throws -> ATProtocolUnknown? {
        do {
            let found = try await calls.getRecord(.init(
                space: space, repo: repo, collection: NSID(nsidString: kind.collection), rkey: RecordKey(keyString: key)
            ))
            let expected = try space.recordURI(authorDID: space.spaceDID, collection: kind.collection, recordKey: key)
            guard found.uri == expected else { throw DriveError.invalidData }
            return found.value
        } catch let error as any DriveV3ServerError where ["RecordNotFound", "RepoNotFound", "SpaceNotFound"].contains(error.name) {
            return nil
        }
    }

    public func changes(since rev: String) async throws -> Set<String>? {
        guard let since = try? TID(tidString: rev) else { return nil }
        var keys: Set<String> = [], seen: Set<String> = [], cursor: String?
        repeat {
            do {
                let page = try await calls.listRepoOps(.init(
                    space: space, repo: repo, since: since, limit: Self.pageSize, cursor: cursor, excludeValues: true
                ))
                for entry in page.ops where entry.collection.description == DriveV3Kind.item.collection {
                    keys.insert(entry.rkey.description)
                }
                cursor = page.cursor
            } catch let error as any DriveV3ServerError where error.isRefusal {
                // The log only saves time. Swan discards old entries, then refuses with a name of its own.
                return nil
            }
            if let cursor, !seen.insert(cursor).inserted { return nil }
        } while cursor != nil
        return keys
    }

    public func latestRev() async throws -> String? {
        do {
            return try await calls.getLatestCommit(.init(space: space, repo: repo)).commit.rev.description
        } catch let error as any DriveV3ServerError where error.name == "RepoNotFound" {
            return nil
        }
    }

    public func apply(_ writes: [DriveV3Write]) async throws {
        try await calls.applyWrites(DriveV3Wire.input(writes, space: space, repo: repo))
    }

    public func upload(_ bytes: Data) async throws -> Blob {
        do {
            let blob = try await calls.uploadBlob(bytes).blob
            guard blob.ref?.cid == CID.fromBlob(bytes) else { throw DriveError.invalidBlock }
            return blob
        } catch let error as any DriveV3ServerError where error.name == "AccountBlobQuotaExceeded" {
            throw DriveError.storageFull
        } catch let error as any DriveV3ServerError where error.statusCode == 403 {
            // The account signed in before Drive asked to upload.
            throw DriveError.uploadPermissionMissing
        } catch let error as any DriveV3ServerError where error.statusCode == 413 || error.name == "BlobTooLarge" {
            throw DriveError.tooLarge
        }
    }

    public func download(_ cid: String) async throws -> Data {
        do {
            let bytes = try await calls.getBlob(.init(space: space, repo: repo, cid: CIDString(cidString: cid)))
            guard CID.fromBlob(bytes).string == cid else { throw DriveError.invalidBlock }
            return bytes
        } catch let error as any DriveV3ServerError where error.name == "BlobNotFound" {
            throw DriveError.invalidBlock
        }
    }
}
