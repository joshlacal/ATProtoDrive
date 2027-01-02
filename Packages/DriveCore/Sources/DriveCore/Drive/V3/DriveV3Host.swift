import Foundation
import Petrel

public enum DriveV3Write: Sendable {
    case create(DriveV3Kind, key: String, ATProtocolUnknown)
    case update(DriveV3Kind, key: String, ATProtocolUnknown)
    case delete(DriveV3Kind, key: String)

    public var kind: DriveV3Kind {
        switch self {
        case .create(let kind, _, _), .update(let kind, _, _), .delete(let kind, _): kind
        }
    }

    public var key: String {
        switch self {
        case .create(_, let key, _), .update(_, let key, _), .delete(_, let key): key
        }
    }
}

public struct DriveV3Listed: Sendable {
    public let key: String
    /// Present only when values were asked for.
    public let record: ATProtocolUnknown?

    public init(key: String, record: ATProtocolUnknown?) {
        self.key = key
        self.record = record
    }
}

/// Everything storage v3 needs from a server. The server is trusted to store data, not to be truthful about it.
public protocol DriveV3Host: Sendable {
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

public enum DriveV3Wire {
    public static func input(_ writes: [DriveV3Write], space: SpaceRef, repo: DID) throws -> ComAtprotoSpaceApplyWrites.Input {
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
public protocol DriveV3ServerError: Error {
    var name: String { get }
    var statusCode: Int { get }
    /// By lowercase name.
    var headers: [String: String] { get }
    var serverMessage: String? { get }
}

extension DriveV3ServerError {
    public var serverMessage: String? { nil }

    /// The server can't take more work right now.
    public var isBusy: Bool { statusCode == 503 }

    /// The server read the request and said no, rather than being busy or wanting a new sign-in.
    public var isRefusal: Bool { (400..<500).contains(statusCode) && ![401, 403, 408, 429].contains(statusCode) }
}

extension ATProtoXRPCError: DriveV3ServerError {
    public var name: String { error }
    public var serverMessage: String? { message }
}

extension ATProtoError: DriveV3ServerError {
    public var name: String { error.errorName }
    public var serverMessage: String? { message }
}
