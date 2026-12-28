import Foundation
import Petrel

/// Sends requests as one signed-in account, and never as another.
public struct DriveV3ClientCalls: DriveV3Calls {
    /// Petrel's default of 10 MiB is too small for a page of items with many versions.
    private static let pageLimits = NetworkResponseLimits(maximumWireBytes: 64 << 20, maximumDecodedBytes: 64 << 20)

    private let session: ATProtoClient
    private let did: String

    public init(client: ATProtoClient, did: String) {
        session = client
        self.did = did
    }

    private func client() async throws -> ATProtoClient {
        try Task.checkCancellation()
        let (did, _, _) = await session.getActiveAccountInfo()
        guard did == self.did else { throw DriveError.accountChanged }
        return session
    }

    private func output<T>(_ response: (responseCode: Int, data: T?)) throws -> T {
        guard (200...299).contains(response.responseCode), let data = response.data else {
            throw DriveError.unsupportedServer
        }
        return data
    }

    public func getSpace(_ input: ComAtprotoSpaceGetSpace.Parameters) async throws -> ComAtprotoSpaceGetSpace.Output {
        try output(await client().com.atproto.space.getSpace(input: input))
    }

    public func listRecords(_ input: ComAtprotoSpaceListRecords.Parameters) async throws -> ComAtprotoSpaceListRecords.Output {
        let client = try await client()
        return try output(await NetworkService.withResponseLimits(Self.pageLimits) {
            try await client.com.atproto.space.listRecords(input: input)
        })
    }

    public func getRecord(_ input: ComAtprotoSpaceGetRecord.Parameters) async throws -> ComAtprotoSpaceGetRecord.Output {
        try output(await client().com.atproto.space.getRecord(input: input))
    }

    public func listRepoOps(_ input: ComAtprotoSpaceListRepoOps.Parameters) async throws -> ComAtprotoSpaceListRepoOps.Output {
        try output(await client().com.atproto.space.listRepoOps(input: input))
    }

    public func getLatestCommit(
        _ input: ComAtprotoSpaceGetLatestCommit.Parameters
    ) async throws -> ComAtprotoSpaceGetLatestCommit.Output {
        try output(await client().com.atproto.space.getLatestCommit(input: input))
    }

    public func applyWrites(_ input: ComAtprotoSpaceApplyWrites.Input) async throws {
        _ = try output(await client().com.atproto.space.applyWrites(input: input))
    }

    public func uploadBlob(_ bytes: Data) async throws -> ComAtprotoRepoUploadBlob.Output {
        try output(await client().com.atproto.repo.uploadBlob(
            data: bytes, mimeType: "application/octet-stream", stripMetadata: false
        ))
    }

    public func getBlob(_ input: ComAtprotoSpaceGetBlob.Parameters) async throws -> Data {
        try output(await client().com.atproto.space.getBlob(input: input)).data
    }
}
