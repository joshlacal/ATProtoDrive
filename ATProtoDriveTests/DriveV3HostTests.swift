import Foundation
import Petrel
import Testing
@testable import ATProtoDrive
@testable import DriveCore

/// How the app reads a server's answers. The Swan round trip runs the same code against a real server.
struct DriveV3HostTests {
    private static let owner = "did:plc:alice"
    private var calls = DriveV3StubCalls()

    private func host() throws -> DriveV3PetrelHost {
        try DriveV3PetrelHost(calls: calls, owner: Self.owner, space: SpaceRef(uriString: DriveV3Mac.space))
    }

    private static func refusal(_ name: String, _ status: Int) -> ATProtoXRPCError {
        ATProtoXRPCError(error: name, statusCode: status)
    }

    @Test(arguments: [("full_repo_recovery_required", 409), ("InvalidCursor", 400), ("RepoNotFound", 404)])
    mutating func aLogThatCannotAnswerMeansListEverything(name: String, status: Int) async throws {
        // Swan sends the first of these once it has discarded that part of its log.
        calls.onListRepoOps = { _ in throw Self.refusal(name, status) }
        #expect(try await host().changes(since: "3kq2w7hxyzs2a") == nil)
    }

    @Test(arguments: [("Unauthorized", 401), ("RateLimitExceeded", 429), ("temporarily_unavailable", 503)])
    mutating func otherLogFailuresAreReported(name: String, status: Int) async throws {
        calls.onListRepoOps = { _ in throw Self.refusal(name, status) }
        await #expect(throws: ATProtoXRPCError.self) { try await host().changes(since: "3kq2w7hxyzs2a") }
    }

    @Test(arguments: [
        ("AccountBlobQuotaExceeded", 413, DriveError.storageFull), ("BlobTooLarge", 400, .tooLarge), ("PayloadTooLarge", 413, .tooLarge),
    ])
    mutating func fullStorageIsNotALargeBlob(name: String, status: Int, expected: DriveError) async throws {
        calls.onUploadBlob = { _ in throw Self.refusal(name, status) }
        await #expect(throws: expected) { try await host().upload(Data([1])) }
    }

    @Test mutating func aMissingPermissionAsksToReconnect() async throws {
        calls.onUploadBlob = { _ in throw Self.refusal("ScopeMissingError", 403) }
        await #expect(throws: DriveError.uploadPermissionMissing) { try await host().upload(Data([1])) }
        calls.onGetRecord = { _ in throw Self.refusal("ScopeMissingError", 403) }
        await #expect(throws: ATProtoXRPCError.self) { try await host().read(.vault, key: "self") }
    }

    @Test mutating func pagesTooLargeToReceiveAreSplit() async throws {
        let records = try (0..<900).map { index in
            try ComAtprotoSpaceListRecords.Record(
                collection: NSID(nsidString: DriveV3Kind.item.collection), rkey: RecordKey(keyString: "item\(index)"),
                cid: CIDString(cidString: CID.fromBlob(Data([1])).string), value: ATProtocolUnknown(data: .object([:]))
            )
        }
        calls.onListRecords = { input in
            guard let limit = input.limit, limit <= 250 else { throw NetworkError.responseLimitExceeded("Too large") }
            let start = input.cursor.flatMap(Int.init) ?? 0, end = min(records.count, start + limit)
            return .init(cursor: end < records.count ? String(end) : nil, records: Array(records[start..<end]))
        }
        let listed = try await host().list(.item, values: true)
        #expect(listed.map(\.key) == records.map(\.rkey.description))
    }

    @Test mutating func aRecordTooLargeToReceiveIsAnError() async throws {
        calls.onListRecords = { _ in throw NetworkError.responseLimitExceeded("Too large") }
        await #expect(throws: NetworkError.self) { try await host().list(.item, values: true) }
    }

    @Test mutating func aMissingRecordIsNotAnError() async throws {
        calls.onGetRecord = { _ in throw Self.refusal("RecordNotFound", 404) }
        #expect(try await host().read(.vault, key: "self") == nil)
        calls.onGetRecord = { _ in throw Self.refusal("Unauthorized", 401) }
        await #expect(throws: ATProtoXRPCError.self) { try await host().read(.vault, key: "self") }
    }

    @Test mutating func substitutedBlobsAreRefused() async throws {
        calls.onGetBlob = { _ in Data([2]) }
        await #expect(throws: DriveError.invalidBlock) { try await host().download(CID.fromBlob(Data([1])).string) }
    }

    @Test func anotherAccountsSpaceIsRefused() throws {
        #expect(throws: DriveError.readOnly) {
            try DriveV3PetrelHost(calls: calls, owner: "did:plc:bob", space: SpaceRef(uriString: DriveV3Mac.space))
        }
    }
}

struct DriveV3StubCalls: DriveV3Calls {
    var onListRecords: @Sendable (ComAtprotoSpaceListRecords.Parameters) throws -> ComAtprotoSpaceListRecords.Output = { _ in throw DriveError.offline }
    var onGetRecord: @Sendable (ComAtprotoSpaceGetRecord.Parameters) throws -> ComAtprotoSpaceGetRecord.Output = { _ in throw DriveError.offline }
    var onListRepoOps: @Sendable (ComAtprotoSpaceListRepoOps.Parameters) throws -> ComAtprotoSpaceListRepoOps.Output = { _ in throw DriveError.offline }
    var onUploadBlob: @Sendable (Data) throws -> ComAtprotoRepoUploadBlob.Output = { _ in throw DriveError.offline }
    var onGetBlob: @Sendable (ComAtprotoSpaceGetBlob.Parameters) throws -> Data = { _ in throw DriveError.offline }

    func getSpace(_ input: ComAtprotoSpaceGetSpace.Parameters) async throws -> ComAtprotoSpaceGetSpace.Output { throw DriveError.offline }
    func listRecords(_ input: ComAtprotoSpaceListRecords.Parameters) async throws -> ComAtprotoSpaceListRecords.Output { try onListRecords(input) }
    func getRecord(_ input: ComAtprotoSpaceGetRecord.Parameters) async throws -> ComAtprotoSpaceGetRecord.Output { try onGetRecord(input) }
    func listRepoOps(_ input: ComAtprotoSpaceListRepoOps.Parameters) async throws -> ComAtprotoSpaceListRepoOps.Output { try onListRepoOps(input) }
    func getLatestCommit(_ input: ComAtprotoSpaceGetLatestCommit.Parameters) async throws -> ComAtprotoSpaceGetLatestCommit.Output { throw DriveError.offline }
    func applyWrites(_ input: ComAtprotoSpaceApplyWrites.Input) async throws { throw DriveError.offline }
    func uploadBlob(_ bytes: Data) async throws -> ComAtprotoRepoUploadBlob.Output { try onUploadBlob(bytes) }
    func getBlob(_ input: ComAtprotoSpaceGetBlob.Parameters) async throws -> Data { try onGetBlob(input) }
}
