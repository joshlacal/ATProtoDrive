//
//  BackupService.swift
//  ATProtoDrive
//

import CryptoKit
import Darwin
import Foundation
import Petrel
import DriveCore

public struct BackupService: Sendable {
    public static let defaultMaximumPublicCARBytes: Int = 512 * 1_048_576
    public static let defaultMaximumManifestBytes: Int = 1 * 1_048_576
    public static let defaultMaximumRecordsIndexBytes: Int = 256 * 1_048_576

    public struct FileLimits: Sendable, Equatable {
        public let maximumManifestBytes: Int
        public let maximumRecordsIndexBytes: Int
        public let maximumArchiveBytes: Int

        public init(
            maximumManifestBytes: Int = BackupService.defaultMaximumManifestBytes,
            maximumRecordsIndexBytes: Int = BackupService.defaultMaximumRecordsIndexBytes,
            maximumArchiveBytes: Int = BackupService.defaultMaximumPublicCARBytes
        ) {
            self.maximumManifestBytes = maximumManifestBytes
            self.maximumRecordsIndexBytes = maximumRecordsIndexBytes
            self.maximumArchiveBytes = maximumArchiveBytes
        }

        public static let `default` = FileLimits()
    }

    public struct StreamedFileDigest: Equatable, Sendable {
        public let byteCount: Int64
        public let sha256Hex: String

        public init(byteCount: Int64, sha256Hex: String) {
            self.byteCount = byteCount
            self.sha256Hex = sha256Hex
        }
    }

    public struct Operations: Sendable {
        public typealias ProgressHandler = @Sendable (_ bytesCompleted: Int64, _ totalBytes: Int64?) -> Void

        /// Unauthenticated GET <pdsURL>/xrpc/com.atproto.sync.getRepo?did=<did> returning in-memory `Data`.
        public let fetchPublicRepoCAR: @Sendable (
            _ pdsURL: URL,
            _ did: String,
            _ progress: ProgressHandler?
        ) async throws -> Data

        /// Unauthenticated streaming GET <pdsURL>/xrpc/com.atproto.sync.getRepo?did=<did> directly to a staging file on disk.
        public let downloadPublicRepoCAR: @Sendable (
            _ pdsURL: URL,
            _ did: String,
            _ destinationURL: URL,
            _ progress: ProgressHandler?
        ) async throws -> DownloadedPublicCARFile

        /// Resolves the author's DID document and extracts the `#atproto` signing key.
        public let resolveAtprotoSigningKey: @Sendable (
            _ did: String
        ) async throws -> RepoVerifier.ResolvedAtprotoSigningKey

        /// Parses and structurally verifies a public ATProto CAR v1 export offline (without signature verification),
        /// extracting pretty-printed JSON records.
        public let verifyPublicCAR: @Sendable (
            _ data: Data,
            _ expectedDID: String
        ) throws -> VerifiedCARSnapshot

        /// Parses and cryptographically verifies a public ATProto CAR v1 export including its ATProto v3 root commit
        /// signature, extracting pretty-printed JSON records.
        public let verifySignedPublicCAR: @Sendable (
            _ data: Data,
            _ expectedDID: String,
            _ signingKey: RepoVerifier.ResolvedAtprotoSigningKey
        ) throws -> VerifiedCARSnapshot

        /// Lightweight offline structural verification of a public ATProto CAR v1 export without formatting record JSON.
        public let verifyPublicCARMetadata: @Sendable (
            _ data: Data,
            _ expectedDID: String
        ) throws -> VerifiedArchiveMetadata

        /// Lightweight cryptographic verification of a public ATProto CAR v1 export without formatting record JSON.
        public let verifySignedPublicCARMetadata: @Sendable (
            _ data: Data,
            _ expectedDID: String,
            _ signingKey: RepoVerifier.ResolvedAtprotoSigningKey
        ) throws -> VerifiedArchiveMetadata

        /// Authenticated owner fetch for a Space repository via `com.atproto.space.getRepo`.
        public let fetchOwnSpaceRepo: @Sendable (
            _ account: AccountStore.Account,
            _ space: SpaceRef,
            _ repoDID: DID
        ) async throws -> (responseCode: Int, data: Data?)

        /// Resolves a writer DID to its PDS URL for Space repository access.
        public let resolveSpaceWriterPDS: @Sendable (
            _ account: AccountStore.Account,
            _ writerDID: String
        ) async throws -> URL

        /// MAC-verified Space credential fetch for a foreign writer's `com.atproto.space.getRepo`.
        public let fetchForeignSpaceRepo: @Sendable (
            _ account: AccountStore.Account,
            _ url: URL,
            _ space: SpaceRef
        ) async throws -> (responseCode: Int, data: Data)

        /// Verifies a Space STAR repository archive via `SpaceSTAR.verify` and extracts pretty-printed JSON records.
        public let verifySpaceArchive: @Sendable (
            _ data: Data,
            _ space: SpaceRef,
            _ repoDID: String
        ) throws -> VerifiedCARSnapshot

        /// Lightweight verification of a Space STAR repository archive via `SpaceSTAR.verify` without formatting record JSON.
        public let verifySpaceArchiveMetadata: @Sendable (
            _ data: Data,
            _ space: SpaceRef,
            _ repoDID: String
        ) throws -> VerifiedArchiveMetadata

        public init(
            fetchPublicRepoCAR: (@Sendable (
                _ pdsURL: URL,
                _ did: String,
                _ progress: ProgressHandler?
            ) async throws -> Data)? = nil,
            downloadPublicRepoCAR: (@Sendable (
                _ pdsURL: URL,
                _ did: String,
                _ destinationURL: URL,
                _ progress: ProgressHandler?
            ) async throws -> DownloadedPublicCARFile)? = nil,
            resolveAtprotoSigningKey: @escaping @Sendable (
                _ did: String
            ) async throws -> RepoVerifier.ResolvedAtprotoSigningKey = BackupService.liveResolveAtprotoSigningKey,
            verifyPublicCAR: @escaping @Sendable (
                _ data: Data,
                _ expectedDID: String
            ) throws -> VerifiedCARSnapshot = BackupService.verifyPublicCAR,
            verifySignedPublicCAR: @escaping @Sendable (
                _ data: Data,
                _ expectedDID: String,
                _ signingKey: RepoVerifier.ResolvedAtprotoSigningKey
            ) throws -> VerifiedCARSnapshot = BackupService.verifySignedPublicCAR,
            verifyPublicCARMetadata: @escaping @Sendable (
                _ data: Data,
                _ expectedDID: String
            ) throws -> VerifiedArchiveMetadata = BackupService.verifyPublicCARMetadata,
            verifySignedPublicCARMetadata: @escaping @Sendable (
                _ data: Data,
                _ expectedDID: String,
                _ signingKey: RepoVerifier.ResolvedAtprotoSigningKey
            ) throws -> VerifiedArchiveMetadata = BackupService.verifySignedPublicCARMetadata,
            fetchOwnSpaceRepo: @escaping @Sendable (
                _ account: AccountStore.Account,
                _ space: SpaceRef,
                _ repoDID: DID
            ) async throws -> (responseCode: Int, data: Data?) = BackupService.liveFetchOwnSpaceRepo,
            resolveSpaceWriterPDS: @escaping @Sendable (
                _ account: AccountStore.Account,
                _ writerDID: String
            ) async throws -> URL = BackupService.liveResolveSpaceWriterPDS,
            fetchForeignSpaceRepo: @escaping @Sendable (
                _ account: AccountStore.Account,
                _ url: URL,
                _ space: SpaceRef
            ) async throws -> (responseCode: Int, data: Data) = BackupService.liveFetchForeignSpaceRepo,
            verifySpaceArchive: @escaping @Sendable (
                _ data: Data,
                _ space: SpaceRef,
                _ repoDID: String
            ) throws -> VerifiedCARSnapshot = BackupService.verifySpaceSTAR,
            verifySpaceArchiveMetadata: @escaping @Sendable (
                _ data: Data,
                _ space: SpaceRef,
                _ repoDID: String
            ) throws -> VerifiedArchiveMetadata = BackupService.verifySpaceSTARMetadata
        ) {
            self.fetchPublicRepoCAR = fetchPublicRepoCAR ?? BackupService.liveFetchPublicRepoCAR
            if let downloadPublicRepoCAR {
                self.downloadPublicRepoCAR = downloadPublicRepoCAR
            } else if let customFetch = fetchPublicRepoCAR {
                self.downloadPublicRepoCAR = { pdsURL, did, destinationURL, progress in
                    let data = try await customFetch(pdsURL, did, progress)
                    try BackupService.writeStagedDownloadFile(data, to: destinationURL)
                    let sha256 = BackupCoding.sha256Hex(of: data)
                    return DownloadedPublicCARFile(
                        fileURL: destinationURL,
                        byteCount: Int64(data.count),
                        sha256Hex: sha256
                    )
                }
            } else {
                self.downloadPublicRepoCAR = BackupService.liveDownloadPublicRepoCAR
            }
            self.resolveAtprotoSigningKey = resolveAtprotoSigningKey
            self.verifyPublicCAR = verifyPublicCAR
            self.verifySignedPublicCAR = verifySignedPublicCAR
            self.verifyPublicCARMetadata = verifyPublicCARMetadata
            self.verifySignedPublicCARMetadata = verifySignedPublicCARMetadata
            self.fetchOwnSpaceRepo = fetchOwnSpaceRepo
            self.resolveSpaceWriterPDS = resolveSpaceWriterPDS
            self.fetchForeignSpaceRepo = fetchForeignSpaceRepo
            self.verifySpaceArchive = verifySpaceArchive
            self.verifySpaceArchiveMetadata = verifySpaceArchiveMetadata
        }

        public static let live = Operations()
    }

    public let operations: Operations
    public let fileLimits: FileLimits

    public init(
        operations: Operations = .live,
        fileLimits: FileLimits = .default
    ) {
        self.operations = operations
        self.fileLimits = fileLimits
    }

    // MARK: - Endpoint Builders

    /// Builds an unauthenticated `GET <pdsURL>/xrpc/com.atproto.sync.getRepo?did=<did>` URL.
    public static func makePublicGetRepoURL(
        pdsURL: URL,
        did: String,
        allowLocalhostDevelopment: Bool = false
    ) throws -> URL {
        let trimmedDID = did.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (try? DID(didString: trimmedDID)) != nil else {
            throw BackupError.invalidIdentifier(did)
        }
        let canonicalOrigin = try DIDDocumentPDSResolver.canonicalPDSOrigin(
            from: pdsURL,
            allowLocalhostDevelopment: allowLocalhostDevelopment
        )
        guard var components = URLComponents(url: canonicalOrigin, resolvingAgainstBaseURL: false) else {
            throw BackupError.invalidURL(pdsURL.absoluteString)
        }
        components.path = "/xrpc/com.atproto.sync.getRepo"
        components.queryItems = [
            URLQueryItem(name: "did", value: trimmedDID)
        ]
        guard let url = components.url else {
            throw BackupError.invalidURL(pdsURL.absoluteString)
        }
        return url
    }

    // MARK: - Live Transports

    /// Strictly unauthenticated fetch of `com.atproto.sync.getRepo` on the resolved target PDS.
    /// NEVER attaches OAuth tokens, DPoP proofs, or cookies.
    public static func liveFetchPublicRepoCAR(
        pdsURL: URL,
        did: String,
        progress: Operations.ProgressHandler?
    ) async throws -> Data {
        let url = try makePublicGetRepoURL(pdsURL: pdsURL, did: did)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.timeoutInterval = 180
        request.setValue("application/vnd.ipld.car", forHTTPHeaderField: "Accept")

        let response: AnonymousHTTPResponse
        do {
            response = try await AnonymousHTTPTransport.fetch(
                request: request,
                maxBytes: defaultMaximumPublicCARBytes,
                allowLocalhostDevelopment: false,
                onProgress: progress
            )
        } catch AnonymousHTTPTransportError.responseTooLarge(let limit) {
            throw BackupError.archiveTooLarge(maxBytes: limit)
        } catch AnonymousHTTPTransportError.nonHTTPResponse {
            throw BackupError.emptyResponse(endpoint: "com.atproto.sync.getRepo")
        } catch let transportError as AnonymousHTTPTransportError {
            throw BackupError.invalidURL(transportError.localizedDescription)
        }

        let statusCode = response.statusCode
        let data = response.data
        guard (200 ... 299).contains(statusCode) else {
            let message = ATProtoErrorParser.parseGeneric(data: data, statusCode: statusCode)?.errorDescription
                ?? String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            throw BackupError.httpError(
                endpoint: "com.atproto.sync.getRepo",
                statusCode: statusCode,
                message: message
            )
        }
        guard !data.isEmpty else {
            throw BackupError.emptyResponse(endpoint: "com.atproto.sync.getRepo")
        }
        return data
    }

