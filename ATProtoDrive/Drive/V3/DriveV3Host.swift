import Foundation
import Petrel

enum DriveV3Write: Sendable {
    case create(DriveV3Kind, key: String, ATProtocolUnknown)
    case update(DriveV3Kind, key: String, ATProtocolUnknown)
    case delete(DriveV3Kind, key: String)

    var kind: DriveV3Kind {
        switch self {
        case .create(let kind, _, _), .update(let kind, _, _), .delete(let kind, _): kind
        }
    }

    var key: String {
        switch self {
        case .create(_, let key, _), .update(_, let key, _), .delete(_, let key): key
        }
    }
}

struct DriveV3Listed: Sendable {
    let key: String
    /// Present only when values were asked for.
    let record: ATProtocolUnknown?
}

/// Everything storage v3 needs from a server. The server is trusted to store data, not to be truthful about it.
protocol DriveV3Host: Sendable {
    /// Throws `DriveError.wrongPolicy` unless only the owner can use the Space.
    func checkPolicy() async throws
    func list(_ kind: DriveV3Kind, values: Bool) async throws -> [DriveV3Listed]
    /// Nil when the record is absent.
    func read(_ kind: DriveV3Kind, key: String) async throws -> ATProtocolUnknown?
    /// Keys of the items written or deleted after `rev`, or nil when the server's log can't say.
    func changes(since rev: String) async throws -> Set<String>?
    func latestRev() async throws -> String?
    /// Stores every write or none of them. Any error may also mean the answer was lost.
    func apply(_ writes: [DriveV3Write]) async throws
    /// Throws `DriveError.tooLarge` when the server refuses a blob of this size.
    func upload(_ bytes: Data) async throws -> Blob
    /// Throws `DriveError.invalidBlock` when the blob is gone.
    func download(_ cid: String) async throws -> Data
}

/// The owner's own Space on their account server.
struct DriveV3PetrelHost: DriveV3Host {
    private static let pageSize = 1000

    let account: AccountStore.Account
    let space: SpaceRef
    private let repo: DID

    init(account: AccountStore.Account, space: SpaceRef) throws {
        guard space.spaceDID == account.id else { throw DriveError.readOnly }
        self.account = account
        self.space = space
        repo = try DID(didString: account.id)
    }

    private func client() async throws -> ATProtoClient {
        try Task.checkCancellation()
        let (did, _, _) = await account.client.getActiveAccountInfo()
        guard did == account.id else { throw DriveError.accountChanged }
        return account.client
    }

    private func output<T>(_ response: (responseCode: Int, data: T?)) throws -> T {
        guard (200...299).contains(response.responseCode), let data = response.data else {
            throw DriveError.unsupportedServer
        }
        return data
    }

    func checkPolicy() async throws {
        do {
            let found = try output(await client().com.atproto.space.getSpace(input: .init(space: space)))
            guard found.space == space, SpaceDetailModel.summarizePolicy(found.policy) == .personal else {
                throw DriveError.wrongPolicy
            }
        } catch let error as any DriveV3ServerError where error.name == "SpaceNotFound" {
            throw DriveError.notConfigured
        }
    }

    func list(_ kind: DriveV3Kind, values: Bool) async throws -> [DriveV3Listed] {
        let collection = try NSID(nsidString: kind.collection)
        var found: [DriveV3Listed] = [], seen: Set<String> = [], cursor: String?
        repeat {
            do {
                let page = try output(await client().com.atproto.space.listRecords(input: .init(
                    space: space, repo: repo, collection: collection, limit: Self.pageSize,
                    cursor: cursor, excludeValues: !values
                )))
                guard page.records.allSatisfy({ $0.collection == collection && (!values || $0.value != nil) }) else {
                    throw DriveError.invalidData
                }
                found += page.records.map { .init(key: $0.rkey.description, record: values ? $0.value : nil) }
                cursor = page.cursor
            } catch let error as any DriveV3ServerError where error.name == "RepoNotFound" && cursor == nil {
                return []
            }
            if let cursor, !seen.insert(cursor).inserted { throw DriveError.invalidData }
        } while cursor != nil
        return found
    }

