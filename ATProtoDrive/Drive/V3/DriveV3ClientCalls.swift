import Foundation
import Petrel

/// `DriveV3Calls` backed directly by a Petrel `ATProtoClient` without depending on `AccountStore`.
/// Used by both the File Provider extension / background sync agent and delegated group OAuth sessions.
/// Fails closed with `DriveError.accountChanged` if the client's active account DID no longer matches `expectedDID`.
struct DriveV3ClientCalls: DriveV3Calls {
    /// Petrel's default of 10 MiB is too small for a page of items with many versions.
    private static let pageLimits = NetworkResponseLimits(maximumWireBytes: 64 << 20, maximumDecodedBytes: 64 << 20)

    let client: ATProtoClient
    let expectedDID: String

    init(client: ATProtoClient, expectedDID: String) {
        self.client = client
        self.expectedDID = expectedDID
    }

    private func activeClient() async throws -> ATProtoClient {
        try Task.checkCancellation()
        let (did, _, _) = await client.getActiveAccountInfo()
        guard did == expectedDID else { throw DriveError.accountChanged }
        return client
    }

    private func output<T>(_ response: (responseCode: Int, data: T?)) throws -> T {
        guard (200...299).contains(response.responseCode), let data = response.data else {
            throw DriveError.unsupportedServer
        }
        return data
    }

    func getSpace(_ input: ComAtprotoSpaceGetSpace.Parameters) async throws -> ComAtprotoSpaceGetSpace.Output {
        try output(await activeClient().com.atproto.space.getSpace(input: input))
    }

    func listRecords(_ input: ComAtprotoSpaceListRecords.Parameters) async throws -> ComAtprotoSpaceListRecords.Output {
        let client = try await activeClient()
        return try output(await NetworkService.withResponseLimits(Self.pageLimits) {
            try await client.com.atproto.space.listRecords(input: input)
        })
    }

    func getRecord(_ input: ComAtprotoSpaceGetRecord.Parameters) async throws -> ComAtprotoSpaceGetRecord.Output {
        try output(await activeClient().com.atproto.space.getRecord(input: input))
    }

    func listRepoOps(_ input: ComAtprotoSpaceListRepoOps.Parameters) async throws -> ComAtprotoSpaceListRepoOps.Output {
        try output(await activeClient().com.atproto.space.listRepoOps(input: input))
    }

    func getLatestCommit(
        _ input: ComAtprotoSpaceGetLatestCommit.Parameters
    ) async throws -> ComAtprotoSpaceGetLatestCommit.Output {
        try output(await activeClient().com.atproto.space.getLatestCommit(input: input))
    }

    func applyWrites(_ input: ComAtprotoSpaceApplyWrites.Input) async throws {
        _ = try output(await activeClient().com.atproto.space.applyWrites(input: input))
    }

    func uploadBlob(_ bytes: Data) async throws -> ComAtprotoRepoUploadBlob.Output {
        try output(await activeClient().com.atproto.repo.uploadBlob(
            data: bytes, mimeType: "application/octet-stream", stripMetadata: false
        ))
    }

    func getBlob(_ input: ComAtprotoSpaceGetBlob.Parameters) async throws -> Data {
        try output(await activeClient().com.atproto.space.getBlob(input: input)).data
    }
}