    /// Strictly unauthenticated streaming download of `com.atproto.sync.getRepo` directly to `destinationURL`
    /// while computing the SHA-256 digest incrementally and enforcing `maxBytes`.
    /// NEVER attaches OAuth tokens, DPoP proofs, or cookies.
    /// Automatically deletes `destinationURL` on cancellation, size-limit errors, HTTP errors, or empty responses.
    public static func liveDownloadPublicRepoCAR(
        pdsURL: URL,
        did: String,
        destinationURL: URL,
        progress: Operations.ProgressHandler?
    ) async throws -> DownloadedPublicCARFile {
        try await liveDownloadPublicRepoCAR(
            pdsURL: pdsURL,
            did: did,
            destinationURL: destinationURL,
            maxBytes: defaultMaximumPublicCARBytes,
            allowLocalhostDevelopment: false,
            dnsResolver: AnonymousHTTPTransport.systemResolveIPAddresses,
            sessionConfiguration: nil,
            progress: progress
        )
    }

    /// Parameterized streaming download of `com.atproto.sync.getRepo` to disk (unit-testable with custom limits/transport).
    public static func liveDownloadPublicRepoCAR(
        pdsURL: URL,
        did: String,
        destinationURL: URL,
        maxBytes: Int = defaultMaximumPublicCARBytes,
        allowLocalhostDevelopment: Bool = false,
        dnsResolver: @escaping HostIPAddressResolver = AnonymousHTTPTransport.systemResolveIPAddresses,
        sessionConfiguration: URLSessionConfiguration? = nil,
        progress: Operations.ProgressHandler?
    ) async throws -> DownloadedPublicCARFile {
        let url = try makePublicGetRepoURL(
            pdsURL: pdsURL,
            did: did,
            allowLocalhostDevelopment: allowLocalhostDevelopment
        )
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.timeoutInterval = 180
        request.setValue("application/vnd.ipld.car", forHTTPHeaderField: "Accept")

        let response: AnonymousHTTPFileResponse
        do {
            response = try await AnonymousHTTPTransport.downloadToFile(
                request: request,
                destinationURL: destinationURL,
                maxBytes: maxBytes,
                allowLocalhostDevelopment: allowLocalhostDevelopment,
                dnsResolver: dnsResolver,
                sessionConfiguration: sessionConfiguration,
                onProgress: progress
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch AnonymousHTTPTransportError.responseTooLarge(let limit) {
            throw BackupError.archiveTooLarge(maxBytes: limit)
        } catch AnonymousHTTPTransportError.nonHTTPResponse {
            throw BackupError.emptyResponse(endpoint: "com.atproto.sync.getRepo")
        } catch let transportError as AnonymousHTTPTransportError {
            throw BackupError.invalidURL(transportError.localizedDescription)
        } catch {
            throw error
        }

        let statusCode = response.statusCode
        guard (200 ... 299).contains(statusCode) else {
            let errorSnippet = (try? readBoundedRegularFilePrefix(
                response.fileURL,
                maximumBytes: 65_536,
                label: response.fileURL.lastPathComponent
            )) ?? Data()
            try? FileManager.default.removeItem(at: response.fileURL)
            let message = ATProtoErrorParser.parseGeneric(data: errorSnippet, statusCode: statusCode)?.errorDescription
                ?? String(data: errorSnippet, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            throw BackupError.httpError(
                endpoint: "com.atproto.sync.getRepo",
                statusCode: statusCode,
                message: message
            )
        }
        guard response.byteCount > 0 else {
            try? FileManager.default.removeItem(at: response.fileURL)
            throw BackupError.emptyResponse(endpoint: "com.atproto.sync.getRepo")
        }
        return DownloadedPublicCARFile(
            fileURL: response.fileURL,
            byteCount: response.byteCount,
            sha256Hex: response.sha256Hex
        )
    }

    public static func liveFetchOwnSpaceRepo(
        account: AccountStore.Account,
        space: SpaceRef,
        repoDID: DID
    ) async throws -> (responseCode: Int, data: Data?) {
        let limits = NetworkResponseLimits(
            maximumWireBytes: SpaceSTAR.defaultMaximumArchiveBytes,
            maximumDecodedBytes: SpaceSTAR.defaultMaximumArchiveBytes
        )
        let (responseCode, output) = try await NetworkService.withResponseLimits(limits) {
            try await account.client.com.atproto.space.getRepo(
                input: .init(space: space, repo: repoDID)
            )
        }
        return (responseCode, output?.data)
    }

    public static func liveResolveSpaceWriterPDS(
        account: AccountStore.Account,
        writerDID: String
    ) async throws -> URL {
        try await account.client.resolveDIDToPDSURL(did: writerDID)
    }

    public static func liveFetchForeignSpaceRepo(
        account: AccountStore.Account,
        url: URL,
        space: SpaceRef
    ) async throws -> (responseCode: Int, data: Data) {
        let (data, response) = try await account.credentials.get(
            url: url,
            space: space,
            maximumArchiveBytes: SpaceSTAR.defaultMaximumArchiveBytes
        )
        return (response.statusCode, data)
    }

    public static func liveResolveAtprotoSigningKey(
        for did: String
    ) async throws -> RepoVerifier.ResolvedAtprotoSigningKey {
        let document = try await DIDDocumentPDSResolver.shared.resolveDIDDocument(for: did)
        return try RepoVerifier.extractAtprotoSigningKey(from: document, expectedDID: did)
    }

    // MARK: - Archive Verification & Record Extraction

    /// Parses and structurally verifies a public CAR v1 archive offline (no commit signature verification):
    /// 1. Validates CARv1 header, roots, framing, and every block's SHA-256 CID multihash via `CARReader`.
    /// 2. Validates the root commit block's `did` matches `expectedDID`, `version == 3`, and MST root `data` link.
    /// 3. Walks the MST via `MSTTraverser`, checking key ordering, prefix compression, cycles, and depth bounds.
    /// 4. Decodes every record block to pretty-printed JSON.
    public static func verifyPublicCAR(
        data: Data,
        expectedDID: String
    ) throws -> VerifiedCARSnapshot {
        try parseAndVerifyPublicCAR(
            data: data,
            expectedDID: expectedDID,
            signingKey: nil
        )
    }

    /// Parses and cryptographically verifies a public CAR v1 archive, including its ATProto v3 root commit
    /// signature against the resolved `#atproto` signing key.
    public static func verifySignedPublicCAR(
        data: Data,
        expectedDID: String,
        signingKey: RepoVerifier.ResolvedAtprotoSigningKey
    ) throws -> VerifiedCARSnapshot {
        try parseAndVerifyPublicCAR(
            data: data,
            expectedDID: expectedDID,
            signingKey: signingKey
        )
    }

    /// Lightweight offline structural verification of a public CAR v1 archive:
    /// validates CARv1 framing/CIDs, root commit metadata, MST integrity, and record block presence
    /// without decoding or formatting record payloads to pretty-printed JSON.
    public static func verifyPublicCARMetadata(
        data: Data,
        expectedDID: String
    ) throws -> VerifiedArchiveMetadata {
        try parseAndVerifyPublicCARMetadata(
            data: data,
            expectedDID: expectedDID,
            signingKey: nil
        )
    }

    /// Lightweight cryptographic verification of a public CAR v1 archive including its ATProto v3 root commit
    /// signature, without decoding or formatting record payloads to pretty-printed JSON.
    public static func verifySignedPublicCARMetadata(
        data: Data,
        expectedDID: String,
        signingKey: RepoVerifier.ResolvedAtprotoSigningKey
    ) throws -> VerifiedArchiveMetadata {
        try parseAndVerifyPublicCARMetadata(
            data: data,
            expectedDID: expectedDID,
            signingKey: signingKey
        )
    }

    private static func validatePublicCARCommit(
        data: Data,
        expectedDID: String,
        signingKey: RepoVerifier.ResolvedAtprotoSigningKey?
    ) throws -> (reader: CARReader, commitCID: CID, commitRev: String?) {
        let reader: CARReader
        do {
            reader = try CARReader(data: data)
        } catch {
            throw BackupError.verificationFailed("Invalid CAR archive: \(error.localizedDescription)")
        }

        guard let commitCID = reader.roots.first else {
            throw BackupError.verificationFailed("CAR archive header does not specify a root commit CID.")
        }

        let decodedRoot: Any?
        do {
            decodedRoot = try reader.decodeBlock(for: commitCID.bytes)
        } catch {
            throw BackupError.verificationFailed("Failed to decode commit block: \(error.localizedDescription)")
        }

        guard let commitBlock = decodedRoot as? [String: Any] else {
            throw BackupError.verificationFailed("Root commit block is not a DAG-CBOR map.")
        }

        let commitRev: String?
        if let signingKey {
            do {
                let verifiedCommit = try RepoVerifier.verifyPublicV3Commit(
                    commitBlock,
                    expectedDID: expectedDID,
                    signingKey: signingKey.signingKey
                )
                commitRev = verifiedCommit.rev
            } catch {
                throw BackupError.verificationFailed(error.localizedDescription)
            }
        } else {
            guard let commitDID = commitBlock["did"] as? String else {
                throw BackupError.verificationFailed("Root commit block is missing its 'did' field.")
            }
            guard commitDID == expectedDID else {
                throw BackupError.verificationFailed(
                    "Commit DID '\(commitDID)' does not match expected DID '\(expectedDID)'."
                )
            }
            guard let version = RepoVerifier.extractExactInteger(commitBlock["version"]), version == 3 else {
                throw BackupError.verificationFailed("Root commit block must have integer version == 3.")
            }
            guard commitBlock["data"] is CID else {
                throw BackupError.verificationFailed("Root commit block is missing its 'data' MST root CID.")
            }
            commitRev = commitBlock["rev"] as? String
        }

        return (reader, commitCID, commitRev)
    }

    private static func parseAndVerifyPublicCAR(
        data: Data,
        expectedDID: String,
        signingKey: RepoVerifier.ResolvedAtprotoSigningKey?
    ) throws -> VerifiedCARSnapshot {
        let (reader, commitCID, commitRev) = try validatePublicCARCommit(
            data: data,
            expectedDID: expectedDID,
            signingKey: signingKey
        )

        let traverser = MSTTraverser(reader: reader)
        var records: [BackupRecordEntry] = []

        do {
            try traverser.walkRepository(commitCID: commitCID) { path, recordCID in
                try Task.checkCancellation()
                let parts = path.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else {
                    throw BackupError.verificationFailed("Invalid MST record path '\(path)'.")
                }
                let collection = String(parts[0])
                let rkey = String(parts[1])
                let rawBlock = try reader.rawBlockData(for: recordCID.bytes)
                let prettyJSON = try formatRecordBlockAsPrettyJSON(
                    rawCBOR: rawBlock,
                    fallbackDecode: { try reader.decodeBlock(for: recordCID.bytes) }
                )
                records.append(BackupRecordEntry(
                    collection: collection,
                    rkey: rkey,
                    cid: recordCID.string,
                    prettyJSON: prettyJSON
                ))
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let backupError as BackupError {
            throw backupError
        } catch {
            throw BackupError.verificationFailed("MST traversal failed: \(error.localizedDescription)")
        }

        records.sort { ($0.collection, $0.rkey) < ($1.collection, $1.rkey) }
        let blockCount = reader.rawBlockIndex.count
        let revNote = commitRev.map { ", rev \($0)" } ?? ""

        if let signingKey {
            let keyPrefix = String(signingKey.publicKeyMultibase.prefix(16))
            let summary = "Cryptographically verified CAR v1 (commit \(commitCID.string)\(revNote), \(records.count) records, \(blockCount) CID-verified blocks, #atproto key \(keyPrefix)…)"
            return VerifiedCARSnapshot(
                commitRev: commitRev,
                commitCID: commitCID.string,
                records: records,
                verificationSummary: summary,
                verificationTier: .cryptographicallyVerified,
                verifiedSigningKeyMultibase: signingKey.publicKeyMultibase
            )
        } else {
            let summary = "Structurally verified CAR v1 offline (commit \(commitCID.string)\(revNote), \(records.count) records, \(blockCount) CID-verified blocks; commit signature not verified online)"
            return VerifiedCARSnapshot(
                commitRev: commitRev,
                commitCID: commitCID.string,
                records: records,
                verificationSummary: summary,
                verificationTier: .structurallyVerifiedOffline,
                verifiedSigningKeyMultibase: nil
            )
        }
    }

    private static func parseAndVerifyPublicCARMetadata(
        data: Data,
        expectedDID: String,
        signingKey: RepoVerifier.ResolvedAtprotoSigningKey?
    ) throws -> VerifiedArchiveMetadata {
        try Task.checkCancellation()
        let (reader, commitCID, commitRev) = try validatePublicCARCommit(
            data: data,
            expectedDID: expectedDID,
            signingKey: signingKey
        )

        let traverser = MSTTraverser(reader: reader)
        var recordCount = 0
        var collectionCounts: [String: Int] = [:]

        do {
            try traverser.walkRepository(commitCID: commitCID) { path, recordCID in
                try Task.checkCancellation()
                let parts = path.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else {
                    throw BackupError.verificationFailed("Invalid MST record path '\(path)'.")
                }
                let collection = String(parts[0])
                _ = try reader.rawBlockData(for: recordCID.bytes)
                recordCount += 1
                collectionCounts[collection, default: 0] += 1
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let backupError as BackupError {
            throw backupError
        } catch {
            throw BackupError.verificationFailed("MST traversal failed: \(error.localizedDescription)")
        }

        let blockCount = reader.rawBlockIndex.count
        let revNote = commitRev.map { ", rev \($0)" } ?? ""

        if let signingKey {
            let keyPrefix = String(signingKey.publicKeyMultibase.prefix(16))
            let summary = "Cryptographically verified CAR v1 (commit \(commitCID.string)\(revNote), \(recordCount) records, \(blockCount) CID-verified blocks, #atproto key \(keyPrefix)…)"
            return VerifiedArchiveMetadata(
                commitRev: commitRev,
                commitCID: commitCID.string,
                recordCount: recordCount,
                collectionCounts: collectionCounts,
                verificationSummary: summary,
                verificationTier: .cryptographicallyVerified,
                verifiedSigningKeyMultibase: signingKey.publicKeyMultibase
            )
        } else {
            let summary = "Structurally verified CAR v1 offline (commit \(commitCID.string)\(revNote), \(recordCount) records, \(blockCount) CID-verified blocks; commit signature not verified online)"
            return VerifiedArchiveMetadata(
                commitRev: commitRev,
                commitCID: commitCID.string,
                recordCount: recordCount,
                collectionCounts: collectionCounts,
                verificationSummary: summary,
                verificationTier: .structurallyVerifiedOffline,
                verifiedSigningKeyMultibase: nil
            )
        }
    }

    /// Verifies a Space STAR archive using `SpaceSTAR.verify(archive:space:repo:)` and extracts all records.
    public static func verifySpaceSTAR(
        data: Data,
        space: SpaceRef,
        repoDID: String
    ) throws -> VerifiedCARSnapshot {
        let verified: VerifiedSpaceRepository
        do {
            verified = try SpaceSTAR.verify(archive: data, space: space, repo: repoDID)
        } catch {
            throw BackupError.verificationFailed("Space STAR verification failed: \(error.localizedDescription)")
        }

        var records: [BackupRecordEntry] = []
        records.reserveCapacity(verified.records.count)

        for record in verified.records {
            try Task.checkCancellation()
            let parts = record.path.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else {
                throw BackupError.verificationFailed("Invalid Space record path '\(record.path)'.")
            }
            let collection = String(parts[0])
            let rkey = String(parts[1])
            let prettyJSON: String
            if let container = try? ATProtocolUnknown.decodedFromDAGCBOR(record.bytes) {
                prettyJSON = RecordListModel.formatPrettyJSON(from: container)
            } else if let container = try? CARRepository.decodeRecordCBOR(record.bytes) {
                prettyJSON = RecordListModel.formatPrettyJSON(from: container)
            } else {
                throw BackupError.verificationFailed("Failed to decode Space record '\(record.path)' from DAG-CBOR.")
            }

            records.append(BackupRecordEntry(
                collection: collection,
                rkey: rkey,
                cid: record.cid.string,
                prettyJSON: prettyJSON
            ))
        }

        records.sort { ($0.collection, $0.rkey) < ($1.collection, $1.rkey) }
        let digestPrefix = verified.data.prefix(8).map { String(format: "%02x", $0) }.joined()
        let summary = "Verified Space STAR archive (rev \(verified.revision), \(records.count) records, set digest \(digestPrefix)…)"
        return VerifiedCARSnapshot(
            commitRev: verified.revision,
            commitCID: nil,
            records: records,
            verificationSummary: summary
        )
    }

    /// Lightweight verification of a Space STAR archive using `SpaceSTAR.verify(archive:space:repo:)`
    /// without decoding or formatting record payloads to pretty-printed JSON.
    public static func verifySpaceSTARMetadata(
        data: Data,
        space: SpaceRef,
        repoDID: String
    ) throws -> VerifiedArchiveMetadata {
        try Task.checkCancellation()
        let verified: VerifiedSpaceRepository
        do {
            verified = try SpaceSTAR.verify(archive: data, space: space, repo: repoDID)
        } catch {
            throw BackupError.verificationFailed("Space STAR verification failed: \(error.localizedDescription)")
        }

        var recordCount = 0
        var collectionCounts: [String: Int] = [:]

        for record in verified.records {
            try Task.checkCancellation()
            let parts = record.path.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else {
                throw BackupError.verificationFailed("Invalid Space record path '\(record.path)'.")
            }
            let collection = String(parts[0])
            recordCount += 1
            collectionCounts[collection, default: 0] += 1
        }

        let digestPrefix = verified.data.prefix(8).map { String(format: "%02x", $0) }.joined()
        let summary = "Verified Space STAR archive (rev \(verified.revision), \(recordCount) records, set digest \(digestPrefix)…)"
        return VerifiedArchiveMetadata(
            commitRev: verified.revision,
            commitCID: nil,
            recordCount: recordCount,
            collectionCounts: collectionCounts,
            verificationSummary: summary
        )
    }

    // MARK: - Backup Creation

    /// Creates a verified `.atprotodrivebackup` package for a public repository using anonymous `com.atproto.sync.getRepo`.
    /// Streams the CAR download directly to a temporary staging file on disk and moves it into the published package.
    public func createPublicBackup(
        did: String,
        handle: String? = nil,
        pdsURL: URL,
        rootDirectory: URL,
        progressHandler: Operations.ProgressHandler? = nil
    ) async throws -> BackupPackageSummary {
        let trimmedDID = did.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (try? DID(didString: trimmedDID)) != nil else {
            throw BackupError.invalidIdentifier(did)
        }

        let fm = FileManager.default
        do {
            try fm.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        } catch {
            throw BackupError.stagingFailed("Unable to create backups directory: \(error.localizedDescription)")
        }

        let stagedDownloadURL = rootDirectory.appendingPathComponent(
            ".download-\(UUID().uuidString).car.tmp",
            isDirectory: false
        )
        var stagedFileToCleanup: URL?
        defer {
            if let stagedFileToCleanup {
                try? fm.removeItem(at: stagedFileToCleanup)
            }
        }

        progressHandler?(0, nil)
        let downloaded = try await operations.downloadPublicRepoCAR(
            pdsURL,
            trimmedDID,
            stagedDownloadURL,
            progressHandler
        )
        stagedFileToCleanup = downloaded.fileURL
        try Task.checkCancellation()

        let resolvedSigningKey: RepoVerifier.ResolvedAtprotoSigningKey
        do {
            resolvedSigningKey = try await operations.resolveAtprotoSigningKey(trimmedDID)
        } catch is CancellationError {
            throw CancellationError()
        } catch let backupError as BackupError {
            throw backupError
        } catch {
            throw BackupError.verificationFailed(
                "Failed to resolve #atproto signing key for \(trimmedDID): \(error.localizedDescription)"
            )
        }
        try Task.checkCancellation()

        let snapshot: VerifiedCARSnapshot = try {
            let mappedCARData = try Self.mapBoundedRegularFile(
                downloaded.fileURL,
                maximumBytes: fileLimits.maximumArchiveBytes,
                label: BackupManifest.defaultCARFilename
            )
            return try operations.verifySignedPublicCAR(mappedCARData, trimmedDID, resolvedSigningKey)
        }()
        guard snapshot.verificationTier == .cryptographicallyVerified else {
            throw BackupError.verificationFailed("Public backup requires cryptographic ATProto v3 commit signature verification.")
        }
        try Task.checkCancellation()

        let normalizedHandle = handle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanHandle = (normalizedHandle?.isEmpty == false) ? normalizedHandle : nil

        let summary = try writePackageAtomically(
            stagedCARFileURL: downloaded.fileURL,
            carByteCount: downloaded.byteCount,
            carSHA256: downloaded.sha256Hex,
            snapshot: snapshot,
            accessClassification: .publicRepository(did: trimmedDID),
            did: trimmedDID,
            handle: cleanHandle,
            pdsURL: pdsURL,
            spaceURI: nil,
            sanitizedBaseName: Self.sanitizeFilenameComponent(cleanHandle ?? trimmedDID),
            rootDirectory: rootDirectory
        )
        stagedFileToCleanup = nil
        progressHandler?(downloaded.byteCount, downloaded.byteCount)
        return summary
    }

    /// Creates a verified `.atprotodrivebackup` package for a Space writer repository.
    /// Uses `account.client.com.atproto.space.getRepo` for the account's own repository and
    /// MAC-verified `account.credentials.get(url:space:)` for foreign writer repositories.
    /// NEVER falls back to `com.atproto.sync.getRepo`.
    public func createSpaceBackup(
        space: SpaceItem,
        repo: RepoEntry,
        account: AccountStore.Account,
        rootDirectory: URL,
        progressHandler: Operations.ProgressHandler? = nil
    ) async throws -> BackupPackageSummary {
        let ops = operations
        let fallbackPDS = await account.client.baseURL
        return try await createSpaceBackup(
            space: space,
            repo: repo,
            accountDID: account.id,
            fallbackOwnPDSURL: fallbackPDS,
            rootDirectory: rootDirectory,
            clientGetRepo: { spaceRef, repoDID in
                try await ops.fetchOwnSpaceRepo(account, spaceRef, repoDID)
            },
            resolveDIDToPDS: { writerDID in
                try await ops.resolveSpaceWriterPDS(account, writerDID)
            },
            credentialGet: { url, spaceRef in
                try await ops.fetchForeignSpaceRepo(account, url, spaceRef)
            },
            progressHandler: progressHandler
        )
    }

    /// Pure injectable pipeline for Space repository backups (100% offline unit-testable).
    /// NEVER falls back to public sync endpoints.
    public func createSpaceBackup(
        space: SpaceItem,
        repo: RepoEntry,
        accountDID: String,
        fallbackOwnPDSURL: URL? = nil,
        rootDirectory: URL,
        clientGetRepo: @escaping @Sendable (_ space: SpaceRef, _ repoDID: DID) async throws -> (responseCode: Int, data: Data?),
        resolveDIDToPDS: @escaping @Sendable (_ did: String) async throws -> URL,
        credentialGet: @escaping @Sendable (_ url: URL, _ space: SpaceRef) async throws -> (responseCode: Int, data: Data),
        progressHandler: Operations.ProgressHandler? = nil
    ) async throws -> BackupPackageSummary {
        let trimmedRepoDID = repo.did.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedRepoDID: DID
        do {
            parsedRepoDID = try DID(didString: trimmedRepoDID)
        } catch {
            throw BackupError.invalidIdentifier(repo.did)
        }

        progressHandler?(0, nil)
        let isOwnRepo = (trimmedRepoDID == accountDID)
        let archiveData: Data
        let writerPDSURL: URL

        if isOwnRepo {
            let (responseCode, maybeData) = try await clientGetRepo(space.ref, parsedRepoDID)
            guard (200 ... 299).contains(responseCode) else {
                let message = maybeData.flatMap { ATProtoErrorParser.parseGeneric(data: $0, statusCode: responseCode)?.errorDescription }
                throw BackupError.httpError(
                    endpoint: "com.atproto.space.getRepo",
                    statusCode: responseCode,
                    message: message
                )
            }
            guard let data = maybeData, !data.isEmpty else {
                throw BackupError.emptyResponse(endpoint: "com.atproto.space.getRepo")
            }
            archiveData = data
            if let resolved = try? await resolveDIDToPDS(trimmedRepoDID) {
                writerPDSURL = resolved
            } else if let fallbackOwnPDSURL {
                writerPDSURL = fallbackOwnPDSURL
            } else {
                writerPDSURL = ATProtoClient.defaultBaseURL
            }
        } else {
            let pdsHost = try await resolveDIDToPDS(trimmedRepoDID)
            guard let requestURL = SpaceDetailModel.makeGetRepoURL(
                pdsHost: pdsHost,
                space: space.ref,
                repoDID: trimmedRepoDID
            ) else {
                throw BackupError.invalidIdentifier(trimmedRepoDID)
            }
            let (responseCode, data) = try await credentialGet(requestURL, space.ref)
            guard (200 ... 299).contains(responseCode) else {
                let message = ATProtoErrorParser.parseGeneric(data: data, statusCode: responseCode)?.errorDescription
                    ?? String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                throw BackupError.httpError(
                    endpoint: "com.atproto.space.getRepo",
                    statusCode: responseCode,
                    message: message
                )
            }
            guard !data.isEmpty else {
                throw BackupError.emptyResponse(endpoint: "com.atproto.space.getRepo")
            }
            archiveData = data
            writerPDSURL = pdsHost
        }

        try Task.checkCancellation()
        progressHandler?(Int64(archiveData.count), Int64(archiveData.count))

        let snapshot = try operations.verifySpaceArchive(archiveData, space.ref, trimmedRepoDID)
        try Task.checkCancellation()

        let spaceURI = space.ref.uriString()
        let baseName = Self.sanitizeFilenameComponent("space-\(space.skey)-\(trimmedRepoDID)")

        return try writePackageAtomically(
            carData: archiveData,
            snapshot: snapshot,
            accessClassification: .permissionedSpace(spaceURI: spaceURI, writerDID: trimmedRepoDID),
            did: trimmedRepoDID,
            handle: nil,
            pdsURL: writerPDSURL,
            spaceURI: spaceURI,
            sanitizedBaseName: baseName,
            rootDirectory: rootDirectory
        )
    }

    // MARK: - Atomic Package Publishing

    func writePackageAtomically(
        carData: Data,
        snapshot: VerifiedCARSnapshot,
        accessClassification: AccessClassification,
        did: String,
        handle: String?,
        pdsURL: URL,
        spaceURI: String?,
        sanitizedBaseName: String,
        rootDirectory: URL
    ) throws -> BackupPackageSummary {
        let fm = FileManager.default
        let isPrivate = accessClassification.requiresPrivateStorage
        do {
            if isPrivate {
                try PrivateFileStorage.createPrivateDirectory(at: rootDirectory, withIntermediateDirectories: true)
            } else {
                try fm.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
            }
        } catch {
            throw BackupError.stagingFailed("Unable to create backups directory: \(error.localizedDescription)")
        }

        let backupID = UUID()
        let createdAt = Date()
        let stagingURL = rootDirectory.appendingPathComponent(
            ".staging-\(backupID.uuidString)",
            isDirectory: true
        )

        do {
            if isPrivate {
                try PrivateFileStorage.createPrivateDirectory(at: stagingURL, withIntermediateDirectories: false)
            } else {
                try fm.createDirectory(at: stagingURL, withIntermediateDirectories: false)
            }
        } catch {
            throw BackupError.stagingFailed("Unable to create staging directory: \(error.localizedDescription)")
        }

        do {
            let carFilename = BackupManifest.defaultCARFilename
            let carURL = stagingURL.appendingPathComponent(carFilename, isDirectory: false)
            if isPrivate {
                try PrivateFileStorage.writePrivateFile(carData, to: carURL, hardenDirectory: false)
            } else {
                try carData.write(to: carURL, options: .atomic)
            }

            let carSHA256 = BackupCoding.sha256Hex(of: carData)
            let encoder = BackupCoding.makeEncoder()

            let recordsIndexData = try encoder.encode(snapshot.records)
            let recordsIndexURL = stagingURL.appendingPathComponent(
                BackupManifest.recordsIndexFilename,
                isDirectory: false
            )
            if isPrivate {
                try PrivateFileStorage.writePrivateFile(recordsIndexData, to: recordsIndexURL, hardenDirectory: false)
            } else {
                try recordsIndexData.write(to: recordsIndexURL, options: .atomic)
            }

            let collectionCounts = Dictionary(grouping: snapshot.records, by: \.collection)
                .mapValues(\.count)

            let isCryptographicallyVerified = snapshot.verificationTier == .cryptographicallyVerified
            let manifest = BackupManifest(
                schemaVersion: BackupManifest.currentSchemaVersion,
                backupID: backupID,
                createdAt: createdAt,
                accessClassification: accessClassification,
                did: did,
                handle: handle,
                pdsURL: pdsURL,
                spaceURI: spaceURI,
                commitRev: snapshot.commitRev,
                commitCID: snapshot.commitCID,
                carFilename: carFilename,
                carSHA256: carSHA256,
                carByteCount: Int64(carData.count),
                recordCount: snapshot.records.count,
                collectionCounts: collectionCounts,
                verified: isCryptographicallyVerified,
                verificationSummary: snapshot.verificationSummary,
                verificationTier: snapshot.verificationTier,
                verifiedSigningKeyMultibase: snapshot.verifiedSigningKeyMultibase
            )

            let manifestData = try encoder.encode(manifest)
            let manifestURL = stagingURL.appendingPathComponent(
                BackupManifest.manifestFilename,
                isDirectory: false
            )
            if isPrivate {
                try PrivateFileStorage.writePrivateFile(manifestData, to: manifestURL, hardenDirectory: false)
            } else {
                try manifestData.write(to: manifestURL, options: .atomic)
            }

            let timestamp = Self.formatPackageTimestamp(createdAt)
            var candidateName = "\(sanitizedBaseName)-\(timestamp).\(BackupManifest.packageExtension)"
            var finalURL = rootDirectory.appendingPathComponent(candidateName, isDirectory: true)
            if fm.fileExists(atPath: finalURL.path) {
                let shortID = String(backupID.uuidString.prefix(8)).lowercased()
                candidateName = "\(sanitizedBaseName)-\(timestamp)-\(shortID).\(BackupManifest.packageExtension)"
                finalURL = rootDirectory.appendingPathComponent(candidateName, isDirectory: true)
            }

            do {
                try fm.moveItem(at: stagingURL, to: finalURL)
            } catch {
                throw BackupError.moveFailed(error.localizedDescription)
            }

            return BackupPackageSummary(id: manifest.backupID, packageURL: finalURL, manifest: manifest)
        } catch {
            // Remove ONLY the unpublished private staging directory on failure.
            try? fm.removeItem(at: stagingURL)
            throw error
        }
    }

    /// Publishes a `.atprotodrivebackup` package atomically by moving an already-staged CAR file
    /// into the staging package directory instead of holding the full archive in RAM and rewriting it.
    func writePackageAtomically(
        stagedCARFileURL: URL,
        carByteCount: Int64,
        carSHA256: String,
        snapshot: VerifiedCARSnapshot,
        accessClassification: AccessClassification,
        did: String,
        handle: String?,
        pdsURL: URL,
        spaceURI: String?,
        sanitizedBaseName: String,
        rootDirectory: URL
    ) throws -> BackupPackageSummary {
        let fm = FileManager.default
        let isPrivate = accessClassification.requiresPrivateStorage
        do {
            if isPrivate {
                try PrivateFileStorage.createPrivateDirectory(at: rootDirectory, withIntermediateDirectories: true)
            } else {
                try fm.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
            }
        } catch {
            throw BackupError.stagingFailed("Unable to create backups directory: \(error.localizedDescription)")
        }

        let backupID = UUID()
        let createdAt = Date()
        let stagingURL = rootDirectory.appendingPathComponent(
            ".staging-\(backupID.uuidString)",
            isDirectory: true
        )

        do {
            if isPrivate {
                try PrivateFileStorage.createPrivateDirectory(at: stagingURL, withIntermediateDirectories: false)
            } else {
                try fm.createDirectory(at: stagingURL, withIntermediateDirectories: false)
            }
        } catch {
            throw BackupError.stagingFailed("Unable to create staging directory: \(error.localizedDescription)")
        }

        do {
            let carFilename = BackupManifest.defaultCARFilename
            let carURL = stagingURL.appendingPathComponent(carFilename, isDirectory: false)
            try fm.moveItem(at: stagedCARFileURL, to: carURL)
            if isPrivate {
                try fm.setAttributes([.posixPermissions: PrivateFileStorage.filePermissions], ofItemAtPath: carURL.path)
                try PrivateFileStorage.excludeFromBackup(carURL)
            }

            let encoder = BackupCoding.makeEncoder()

            let recordsIndexData = try encoder.encode(snapshot.records)
            let recordsIndexURL = stagingURL.appendingPathComponent(
                BackupManifest.recordsIndexFilename,
                isDirectory: false
            )
            if isPrivate {
                try PrivateFileStorage.writePrivateFile(recordsIndexData, to: recordsIndexURL, hardenDirectory: false)
            } else {
                try recordsIndexData.write(to: recordsIndexURL, options: .atomic)
            }

            let collectionCounts = Dictionary(grouping: snapshot.records, by: \.collection)
                .mapValues(\.count)

            let isCryptographicallyVerified = snapshot.verificationTier == .cryptographicallyVerified
            let manifest = BackupManifest(
                schemaVersion: BackupManifest.currentSchemaVersion,
                backupID: backupID,
                createdAt: createdAt,
                accessClassification: accessClassification,
                did: did,
                handle: handle,
                pdsURL: pdsURL,
                spaceURI: spaceURI,
                commitRev: snapshot.commitRev,
                commitCID: snapshot.commitCID,
                carFilename: carFilename,
                carSHA256: carSHA256,
                carByteCount: carByteCount,
                recordCount: snapshot.records.count,
                collectionCounts: collectionCounts,
                verified: isCryptographicallyVerified,
                verificationSummary: snapshot.verificationSummary,
                verificationTier: snapshot.verificationTier,
                verifiedSigningKeyMultibase: snapshot.verifiedSigningKeyMultibase
            )

            let manifestData = try encoder.encode(manifest)
            let manifestURL = stagingURL.appendingPathComponent(
                BackupManifest.manifestFilename,
                isDirectory: false
            )
            if isPrivate {
                try PrivateFileStorage.writePrivateFile(manifestData, to: manifestURL, hardenDirectory: false)
            } else {
                try manifestData.write(to: manifestURL, options: .atomic)
            }

            let timestamp = Self.formatPackageTimestamp(createdAt)
            var candidateName = "\(sanitizedBaseName)-\(timestamp).\(BackupManifest.packageExtension)"
            var finalURL = rootDirectory.appendingPathComponent(candidateName, isDirectory: true)
            if fm.fileExists(atPath: finalURL.path) {
                let shortID = String(backupID.uuidString.prefix(8)).lowercased()
                candidateName = "\(sanitizedBaseName)-\(timestamp)-\(shortID).\(BackupManifest.packageExtension)"
                finalURL = rootDirectory.appendingPathComponent(candidateName, isDirectory: true)
            }

            do {
                try fm.moveItem(at: stagingURL, to: finalURL)
            } catch {
                throw BackupError.moveFailed(error.localizedDescription)
            }

            return BackupPackageSummary(id: manifest.backupID, packageURL: finalURL, manifest: manifest)
        } catch {
            // Remove ONLY the unpublished staging directory on failure.
            try? fm.removeItem(at: stagingURL)
            throw error
        }
    }

    // MARK: - Hardened O_NOFOLLOW Bounded Local File I/O

    static func isValidArchiveFilename(_ filename: String) -> Bool {
        guard !filename.isEmpty,
              filename != ".",
              filename != "..",
              !filename.contains("/"),
              !filename.contains("\\"),
              !filename.contains(".."),
              filename != BackupManifest.manifestFilename,
              filename != BackupManifest.recordsIndexFilename
        else {
            return false
        }
        return true
    }

    static func validateRealDirectory(_ url: URL) throws {
        guard url.isFileURL else {
            throw BackupError.invalidPackageLayout("Backup package path must be a local file URL.")
        }
        let descriptor = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else {
            let err = errno
            if err == ENOENT {
                throw BackupError.packageNotFound(url.path)
            }
            if err == ELOOP {
                throw BackupError.invalidPackageLayout("Backup package directory must not be a symbolic link.")
            }
            if err == ENOTDIR {
                throw BackupError.invalidPackageLayout("Backup package path is not a directory.")
            }
            throw BackupError.invalidPackageLayout("Unable to open backup package directory (errno \(err)).")
        }
        defer { close(descriptor) }

        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            throw BackupError.invalidPackageLayout("Backup package path is not a regular directory.")
        }
    }

    static func openRegularFile(_ url: URL, label: String? = nil) throws -> FileHandle {
        let name = label ?? url.lastPathComponent
        guard url.isFileURL else {
            throw BackupError.invalidPackageLayout("File '\(name)' must be a local file URL.")
        }
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else {
            let err = errno
            if err == ENOENT {
                throw BackupError.invalidPackageLayout("Missing \(name).")
            }
            if err == ELOOP {
                throw BackupError.invalidPackageLayout("Refusing symbolic link for '\(name)'.")
            }
            throw BackupError.invalidPackageLayout("Unable to open '\(name)' (errno \(err)).")
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            close(descriptor)
            throw BackupError.invalidPackageLayout("'\(name)' must be a regular file.")
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    static func readBoundedRegularFile(_ url: URL, maximumBytes: Int, label: String? = nil) throws -> Data {
        let name = label ?? url.lastPathComponent
        guard maximumBytes >= 0 else {
            throw BackupError.archiveTooLarge(maxBytes: 0)
        }
        let handle = try openRegularFile(url, label: name)
        defer { try? handle.close() }

        var info = stat()
        if fstat(handle.fileDescriptor, &info) == 0, info.st_size > Int64(maximumBytes) {
            throw BackupError.archiveTooLarge(maxBytes: maximumBytes)
        }

        var buffer = Data()
        let chunkSize = 1_048_576
        while true {
            let remainingAllowance = (maximumBytes + 1) - buffer.count
            guard remainingAllowance > 0 else {
                throw BackupError.archiveTooLarge(maxBytes: maximumBytes)
            }
            let chunk = try handle.read(upToCount: min(chunkSize, remainingAllowance)) ?? Data()
            if chunk.isEmpty {
                break
            }
            buffer.append(chunk)
            if buffer.count > maximumBytes {
                throw BackupError.archiveTooLarge(maxBytes: maximumBytes)
            }
        }
        return buffer
    }

    /// Writes `data` to a new staging file using `O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW` with mode `0o600`.
    static func writeStagedDownloadFile(_ data: Data, to destinationURL: URL) throws {
        guard destinationURL.isFileURL else {
            throw BackupError.stagingFailed("Staging download path must be a local file URL.")
        }
        let fd = open(destinationURL.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw BackupError.stagingFailed("Unable to create staged download file (errno \(errno)).")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            if !data.isEmpty {
                try handle.write(contentsOf: data)
            }
            try handle.close()
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: destinationURL)
            throw BackupError.stagingFailed("Unable to write staged download file: \(error.localizedDescription)")
        }
    }

    /// Reads up to `maximumBytes` from the beginning of a regular file without failing if the file is larger.
    static func readBoundedRegularFilePrefix(_ url: URL, maximumBytes: Int, label: String? = nil) throws -> Data {
        guard maximumBytes > 0 else { return Data() }
        let handle = try openRegularFile(url, label: label)
        defer { try? handle.close() }
        return try handle.read(upToCount: maximumBytes) ?? Data()
    }

    /// Streams a regular file via `O_NOFOLLOW` in bounded chunks to compute its exact byte count and SHA-256 digest
    /// without loading the entire file into RAM, yielding cooperatively and checking cancellation per chunk.
    static func hashBoundedRegularFile(
        _ url: URL,
        maximumBytes: Int,
        chunkSize: Int = 1_048_576,
        label: String? = nil
    ) async throws -> StreamedFileDigest {
        try Task.checkCancellation()
        let name = label ?? url.lastPathComponent
        guard maximumBytes >= 0 else {
            throw BackupError.archiveTooLarge(maxBytes: 0)
        }
        let handle = try openRegularFile(url, label: name)
        defer { try? handle.close() }

        var info = stat()
        if fstat(handle.fileDescriptor, &info) == 0, info.st_size > Int64(maximumBytes) {
            throw BackupError.archiveTooLarge(maxBytes: maximumBytes)
        }

        let effectiveChunkSize = max(1, chunkSize)
        var hasher = SHA256()
        var totalBytes: Int64 = 0
        while true {
            try Task.checkCancellation()
            let remainingAllowance = Int64(maximumBytes) + 1 - totalBytes
            guard remainingAllowance > 0 else {
                throw BackupError.archiveTooLarge(maxBytes: maximumBytes)
            }
            let readCount = Int(min(Int64(effectiveChunkSize), remainingAllowance))
            let chunk = try handle.read(upToCount: readCount) ?? Data()
            if chunk.isEmpty {
                break
            }
            totalBytes += Int64(chunk.count)
            if totalBytes > Int64(maximumBytes) {
                throw BackupError.archiveTooLarge(maxBytes: maximumBytes)
            }
            hasher.update(data: chunk)
            await Task.yield()
        }

        try Task.checkCancellation()
        let digest = hasher.finalize()
        let sha256Hex = digest.map { String(format: "%02x", $0) }.joined()
        return StreamedFileDigest(byteCount: totalBytes, sha256Hex: sha256Hex)
    }

    /// Memory-maps an `O_NOFOLLOW`-validated regular file read-only (`MAP_PRIVATE`) without buffering a heap copy,
    /// falling back to `readBoundedRegularFile` if `mmap` is unavailable for the file.
    static func mapBoundedRegularFile(_ url: URL, maximumBytes: Int, label: String? = nil) throws -> Data {
        let name = label ?? url.lastPathComponent
        guard maximumBytes >= 0 else {
            throw BackupError.archiveTooLarge(maxBytes: 0)
        }
        let handle = try openRegularFile(url, label: name)
        defer { try? handle.close() }

        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0 else {
            throw BackupError.invalidPackageLayout("Unable to stat '\(name)' (errno \(errno)).")
        }
        if info.st_size > Int64(maximumBytes) {
            throw BackupError.archiveTooLarge(maxBytes: maximumBytes)
        }
        if info.st_size == 0 {
            return Data()
        }
        guard info.st_size > 0, let fileSize = Int(exactly: info.st_size) else {
            throw BackupError.archiveTooLarge(maxBytes: maximumBytes)
        }

        let mapped = mmap(nil, fileSize, PROT_READ, MAP_PRIVATE, handle.fileDescriptor, 0)
        if let pointer = mapped, pointer != MAP_FAILED {
            return Data(bytesNoCopy: pointer, count: fileSize, deallocator: .custom { ptr, length in
                _ = munmap(ptr, length)
            })
        }
        return try readBoundedRegularFile(url, maximumBytes: maximumBytes, label: name)
    }

    static func copyBoundedRegularFile(
        from sourceURL: URL,
        to destinationURL: URL,
        maximumBytes: Int,
        label: String? = nil
    ) throws {
        let name = label ?? sourceURL.lastPathComponent
        guard maximumBytes >= 0 else {
            throw BackupError.archiveTooLarge(maxBytes: 0)
        }
        let sourceHandle = try openRegularFile(sourceURL, label: name)
        defer { try? sourceHandle.close() }

        var info = stat()
        if fstat(sourceHandle.fileDescriptor, &info) == 0, info.st_size > Int64(maximumBytes) {
            throw BackupError.archiveTooLarge(maxBytes: maximumBytes)
        }

        let destFD = open(destinationURL.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard destFD >= 0 else {
            throw BackupError.exportFailed("Unable to create destination file '\(name)' (errno \(errno)).")
        }
        let destHandle = FileHandle(fileDescriptor: destFD, closeOnDealloc: true)
        defer { try? destHandle.close() }

        var totalCopied = 0
        let chunkSize = 1_048_576
        while true {
            let remainingAllowance = (maximumBytes + 1) - totalCopied
            guard remainingAllowance > 0 else {
                throw BackupError.archiveTooLarge(maxBytes: maximumBytes)
            }
            let chunk = try sourceHandle.read(upToCount: min(chunkSize, remainingAllowance)) ?? Data()
            if chunk.isEmpty {
                break
            }
            totalCopied += chunk.count
            if totalCopied > maximumBytes {
                throw BackupError.archiveTooLarge(maxBytes: maximumBytes)
            }
            try destHandle.write(contentsOf: chunk)
        }
    }

    // MARK: - Package Discovery, Verification, Offline Reading, Trash & Export

    public func listPackages(in rootDirectory: URL) throws -> [BackupPackageSummary] {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: rootDirectory.path, isDirectory: &isDir), isDir.boolValue else {
            return []
        }

        let contents = try fm.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        )

        let decoder = BackupCoding.makeDecoder()
        var summaries: [BackupPackageSummary] = []

        for url in contents where url.pathExtension == BackupManifest.packageExtension {
            guard (try? Self.validateRealDirectory(url)) != nil else {
                continue
            }
            let manifestURL = url.appendingPathComponent(BackupManifest.manifestFilename, isDirectory: false)
            guard let data = try? Self.readBoundedRegularFile(
                    manifestURL,
                    maximumBytes: fileLimits.maximumManifestBytes,
                    label: BackupManifest.manifestFilename
                  ),
                  let manifest = try? decoder.decode(BackupManifest.self, from: data)
            else {
                continue
            }
            summaries.append(BackupPackageSummary(id: manifest.backupID, packageURL: url, manifest: manifest))
        }

        summaries.sort { lhs, rhs in
            if lhs.manifest.createdAt != rhs.manifest.createdAt {
                return lhs.manifest.createdAt > rhs.manifest.createdAt
            }
            return lhs.packageURL.lastPathComponent > rhs.packageURL.lastPathComponent
        }
        return summaries
    }

    public func loadManifest(at packageURL: URL) throws -> BackupManifest {
        try Self.validateRealDirectory(packageURL)
        let manifestURL = packageURL.appendingPathComponent(BackupManifest.manifestFilename, isDirectory: false)
        let data = try Self.readBoundedRegularFile(
            manifestURL,
            maximumBytes: fileLimits.maximumManifestBytes,
            label: BackupManifest.manifestFilename
        )
        return try BackupCoding.makeDecoder().decode(BackupManifest.self, from: data)
    }

    /// Reads offline records from `records-index.json` without any network access.
    public func loadRecords(at packageURL: URL) throws -> [BackupRecordEntry] {
        try Self.validateRealDirectory(packageURL)
        let indexURL = packageURL.appendingPathComponent(BackupManifest.recordsIndexFilename, isDirectory: false)
        let data = try Self.readBoundedRegularFile(
            indexURL,
            maximumBytes: fileLimits.maximumRecordsIndexBytes,
            label: BackupManifest.recordsIndexFilename
        )
        return try BackupCoding.makeDecoder().decode([BackupRecordEntry].self, from: data)
    }

    private struct IndexValidationEntry: Decodable {
        let collection: String

        enum CodingKeys: String, CodingKey {
            case collection
            case rkey
            case cid
            case prettyJSON
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.collection = try container.decode(String.self, forKey: .collection)
            _ = try container.decode(String.self, forKey: .rkey)
            _ = try container.decode(String.self, forKey: .cid)
            _ = try container.decode(String.self, forKey: .prettyJSON)
        }
    }

    private func validateRecordsIndex(
        at packageURL: URL
    ) async throws -> (recordCount: Int, collectionCounts: [String: Int]) {
        try Task.checkCancellation()
        try Self.validateRealDirectory(packageURL)
        let indexURL = packageURL.appendingPathComponent(BackupManifest.recordsIndexFilename, isDirectory: false)
        let data = try Self.mapBoundedRegularFile(
            indexURL,
            maximumBytes: fileLimits.maximumRecordsIndexBytes,
            label: BackupManifest.recordsIndexFilename
        )
        try Task.checkCancellation()
        await Task.yield()

        let entries = try BackupCoding.makeDecoder().decode([IndexValidationEntry].self, from: data)
        var collectionCounts: [String: Int] = [:]
        for (index, entry) in entries.enumerated() {
            if index & 0xFF == 0 {
                try Task.checkCancellation()
                if index > 0 {
                    await Task.yield()
                }
            }
            collectionCounts[entry.collection, default: 0] += 1
        }
        try Task.checkCancellation()
        return (entries.count, collectionCounts)
    }

    /// Independently verifies a `.atprotodrivebackup` package:
    /// - Validates package root is a real directory (not a symlink) and reads all files via `O_NOFOLLOW` bounded descriptors.
    /// - Validates `manifest.json` decoding, `schemaVersion`, and safe relative archive filename.
    /// - Streams `repo.car` in chunks to recompute byte count and SHA-256 against `manifest.carSHA256` and `carByteCount`.
    /// - For public repositories:
    ///   - `.onlineCryptographic` (default): resolves the author's `#atproto` key online and verifies the ATProto v3 root commit signature + CARv1/MST without formatting pretty JSON.
    ///   - `.offlineStructuralOnly`: verifies CARv1 CIDs and MST without network access or pretty JSON formatting and reports `.structurallyVerifiedOffline`.
    /// - For Space STAR archives: verifies via `SpaceSTAR.verify` without formatting pretty JSON.
    /// - Validates `records-index.json` decoding, record count, and collection counts.
    /// - Cooperatively yields and checks `Task.checkCancellation()` across all stages.
    public func verifyPackage(
        at packageURL: URL,
        policy: BackupVerificationPolicy = .onlineCryptographic
    ) async throws -> BackupVerificationReport {
        try Task.checkCancellation()
        try Self.validateRealDirectory(packageURL)

        let manifest: BackupManifest
        do {
            manifest = try loadManifest(at: packageURL)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return BackupVerificationReport(
                isValid: false,
                tier: .failed,
                carSHA256Matches: false,
                manifestValid: false,
                recordCount: 0,
                commitRev: nil,
                issues: ["Failed to read or decode manifest.json: \(error.localizedDescription)"]
            )
        }

        try Task.checkCancellation()
        await Task.yield()

        var issues: [String] = []
        var notices: [String] = []
        var manifestValid = true
        var verifiedSigningKeyMultibase: String? = nil
        var achievedTier: BackupVerificationTier = .cryptographicallyVerified

        if manifest.schemaVersion != BackupManifest.currentSchemaVersion {
            manifestValid = false
            issues.append(
                "Unsupported manifest schemaVersion \(manifest.schemaVersion) (expected \(BackupManifest.currentSchemaVersion))."
            )
        }

        let validArchiveFilename = Self.isValidArchiveFilename(manifest.carFilename)
        if !validArchiveFilename {
            manifestValid = false
            issues.append("Invalid archive filename '\(manifest.carFilename)' in manifest.")
        }

        if manifest.carByteCount < 0 {
            manifestValid = false
            issues.append("Manifest carByteCount is negative.")
        }

        if manifest.recordCount < 0 {
            manifestValid = false
            issues.append("Manifest recordCount is negative.")
        }

        // Stage 1: Verify repo.car byte count and SHA-256 via chunked disk reads
        var carSHA256Matches = false
        var archiveFileReadable = false
        let carURL = packageURL.appendingPathComponent(manifest.carFilename, isDirectory: false)
        let archiveByteLimit = manifest.isSpaceBackup
            ? min(fileLimits.maximumArchiveBytes, SpaceSTAR.defaultMaximumArchiveBytes)
            : fileLimits.maximumArchiveBytes

        if validArchiveFilename {
            do {
                let digest = try await Self.hashBoundedRegularFile(
                    carURL,
                    maximumBytes: archiveByteLimit,
                    label: manifest.carFilename
                )
                archiveFileReadable = true
                if digest.byteCount != manifest.carByteCount {
                    issues.append(
                        "Archive byte count mismatch: expected \(manifest.carByteCount), found \(digest.byteCount)."
                    )
                }
                if digest.sha256Hex.lowercased() == manifest.carSHA256.lowercased() {
                    carSHA256Matches = true
                } else {
                    issues.append(
                        "SHA-256 digest mismatch for \(manifest.carFilename): expected \(manifest.carSHA256), computed \(digest.sha256Hex)."
                    )
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                issues.append("Failed to read archive '\(manifest.carFilename)': \(error.localizedDescription)")
            }
        }

        try Task.checkCancellation()
        await Task.yield()

        // Stage 2: Re-verify archive cryptographic/structural contents without formatting record JSON
        if archiveFileReadable {
            let mappedArchiveData: Data?
            do {
                mappedArchiveData = try Self.mapBoundedRegularFile(
                    carURL,
                    maximumBytes: archiveByteLimit,
                    label: manifest.carFilename
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                issues.append("Failed to read archive '\(manifest.carFilename)': \(error.localizedDescription)")
                mappedArchiveData = nil
            }

            try Task.checkCancellation()

            if let carData = mappedArchiveData {
                switch manifest.accessClassification.unwrappedOriginal {
                case .publicRepository(let expectedDID):
                    switch policy {
                    case .onlineCryptographic:
                        do {
                            let resolvedKey = try await operations.resolveAtprotoSigningKey(expectedDID)
                            try Task.checkCancellation()
                            await Task.yield()
                            let metadata = try operations.verifySignedPublicCARMetadata(carData, expectedDID, resolvedKey)
                            guard metadata.verificationTier == .cryptographicallyVerified else {
                                issues.append("Public CAR signature verification did not achieve cryptographic verification.")
                                break
                            }
                            verifiedSigningKeyMultibase = metadata.verifiedSigningKeyMultibase ?? resolvedKey.publicKeyMultibase
                            if metadata.recordCount != manifest.recordCount {
                                issues.append(
                                    "CAR record count (\(metadata.recordCount)) does not match manifest recordCount (\(manifest.recordCount))."
                                )
                            }
                            if let expectedCommitCID = manifest.commitCID, metadata.commitCID != expectedCommitCID {
                                issues.append(
                                    "CAR commit CID mismatch: expected \(expectedCommitCID), found \(metadata.commitCID ?? "none")."
                                )
                            }
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            issues.append("Public CAR cryptographic verification failed: \(error.localizedDescription)")
                        }

                    case .offlineStructuralOnly:
                        achievedTier = .structurallyVerifiedOffline
                        notices.append(
                            "Structurally intact (offline — commit signature not verified online)."
                        )
                        if let recordedKey = manifest.verifiedSigningKeyMultibase, !recordedKey.isEmpty {
                            notices.append(
                                "Manifest recorded #atproto signing key \(recordedKey.prefix(16))… at creation time; live key validation was skipped."
                            )
                        }
                        do {
                            let metadata = try operations.verifyPublicCARMetadata(carData, expectedDID)
                            if metadata.recordCount != manifest.recordCount {
                                issues.append(
                                    "CAR record count (\(metadata.recordCount)) does not match manifest recordCount (\(manifest.recordCount))."
                                )
                            }
                            if let expectedCommitCID = manifest.commitCID, metadata.commitCID != expectedCommitCID {
                                issues.append(
                                    "CAR commit CID mismatch: expected \(expectedCommitCID), found \(metadata.commitCID ?? "none")."
                                )
                            }
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            issues.append("Public CAR structural verification failed: \(error.localizedDescription)")
                        }
                    }

                case .permissionedSpace(let spaceURI, let writerDID):
                    do {
                        let spaceRef = try SpaceRef(uriString: spaceURI)
                        let metadata = try operations.verifySpaceArchiveMetadata(carData, spaceRef, writerDID)
                        if metadata.recordCount != manifest.recordCount {
                            issues.append(
                                "Space archive record count (\(metadata.recordCount)) does not match manifest recordCount (\(manifest.recordCount))."
                            )
                        }
                        if let expectedRev = manifest.commitRev, metadata.commitRev != expectedRev {
                            issues.append(
                                "Space archive revision mismatch: expected \(expectedRev), found \(metadata.commitRev ?? "none")."
                            )
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        issues.append("Space STAR verification failed: \(error.localizedDescription)")
                    }

                case .privateAppState, .localBackup:
                    break
                }
            }
        }

        try Task.checkCancellation()
        await Task.yield()

        // Stage 3: Validate records-index.json
        var verifiedRecordCount = manifest.recordCount
        do {
            let indexSummary = try await validateRecordsIndex(at: packageURL)
            verifiedRecordCount = indexSummary.recordCount
            if indexSummary.recordCount != manifest.recordCount {
                issues.append(
                    "records-index.json contains \(indexSummary.recordCount) records, expected \(manifest.recordCount)."
                )
            }
            if indexSummary.collectionCounts != manifest.collectionCounts {
                issues.append("Collection counts in records-index.json do not match manifest.collectionCounts.")
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            issues.append("Failed to validate records-index.json: \(error.localizedDescription)")
        }

        try Task.checkCancellation()

        let isValid = manifestValid && carSHA256Matches && issues.isEmpty
        let finalTier: BackupVerificationTier = isValid ? achievedTier : .failed
        return BackupVerificationReport(
            isValid: isValid,
            tier: finalTier,
            carSHA256Matches: carSHA256Matches,
            manifestValid: manifestValid,
            recordCount: verifiedRecordCount,
            commitRev: manifest.commitRev,
            verifiedSigningKeyMultibase: isValid ? verifiedSigningKeyMultibase : nil,
            issues: issues,
            notices: notices
        )
    }

    /// Moves a backup package to the user's Trash via `FileManager.default.trashItem`.
    /// Never silently deletes packages with `removeItem`.
    public func moveToTrash(packageURL: URL) throws {
        _ = try moveToTrashReturningURL(packageURL: packageURL)
    }

    @discardableResult
    public func moveToTrashReturningURL(packageURL: URL) throws -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: packageURL.path) else {
            throw BackupError.packageNotFound(packageURL.path)
        }
        do {
            var resultingURL: NSURL?
            try fm.trashItem(at: packageURL, resultingItemURL: &resultingURL)
            return resultingURL as URL?
        } catch {
            throw BackupError.trashFailed(error.localizedDescription)
        }
    }

    /// Copies a `.atprotodrivebackup` package cleanly to a user-chosen destination URL
    /// using `O_NOFOLLOW` regular-file descriptors, refusing symlink roots, symlink/non-regular
    /// entries inside the package, and files exceeding configured byte caps.
    @discardableResult
    public func copyPackage(from sourceURL: URL, to destinationURL: URL) throws -> URL {
        try Self.validateRealDirectory(sourceURL)
        try Self.validateExportDestination(destinationURL, doesNotOverlap: sourceURL)

        let manifest: BackupManifest
        do {
            manifest = try loadManifest(at: sourceURL)
        } catch let backupError as BackupError {
            throw BackupError.exportFailed(backupError.localizedDescription)
        } catch {
            throw BackupError.exportFailed(error.localizedDescription)
        }

        guard Self.isValidArchiveFilename(manifest.carFilename) else {
            throw BackupError.exportFailed("Invalid archive filename '\(manifest.carFilename)' in manifest.")
        }

        let fm = FileManager.default
        let entries: [URL]
        do {
            entries = try fm.contentsOfDirectory(
                at: sourceURL,
                includingPropertiesForKeys: nil,
                options: []
            )
        } catch {
            throw BackupError.exportFailed("Unable to inspect backup package contents: \(error.localizedDescription)")
        }

        // Refuse packages containing any symlink or non-regular entry (FIFO, device, subdirectory, etc.)
        for entry in entries {
            var st = stat()
            guard lstat(entry.path, &st) == 0 else {
                throw BackupError.exportFailed("Unable to inspect package entry '\(entry.lastPathComponent)'.")
            }
            let fileType = st.st_mode & S_IFMT
            if fileType == S_IFLNK {
                throw BackupError.exportFailed("Refusing to export package containing symbolic link '\(entry.lastPathComponent)'.")
            }
            if fileType != S_IFREG {
                throw BackupError.exportFailed("Refusing to export package containing non-regular entry '\(entry.lastPathComponent)'.")
            }
        }

        let archiveByteLimit = manifest.isSpaceBackup
            ? min(fileLimits.maximumArchiveBytes, SpaceSTAR.defaultMaximumArchiveBytes)
            : fileLimits.maximumArchiveBytes

        let expectedFiles: [(name: String, maxBytes: Int)] = [
            (BackupManifest.manifestFilename, fileLimits.maximumManifestBytes),
            (BackupManifest.recordsIndexFilename, fileLimits.maximumRecordsIndexBytes),
            (manifest.carFilename, archiveByteLimit),
        ]

        let didAccessDest = destinationURL.startAccessingSecurityScopedResource()
        let parentURL = destinationURL.deletingLastPathComponent()
        let didAccessParent = parentURL.startAccessingSecurityScopedResource()
        defer {
            if didAccessDest { destinationURL.stopAccessingSecurityScopedResource() }
            if didAccessParent { parentURL.stopAccessingSecurityScopedResource() }
        }

        let stagingURL = parentURL.appendingPathComponent(
            ".export-staging-\(UUID().uuidString)",
            isDirectory: true
        )

        do {
            try fm.createDirectory(at: parentURL, withIntermediateDirectories: true)
            try fm.createDirectory(
                at: stagingURL,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw BackupError.exportFailed("Unable to prepare export staging directory: \(error.localizedDescription)")
        }

        do {
            for file in expectedFiles {
                let src = sourceURL.appendingPathComponent(file.name, isDirectory: false)
                let dst = stagingURL.appendingPathComponent(file.name, isDirectory: false)
                try Self.copyBoundedRegularFile(
                    from: src,
                    to: dst,
                    maximumBytes: file.maxBytes,
                    label: file.name
                )
            }

            try Self.commitStagedDirectory(
                from: stagingURL,
                to: destinationURL,
                parentURL: parentURL,
                moveStagedItem: { source, destination in
                    try fm.moveItem(at: source, to: destination)
                }
            )
            return destinationURL
        } catch let backupError as BackupError {
            try? fm.removeItem(at: stagingURL)
            if case .exportFailed = backupError {
                throw backupError
            }
            throw BackupError.exportFailed(backupError.localizedDescription)
        } catch {
            try? fm.removeItem(at: stagingURL)
            throw BackupError.exportFailed(error.localizedDescription)
        }
    }

    // MARK: - Snapshot Diffing, Live Comparison & Selective Export

    /// Computes an offline diff between two local `.atprotodrivebackup` packages with zero network calls.
    public func diffSnapshots(
        baselinePackageURL: URL,
        targetPackageURL: URL
    ) throws -> BackupSnapshotDiff {
        let baselineRecords = try loadRecords(at: baselinePackageURL)
        let targetRecords = try loadRecords(at: targetPackageURL)
        return BackupSnapshotDiff.compute(baseline: baselineRecords, target: targetRecords)
    }

    /// Fetches live records for a public repository or permissioned Space so a local snapshot
    /// can be compared against current remote state. Degrades with a descriptive error when offline.
    public func fetchLiveRecords(
        for manifest: BackupManifest,
        account: AccountStore.Account?
    ) async throws -> [BackupRecordEntry] {
        if manifest.isSpaceBackup {
            guard let account else {
                throw BackupError.verificationFailed(
                    "Connect an account with access to this Space to compare against Live Space."
                )
            }
            guard let rawSpaceURI = manifest.spaceURI, !rawSpaceURI.isEmpty else {
                throw BackupError.invalidIdentifier("Missing Space URI in snapshot manifest.")
            }
            let spaceRef: SpaceRef
            do {
                spaceRef = try SpaceRef(uriString: LegacySpaceURI.normalized(rawSpaceURI))
            } catch {
                throw BackupError.invalidIdentifier(rawSpaceURI)
            }
            let trimmedRepoDID = manifest.did.trimmingCharacters(in: .whitespacesAndNewlines)
            let parsedRepoDID: DID
            do {
                parsedRepoDID = try DID(didString: trimmedRepoDID)
            } catch {
                throw BackupError.invalidIdentifier(trimmedRepoDID)
            }

            let archiveData: Data
            if trimmedRepoDID == account.id {
                let (responseCode, maybeData) = try await operations.fetchOwnSpaceRepo(account, spaceRef, parsedRepoDID)
                guard (200 ... 299).contains(responseCode) else {
                    let message = maybeData.flatMap { ATProtoErrorParser.parseGeneric(data: $0, statusCode: responseCode)?.errorDescription }
                    throw BackupError.httpError(
                        endpoint: "com.atproto.space.getRepo",
                        statusCode: responseCode,
                        message: message
                    )
                }
                guard let data = maybeData, !data.isEmpty else {
                    throw BackupError.emptyResponse(endpoint: "com.atproto.space.getRepo")
                }
                archiveData = data
            } else {
                let pdsHost = try await operations.resolveSpaceWriterPDS(account, trimmedRepoDID)
                guard let requestURL = SpaceDetailModel.makeGetRepoURL(
                    pdsHost: pdsHost,
                    space: spaceRef,
                    repoDID: trimmedRepoDID
                ) else {
                    throw BackupError.invalidIdentifier(trimmedRepoDID)
                }
                let (responseCode, data) = try await operations.fetchForeignSpaceRepo(account, requestURL, spaceRef)
                guard (200 ... 299).contains(responseCode) else {
                    let message = ATProtoErrorParser.parseGeneric(data: data, statusCode: responseCode)?.errorDescription
                        ?? String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    throw BackupError.httpError(
                        endpoint: "com.atproto.space.getRepo",
                        statusCode: responseCode,
                        message: message
                    )
                }
                guard !data.isEmpty else {
                    throw BackupError.emptyResponse(endpoint: "com.atproto.space.getRepo")
                }
                archiveData = data
            }

            let snapshot = try operations.verifySpaceArchive(archiveData, spaceRef, trimmedRepoDID)
            return snapshot.records
        } else {
            let carData = try await operations.fetchPublicRepoCAR(manifest.pdsURL, manifest.did, nil)
            let snapshot = try operations.verifyPublicCAR(carData, manifest.did)
            return snapshot.records
        }
    }

    public struct ExportRecordPathPlan: Equatable, Sendable {
        public let record: BackupRecordEntry
        public let collectionDirectoryName: String
        public let fileName: String

        public var relativePath: String {
            "\(collectionDirectoryName)/\(fileName)"
        }
    }

    struct SelectiveExportManifest: Codable, Equatable, Sendable {
        let exportedAt: Date
        let sourceBackupID: UUID?
        let sourceDID: String?
        let sourceCommitRev: String?
        let recordCount: Int
        let blobReferenceCount: Int
        let records: [ExportedRecordSummary]

        struct ExportedRecordSummary: Codable, Equatable, Sendable {
            let collection: String
            let rkey: String
            let cid: String
            let relativePath: String
            let blobCount: Int
        }
    }

    private struct ExportedBlobReferenceEntry: Codable {
        let recordID: String
        let collection: String
        let rkey: String
        let cid: String
        let mimeType: String?
        let declaredSize: Int64?
        let jsonPointer: String
    }

    /// Computes deterministic, collision-safe relative paths for exporting records.
    /// Shared by selective export and multi-record Finder drag-out, and safe on both
    /// case-sensitive and case-insensitive volumes (APFS/HFS+).
    public static func makeCollisionSafeExportPlan(
        for records: [BackupRecordEntry]
    ) -> [ExportRecordPathPlan] {
        let sortedRecords = records.sorted { lhs, rhs in
            if lhs.collection != rhs.collection { return lhs.collection < rhs.collection }
            if lhs.rkey != rhs.rkey { return lhs.rkey < rhs.rkey }
            if lhs.cid != rhs.cid { return lhs.cid < rhs.cid }
            return lhs.prettyJSON < rhs.prettyJSON
        }

        // Reserve root-level manifest filenames so no collection directory can collide with them.
        var usedCollectionDirsLowercased: Set<String> = [
            "export-manifest.json",
            "blobs-manifest.json",
        ]
        var collectionDirByRaw: [String: String] = [:]
        var usedFileNamesByCollectionDirLowercased: [String: Set<String>] = [:]

        var plan: [ExportRecordPathPlan] = []
        plan.reserveCapacity(sortedRecords.count)

        for record in sortedRecords {
            let collectionDirName: String
            if let existing = collectionDirByRaw[record.collection] {
                collectionDirName = existing
            } else {
                let allocated = allocateCollisionSafeComponent(
                    raw: record.collection,
                    usedLowercased: &usedCollectionDirsLowercased
                )
                collectionDirByRaw[record.collection] = allocated
                collectionDirName = allocated
            }

            let collectionKey = collectionDirName.lowercased()
            var usedFileNames = usedFileNamesByCollectionDirLowercased[collectionKey] ?? []
            let fileName = allocateCollisionSafeComponent(
                raw: record.rkey,
                fileExtension: "json",
                usedLowercased: &usedFileNames
            )
            usedFileNamesByCollectionDirLowercased[collectionKey] = usedFileNames

            plan.append(ExportRecordPathPlan(
                record: record,
                collectionDirectoryName: collectionDirName,
                fileName: fileName
            ))
        }

        return plan
    }

    private static func allocateCollisionSafeComponent(
        raw: String,
        fileExtension: String = "",
        usedLowercased: inout Set<String>
    ) -> String {
        let sanitized = sanitizeFilenameComponent(raw)
        let needsDisambiguation = sanitized != raw
        let baseCandidate = needsDisambiguation
            ? "\(sanitized)-\(shortSHA256Hex(raw))"
            : sanitized

        var stem = baseCandidate
        var candidate = fileExtension.isEmpty ? stem : "\(stem).\(fileExtension)"
        var collisionIndex = 2

        while usedLowercased.contains(candidate.lowercased()) {
            if !needsDisambiguation && collisionIndex == 2 {
                stem = "\(sanitized)-\(shortSHA256Hex(raw))"
                candidate = fileExtension.isEmpty ? stem : "\(stem).\(fileExtension)"
                if !usedLowercased.contains(candidate.lowercased()) {
                    break
                }
            }
            stem = "\(baseCandidate)-\(collisionIndex)"
            candidate = fileExtension.isEmpty ? stem : "\(stem).\(fileExtension)"
            collisionIndex += 1
        }

        usedLowercased.insert(candidate.lowercased())
        return candidate
    }

    private static func shortSHA256Hex(_ raw: String, byteCount: Int = 4) -> String {
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.prefix(byteCount).map { String(format: "%02x", $0) }.joined()
    }

    @discardableResult
    static func writePlannedRecords(
        _ plan: [ExportRecordPathPlan],
        into rootDirectory: URL,
        createDirectory: (URL) throws -> Void = { url in
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
    ) throws -> Int64 {
        var totalBytes: Int64 = 0
        var createdCollectionDirectories: Set<String> = []
        for item in plan {
            let collectionDir = rootDirectory.appendingPathComponent(
                item.collectionDirectoryName,
                isDirectory: true
            )
            if createdCollectionDirectories.insert(item.collectionDirectoryName).inserted {
                try createDirectory(collectionDir)
            }
            let recordURL = collectionDir.appendingPathComponent(item.fileName, isDirectory: false)
            let jsonData = Data(item.record.prettyJSON.utf8)
            try jsonData.write(to: recordURL, options: .withoutOverwriting)
            totalBytes += Int64(jsonData.count)
        }
        return totalBytes
    }

    private static func canonicalizedDestinationURL(_ url: URL) -> URL {
        let standardized = url.standardizedFileURL
        let fm = FileManager.default
        if fm.fileExists(atPath: standardized.path) {
            return standardized.resolvingSymlinksInPath().standardizedFileURL
        }
        var missingComponents: [String] = []
        var current = standardized
        while !fm.fileExists(atPath: current.path) {
            if current.path == "/" || current.path.isEmpty {
                return standardized
            }
            let parent = current.deletingLastPathComponent().standardizedFileURL
            if parent.path == current.path {
                return standardized
            }
            missingComponents.append(current.lastPathComponent)
            current = parent
        }
        var resolved = current.resolvingSymlinksInPath().standardizedFileURL
        for component in missingComponents.reversed() {
            resolved.appendPathComponent(component)
        }
        return resolved.standardizedFileURL
    }

    /// Rejects export destinations that match, are contained inside, or contain the source package.
    static func validateExportDestination(
        _ destinationURL: URL,
        doesNotOverlap sourcePackageURL: URL
    ) throws {
        guard destinationURL.isFileURL else {
            throw BackupError.exportFailed("Export destination must be a local file URL.")
        }

        let canonicalSource = sourcePackageURL.resolvingSymlinksInPath().standardizedFileURL
        let canonicalDest = canonicalizedDestinationURL(destinationURL)
        let standardizedDest = destinationURL.standardizedFileURL

        let isCaseInsensitiveVolume = !(
            (try? canonicalSource.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames)
                ?? true
        )

        func pathsOverlap(_ lhsPath: String, _ rhsPath: String) -> Bool {
            let a = isCaseInsensitiveVolume ? lhsPath.lowercased() : lhsPath
            let b = isCaseInsensitiveVolume ? rhsPath.lowercased() : rhsPath
            let normA = a == "/" ? "/" : a.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let normB = b == "/" ? "/" : b.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if normA == normB { return true }
            if normA == "/" || normB == "/" { return true }
            if normB.hasPrefix(normA + "/") { return true }
            if normA.hasPrefix(normB + "/") { return true }
            return false
        }

        if pathsOverlap(canonicalSource.path, canonicalDest.path)
            || pathsOverlap(canonicalSource.path, standardizedDest.path)
        {
            throw BackupError.exportFailed(
                "Export destination cannot overwrite, contain, or be located inside the source backup package."
            )
        }

        var sourceStat = stat()
        guard stat(canonicalSource.path, &sourceStat) == 0 else {
            throw BackupError.exportFailed("Unable to inspect source backup package.")
        }

        struct FileIdentity: Hashable {
            let dev: dev_t
            let ino: ino_t
        }

        let sourceID = FileIdentity(dev: sourceStat.st_dev, ino: sourceStat.st_ino)
        var sourceAndAncestors: Set<FileIdentity> = [sourceID]
        var cursor = canonicalSource
        while cursor.path != "/" && !cursor.path.isEmpty {
            let parent = cursor.deletingLastPathComponent().standardizedFileURL
            if parent.path == cursor.path { break }
            var parentStat = stat()
            if stat(parent.path, &parentStat) == 0 {
                sourceAndAncestors.insert(FileIdentity(dev: parentStat.st_dev, ino: parentStat.st_ino))
            }
            cursor = parent
        }

        var destStat = stat()
        if stat(destinationURL.path, &destStat) == 0 {
            let destID = FileIdentity(dev: destStat.st_dev, ino: destStat.st_ino)
            if sourceAndAncestors.contains(destID) {
                throw BackupError.exportFailed(
                    "Export destination cannot overwrite, contain, or be located inside the source backup package."
                )
            }
        }

        var destCursor = standardizedDest
        while destCursor.path != "/" && !destCursor.path.isEmpty {
            let parent = destCursor.deletingLastPathComponent().standardizedFileURL
            if parent.path == destCursor.path { break }
            var parentStat = stat()
            if stat(parent.path, &parentStat) == 0 {
                let parentID = FileIdentity(dev: parentStat.st_dev, ino: parentStat.st_ino)
                if parentID == sourceID {
                    throw BackupError.exportFailed(
                        "Export destination cannot be located inside the source backup package."
                    )
                }
            }
            destCursor = parent
        }
    }

    /// Commits a staged export directory into `destinationURL` while preserving any pre-existing
    /// destination if the staged move fails.
    private static func commitStagedDirectory(
        from stagingURL: URL,
        to destinationURL: URL,
        parentURL: URL,
        moveStagedItem: (URL, URL) throws -> Void
    ) throws {
        let fm = FileManager.default
        var existingStat = stat()
        let destinationExists = lstat(destinationURL.path, &existingStat) == 0

        var backupURL: URL?
        if destinationExists {
            let candidateBackupURL = parentURL.appendingPathComponent(
                ".export-backup-\(UUID().uuidString)",
                isDirectory: (existingStat.st_mode & S_IFMT) == S_IFDIR
            )
            try fm.moveItem(at: destinationURL, to: candidateBackupURL)
            backupURL = candidateBackupURL
        }

        do {
            try moveStagedItem(stagingURL, destinationURL)
        } catch {
            if let backupURL {
                var checkStat = stat()
                if lstat(destinationURL.path, &checkStat) != 0 {
                    try? fm.moveItem(at: backupURL, to: destinationURL)
                }
            }
            throw error
        }

        if let backupURL {
            var trashedBackup: NSURL?
            do {
                try fm.trashItem(at: backupURL, resultingItemURL: &trashedBackup)
            } catch {
                try? fm.removeItem(at: backupURL)
            }
        }
    }

    /// Exports only the chosen records (and any referenced blob descriptors) to a structured folder
    /// without mutating or copying the full `.atprotodrivebackup` package.
    @discardableResult
    public func exportSelectedRecords(
        _ records: [BackupRecordEntry],
        from sourcePackageURL: URL,
        to destinationURL: URL,
        precomputedBlobsByCID: [String: [BackupReferencedBlob]] = [:]
    ) throws -> BackupSelectiveExportSummary {
        try exportSelectedRecords(
            records,
            from: sourcePackageURL,
            to: destinationURL,
            precomputedBlobsByCID: precomputedBlobsByCID,
            moveStagedItem: { source, destination in
                try FileManager.default.moveItem(at: source, to: destination)
            }
        )
    }

    @discardableResult
    func exportSelectedRecords(
        _ records: [BackupRecordEntry],
        from sourcePackageURL: URL,
        to destinationURL: URL,
        precomputedBlobsByCID: [String: [BackupReferencedBlob]] = [:],
        createCollectionDirectory: (URL) throws -> Void = { url in
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        },
        moveStagedItem: (URL, URL) throws -> Void
    ) throws -> BackupSelectiveExportSummary {
        try Self.validateRealDirectory(sourcePackageURL)
        guard !records.isEmpty else {
            throw BackupError.exportFailed("Select at least one record to export.")
        }
        try Self.validateExportDestination(destinationURL, doesNotOverlap: sourcePackageURL)

        let sourceManifest = try? loadManifest(at: sourcePackageURL)
        let fm = FileManager.default

        let didAccessDest = destinationURL.startAccessingSecurityScopedResource()
        let parentURL = destinationURL.deletingLastPathComponent()
        let didAccessParent = parentURL.startAccessingSecurityScopedResource()
        defer {
            if didAccessDest { destinationURL.stopAccessingSecurityScopedResource() }
            if didAccessParent { parentURL.stopAccessingSecurityScopedResource() }
        }

        let stagingURL = parentURL.appendingPathComponent(
            ".selective-export-\(UUID().uuidString)",
            isDirectory: true
        )

        do {
            try fm.createDirectory(at: parentURL, withIntermediateDirectories: true)
            try fm.createDirectory(
                at: stagingURL,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw BackupError.exportFailed("Unable to prepare selective export directory: \(error.localizedDescription)")
        }

        do {
            let exportPlan = Self.makeCollisionSafeExportPlan(for: records)
            var totalBytes = try Self.writePlannedRecords(
                exportPlan,
                into: stagingURL,
                createDirectory: createCollectionDirectory
            )
            var exportedSummaries: [SelectiveExportManifest.ExportedRecordSummary] = []
            exportedSummaries.reserveCapacity(exportPlan.count)
            var blobEntries: [ExportedBlobReferenceEntry] = []
            var extractedBlobsByCID = precomputedBlobsByCID

            for item in exportPlan {
                let record = item.record
                let blobs: [BackupReferencedBlob]
                if !record.cid.isEmpty, let cached = extractedBlobsByCID[record.cid] {
                    blobs = cached
                } else {
                    let extracted = BackupBlobReferenceExtractor.extract(from: record.prettyJSON)
                    if !record.cid.isEmpty {
                        extractedBlobsByCID[record.cid] = extracted
                    }
                    blobs = extracted
                }
                for blob in blobs {
                    blobEntries.append(ExportedBlobReferenceEntry(
                        recordID: record.id,
                        collection: record.collection,
                        rkey: record.rkey,
                        cid: blob.cid,
                        mimeType: blob.mimeType,
                        declaredSize: blob.declaredSize,
                        jsonPointer: blob.jsonPointer
                    ))
                }

                exportedSummaries.append(.init(
                    collection: record.collection,
                    rkey: record.rkey,
                    cid: record.cid,
                    relativePath: item.relativePath,
                    blobCount: blobs.count
                ))
            }

            let encoder = BackupCoding.makeEncoder()
            if !blobEntries.isEmpty {
                let blobsData = try encoder.encode(blobEntries)
                let blobsURL = stagingURL.appendingPathComponent("blobs-manifest.json", isDirectory: false)
                try blobsData.write(to: blobsURL, options: .withoutOverwriting)
                totalBytes += Int64(blobsData.count)
            }

            let exportManifest = SelectiveExportManifest(
                exportedAt: Date(),
                sourceBackupID: sourceManifest?.backupID,
                sourceDID: sourceManifest?.did,
                sourceCommitRev: sourceManifest?.commitRev,
                recordCount: exportPlan.count,
                blobReferenceCount: blobEntries.count,
                records: exportedSummaries
            )
            let manifestData = try encoder.encode(exportManifest)
            let manifestURL = stagingURL.appendingPathComponent("export-manifest.json", isDirectory: false)
            try manifestData.write(to: manifestURL, options: .withoutOverwriting)
            totalBytes += Int64(manifestData.count)

            try Self.commitStagedDirectory(
                from: stagingURL,
                to: destinationURL,
                parentURL: parentURL,
                moveStagedItem: moveStagedItem
            )

            return BackupSelectiveExportSummary(
                destinationURL: destinationURL,
                exportedRecordCount: exportPlan.count,
                exportedBlobReferenceCount: blobEntries.count,
                totalBytesWritten: totalBytes
            )
        } catch let backupError as BackupError {
            try? fm.removeItem(at: stagingURL)
            throw backupError
        } catch {
            try? fm.removeItem(at: stagingURL)
            throw BackupError.exportFailed(error.localizedDescription)
        }
    }

    /// Writes a temporary file or directory for SwiftUI `.draggable` Finder drag-out.
    public static func stageDragExport(
        records: [BackupRecordEntry],
        suggestedName: String? = nil
    ) throws -> URL {
        guard !records.isEmpty else {
            throw BackupError.exportFailed("No records available to drag.")
        }
        let fm = FileManager.default
        let stagingRoot = fm.temporaryDirectory
            .appendingPathComponent("ATProtoDrive-DragExport-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)

        if records.count == 1, let only = records.first {
            let filename = suggestedName?.isEmpty == false
                ? suggestedName!
                : "\(sanitizeFilenameComponent(only.collection))-\(sanitizeFilenameComponent(only.rkey)).json"
            let fileURL = stagingRoot.appendingPathComponent(filename, isDirectory: false)
            try writeDragPayload(records: records, to: fileURL)
            return fileURL
        } else {
            let folderName = suggestedName?.isEmpty == false
                ? sanitizeFilenameComponent(suggestedName!)
                : "backup-export-\(records.count)-records"
            let folderURL = stagingRoot.appendingPathComponent(folderName, isDirectory: true)
            try writeDragPayload(records: records, to: folderURL)
            return folderURL
        }
    }

    /// Writes either a single JSON record file or a structured multi-record folder to `destinationURL`.
    public static func writeDragPayload(
        records: [BackupRecordEntry],
        to destinationURL: URL
    ) throws {
        guard !records.isEmpty else {
            throw BackupError.exportFailed("No records available to export.")
        }
        let fm = FileManager.default
        if records.count == 1, let only = records.first {
            try fm.createDirectory(
                at: destinationURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data(only.prettyJSON.utf8).write(to: destinationURL, options: .atomic)
        } else {
            try fm.createDirectory(at: destinationURL, withIntermediateDirectories: true)
            let exportPlan = makeCollisionSafeExportPlan(for: records)
            _ = try writePlannedRecords(exportPlan, into: destinationURL)
        }
    }

    // MARK: - Formatting & Filename Helpers

    public static func sanitizeFilenameComponent(_ raw: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        var result = ""
        result.reserveCapacity(min(raw.count, 64))
        for scalar in raw.unicodeScalars {
            if allowed.contains(scalar) {
                result.unicodeScalars.append(scalar)
            } else {
                result.append("_")
            }
        }
        let collapsed = result
            .trimmingCharacters(in: CharacterSet(charactersIn: "._-"))
        let bounded = String(collapsed.prefix(64))
        return bounded.isEmpty ? "backup" : bounded
    }

    private static func formatPackageTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }

    private static func formatRecordBlockAsPrettyJSON(
        rawCBOR: Data,
        fallbackDecode: () throws -> Any?
    ) throws -> String {
        if let container = try? CARRepository.decodeRecordCBOR(rawCBOR) {
            return RecordListModel.formatPrettyJSON(from: container)
        }
        guard let decoded = try fallbackDecode() else {
            return "{}"
        }
        let jsonCompatible = makeJSONCompatible(decoded)
        guard JSONSerialization.isValidJSONObject(jsonCompatible) else {
            throw BackupError.verificationFailed("Record block is not a valid JSON object.")
        }
        let jsonData = try JSONSerialization.data(
            withJSONObject: jsonCompatible,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        return String(data: jsonData, encoding: .utf8) ?? "{}"
    }

    private static func makeJSONCompatible(_ value: Any) -> Any {
        switch value {
        case is NSNull:
            return NSNull()
        case let cid as CID:
            return ["$link": cid.string]
        case let data as Data:
            return ["$bytes": data.base64EncodedString()]
        case let dict as [String: Any]:
            return dict.mapValues(makeJSONCompatible)
        case let array as [Any]:
            return array.map(makeJSONCompatible)
        case let string as String:
            return string
        case let bool as Bool:
            return bool
        case let int as Int:
            return NSNumber(value: int)
        case let int64 as Int64:
            return NSNumber(value: int64)
        case let uint64 as UInt64:
            return uint64 > UInt64(Int.max) ? String(uint64) : NSNumber(value: uint64)
        case let number as NSNumber:
            return number
        default:
            return String(describing: value)
        }
    }
}