    func read(_ kind: DriveV3Kind, key: String) async throws -> ATProtocolUnknown? {
        do {
            let found = try output(await client().com.atproto.space.getRecord(input: .init(
                space: space, repo: repo, collection: NSID(nsidString: kind.collection), rkey: RecordKey(keyString: key)
            )))
            let expected = try space.recordURI(authorDID: account.id, collection: kind.collection, recordKey: key)
            guard found.uri == expected else { throw DriveError.invalidData }
            return found.value
        } catch let error as any DriveV3ServerError where ["RecordNotFound", "RepoNotFound"].contains(error.name) {
            return nil
        }
    }

    func changes(since rev: String) async throws -> Set<String>? {
        guard let since = try? TID(tidString: rev) else { return nil }
        var keys: Set<String> = [], seen: Set<String> = [], cursor: String?
        repeat {
            do {
                let page = try output(await client().com.atproto.space.listRepoOps(input: .init(
                    space: space, repo: repo, since: since, limit: Self.pageSize, cursor: cursor, excludeValues: true
                )))
                for entry in page.ops where entry.collection.description == DriveV3Kind.item.collection {
                    keys.insert(entry.rkey.description)
                }
                cursor = page.cursor
            } catch let error as any DriveV3ServerError
                where ["InvalidCursor", "InvalidRequest", "RepoNotFound"].contains(error.name) {
                return nil
            }
            if let cursor, !seen.insert(cursor).inserted { return nil }
        } while cursor != nil
        return keys
    }

    func latestRev() async throws -> String? {
        do {
            return try output(await client().com.atproto.space.getLatestCommit(
                input: .init(space: space, repo: repo)
            )).commit.rev.description
        } catch let error as any DriveV3ServerError where error.name == "RepoNotFound" {
            return nil
        }
    }

    func apply(_ writes: [DriveV3Write]) async throws {
        let input = try DriveV3Wire.input(writes, space: space, repo: repo)
        _ = try output(await client().com.atproto.space.applyWrites(input: input))
    }

    func upload(_ bytes: Data) async throws -> Blob {
        do {
            let blob = try output(await client().com.atproto.repo.uploadBlob(
                data: bytes, mimeType: "application/octet-stream", stripMetadata: false
            )).blob
            guard blob.ref?.cid == CID.fromBlob(bytes) else { throw DriveError.invalidBlock }
            return blob
        } catch let error as any DriveV3ServerError where error.statusCode == 413 || error.name == "BlobTooLarge" {
            throw DriveError.tooLarge
        }
    }

    func download(_ cid: String) async throws -> Data {
        do {
            let bytes = try output(await client().com.atproto.space.getBlob(
                input: .init(space: space, repo: repo, cid: CIDString(cidString: cid))
            )).data
            guard CID.fromBlob(bytes).string == cid else { throw DriveError.invalidBlock }
            return bytes
        } catch let error as any DriveV3ServerError where error.name == "BlobNotFound" {
            throw DriveError.invalidBlock
        }
    }
}

enum DriveV3Wire {
    static func input(_ writes: [DriveV3Write], space: SpaceRef, repo: DID) throws -> ComAtprotoSpaceApplyWrites.Input {
        try .init(space: space, repo: repo, validate: false, writes: writes.map { write in
            let collection = try NSID(nsidString: write.kind.collection)
            let key = try RecordKey(keyString: write.key)
            return switch write {
            case .create(_, _, let record):
                .init(ComAtprotoSpaceApplyWrites.Create(collection: collection, rkey: key, value: record))
            case .update(_, _, let record):
                .init(ComAtprotoSpaceApplyWrites.Update(collection: collection, rkey: key, value: record))
            case .delete:
                .init(ComAtprotoSpaceApplyWrites.Delete(collection: collection, rkey: key))
            }
        })
    }
}

/// The error name a server sent, whether or not Petrel knows it for that call.
protocol DriveV3ServerError: Error {
    var name: String { get }
    var statusCode: Int { get }
}

extension DriveV3ServerError {
    /// The server read the request and said no, rather than being busy or wanting a new sign-in.
    var isRefusal: Bool { (400..<500).contains(statusCode) && ![401, 403, 408, 429].contains(statusCode) }
}

extension ATProtoXRPCError: DriveV3ServerError {
    var name: String { error }
}

extension ATProtoError: DriveV3ServerError {
    var name: String { error.errorName }
}
