import Foundation
import Petrel

public enum RepositoryTarget: Hashable, Sendable {
    case connectedAccount(did: String)
    case publicIdentifier(String)
}

public struct ResolvedRepository: Identifiable, Hashable, Sendable {
    public var id: String { scope.stableID }
    public let did: String
    public let handle: String?
    public let pdsURL: URL
    public let connectedAccountDID: String?
    public let handleIsCorrect: Bool?

    public var scope: RepositoryScope {
        .publicRepository(did: did, pdsURL: pdsURL)
    }

    public init(
        did: String,
        handle: String? = nil,
        pdsURL: URL,
        connectedAccountDID: String? = nil,
        handleIsCorrect: Bool? = nil
    ) {
        self.did = did
        self.handle = handle
        self.pdsURL = pdsURL
        self.connectedAccountDID = connectedAccountDID
        self.handleIsCorrect = handleIsCorrect
    }
}

public struct RepositoryDescription: Hashable, Sendable {
    public let repository: ResolvedRepository
    public let collections: [String]

    public init(repository: ResolvedRepository, collections: [String]) {
        self.repository = repository
        self.collections = collections
    }
}

public struct RepositoryRecordPage: Hashable, Sendable {
    public let records: [RecordRow]
    public let cursor: String?

    public init(records: [RecordRow], cursor: String?) {
        self.records = records
        self.cursor = cursor
    }
}

public struct PublicDecodedRecord: Sendable {
    public let uri: String
    public let collection: String
    public let rkey: String
    public let cid: String
    public let value: ATProtocolUnknown
    public let origin: RecordOrigin

    public init(
        uri: String,
        collection: String,
        rkey: String,
        cid: String,
        value: ATProtocolUnknown,
        origin: RecordOrigin
    ) {
        self.uri = uri
        self.collection = collection
        self.rkey = rkey
        self.cid = cid
        self.value = value
        self.origin = origin
    }
}

public struct RepositoryDecodedRecordPage: Sendable {
    public let records: [PublicDecodedRecord]
    public let cursor: String?

    public init(records: [PublicDecodedRecord], cursor: String?) {
        self.records = records
        self.cursor = cursor
    }
}

public protocol PublicRepositoryServing: Sendable {
    func resolve(target: RepositoryTarget) async throws -> ResolvedRepository
    func describe(_ repository: ResolvedRepository) async throws -> RepositoryDescription
    func listRecords(
        in repository: ResolvedRepository,
        collection: String,
        cursor: String?,
        limit: Int,
        reverse: Bool
    ) async throws -> RepositoryRecordPage
    func listDecodedRecords(
        in repository: ResolvedRepository,
        collection: String,
        cursor: String?,
        limit: Int,
        reverse: Bool
    ) async throws -> RepositoryDecodedRecordPage
    func getRecord(
        in repository: ResolvedRepository,
        collection: String,
        rkey: String,
        cid: String?
    ) async throws -> RecordRow
}

public extension PublicRepositoryServing {
    func listDecodedRecords(
        in repository: ResolvedRepository,
        collection: String,
        cursor: String?,
        limit: Int,
        reverse: Bool
    ) async throws -> RepositoryDecodedRecordPage {
        let page = try await listRecords(
            in: repository,
            collection: collection,
            cursor: cursor,
            limit: limit,
            reverse: reverse
        )
        let decoder = JSONDecoder()
        let decoded = try page.records.map { row in
            guard row.collection == collection else {
                throw BrowserFailure.identityMismatch(expected: collection, actual: row.collection)
            }
            guard row.uri.hasPrefix("at://\(repository.did)/\(collection)/") else {
                throw BrowserFailure.identityMismatch(
                    expected: "at://\(repository.did)/\(collection)/…",
                    actual: row.uri
                )
            }
            if case .publicRepository(let did) = row.origin, did != repository.did {
                throw BrowserFailure.identityMismatch(expected: repository.did, actual: did)
            }
            let value: ATProtocolUnknown
            do {
                value = try decoder.decode(ATProtocolUnknown.self, from: Data(row.json.utf8))
            } catch {
                throw BrowserFailure.decodeFailure(endpoint: row.uri, statusCode: 200)
            }
            return PublicDecodedRecord(
                uri: row.uri,
                collection: row.collection,
                rkey: row.rkey,
                cid: row.cid,
                value: value,
                origin: row.origin
            )
        }
        return RepositoryDecodedRecordPage(records: decoded, cursor: page.cursor)
    }
}
