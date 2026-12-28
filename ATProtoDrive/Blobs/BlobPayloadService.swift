import CoreServices
import CryptoKit
import Darwin
import DriveCore
import Foundation
import UniformTypeIdentifiers

public enum BlobPayloadError: Error, LocalizedError, Equatable, Sendable {
    case unsupportedScope
    case invalidPDSURL(String)
    case invalidCID(cid: String, reason: String)
    case unsupportedCID(cid: String, reason: String)
    case cidDigestMismatch(cid: String, expectedSHA256: String, actualSHA256: String)
    case blobNotFound(cid: String)
    case httpError(statusCode: Int)
    case activeFormatDownloadOnly(mimeType: String)
    case payloadTooLarge(maxBytes: Int)
    case quarantineFailed(path: String, reason: String)
    case transportError(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedScope:
            return "Anonymous public blob downloads only support public repositories and never fall back across Space boundaries."
        case .invalidPDSURL(let raw):
            return "Invalid PDS URL for blob fetch: \(raw)"
        case .invalidCID(let cid, let reason):
            return "Invalid CID '\(cid)': \(reason)"
        case .unsupportedCID(let cid, let reason):
            return "Unsupported CID '\(cid)': \(reason)"
        case .cidDigestMismatch(let cid, let expected, let actual):
            return "CID verification failed for \(cid): expected SHA-256 \(expected.prefix(12))…, got \(actual.prefix(12))…."
        case .blobNotFound(let cid):
            return "Blob not found on the repository PDS (\(cid))."
        case .httpError(let statusCode):
            return "Blob fetch failed with HTTP status \(statusCode)."
        case .activeFormatDownloadOnly(let mimeType):
            return "Format (\(mimeType)) is download-only and cannot be previewed directly. Use Download… to save it safely."
        case .payloadTooLarge(let maxBytes):
            return "Blob payload exceeded the maximum allowed size of \(maxBytes) bytes."
        case .quarantineFailed(let path, let reason):
            return "Could not apply macOS quarantine attribute to file (\(path)): \(reason)."
        case .transportError(let summary):
            return "Blob transport error: \(summary)"
        }
    }
}

public struct BlobPayloadResponse: Equatable, Sendable {
    public let data: Data
    public let contentType: String?

    public init(data: Data, contentType: String? = nil) {
        self.data = data
        self.contentType = contentType
    }
}

public struct BlobVerificationResult: Hashable, Sendable {
    public let cid: String
    public let sha256Hex: String
    public let byteCount: Int64
    public let state: BlobVerificationState

    public init(
        cid: String,
        sha256Hex: String,
        byteCount: Int64
    ) {
        self.cid = cid
        self.sha256Hex = sha256Hex
        self.byteCount = byteCount
        self.state = .hashVerified(sha256: sha256Hex)
    }
}

public struct VerifiedBlobPayload: Hashable, Sendable {
    public let locator: BlobLocator
    public let data: Data
    public let contentType: String?
    public let verification: BlobVerificationResult

    public init(
        locator: BlobLocator,
        data: Data,
        contentType: String?,
        verification: BlobVerificationResult
    ) {
        self.locator = locator
        self.data = data
        self.contentType = contentType
        self.verification = verification
    }
}

public struct BlobPreviewResult: Hashable, Sendable {
    public let locator: BlobLocator
    public let fileURL: URL
    public let contentType: String?
    public let verification: BlobVerificationResult

    public init(
        locator: BlobLocator,
        fileURL: URL,
        contentType: String?,
        verification: BlobVerificationResult
    ) {
        self.locator = locator
        self.fileURL = fileURL
        self.contentType = contentType
        self.verification = verification
    }
}

public struct BlobDownloadResult: Hashable, Sendable {
    public let locator: BlobLocator
    public let destinationURL: URL
    public let contentType: String?
    public let verification: BlobVerificationResult

    public init(
        locator: BlobLocator,
        destinationURL: URL,
        contentType: String?,
        verification: BlobVerificationResult
    ) {
        self.locator = locator
        self.destinationURL = destinationURL
        self.contentType = contentType
        self.verification = verification
    }
}

/// Injectable anonymous HTTP transport for public blob payloads.
public typealias BlobPayloadTransport = @Sendable (
    _ requestURL: URL,
    _ onProgress: @escaping @Sendable (Int64, Int64?) -> Void
) async throws -> BlobPayloadResponse

/// Anonymous public blob payload fetcher, CIDv1 SHA-256 verifier, qualified preview
/// materializer, and atomic security-scoped file downloader.
///
/// Security invariant: Always uses unauthenticated `com.atproto.sync.getBlob` on the
/// resolved target PDS and rejects `.permissionedSpace` locators before any transport call.
public actor BlobPayloadService {
    /// Default maximum blob payload size (50 MiB) enforced during streaming fetches.
    public static let defaultMaxBlobBytes: Int = 50 * 1024 * 1024

    public static var defaultPreviewRootDirectory: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ATProtoDrive", isDirectory: true)
            .appendingPathComponent("PublicBlobPreviews", isDirectory: true)
    }

    public static let quarantineAttributeName = "com.apple.quarantine"

    typealias QuarantineApplier = @Sendable (URL) throws -> Void
    typealias QuarantineChecker = @Sendable (URL) -> Bool
    typealias SiblingStageWriter = @Sendable (Data, URL) throws -> Void
    typealias ReplacementDirectoryProvider = @Sendable (URL) throws -> URL

    private let customTransport: BlobPayloadTransport?
    private let previewRootDirectory: URL
    private let allowLocalhostDevelopment: Bool
    private let maxBlobBytes: Int
    private let applyQuarantine: QuarantineApplier
    private let hasQuarantine: QuarantineChecker

    public init(
        previewRootDirectory: URL = BlobPayloadService.defaultPreviewRootDirectory,
        allowLocalhostDevelopment: Bool = false,
        maxBlobBytes: Int = BlobPayloadService.defaultMaxBlobBytes,
        transport: BlobPayloadTransport? = nil
    ) {
        self.previewRootDirectory = previewRootDirectory
        self.allowLocalhostDevelopment = allowLocalhostDevelopment
        self.maxBlobBytes = maxBlobBytes
        self.customTransport = transport
        self.applyQuarantine = BlobPayloadService.applyQuarantineAttribute(to:)
        self.hasQuarantine = BlobPayloadService.hasQuarantineAttribute(at:)
    }

    init(
        previewRootDirectory: URL = BlobPayloadService.defaultPreviewRootDirectory,
        allowLocalhostDevelopment: Bool = false,
        maxBlobBytes: Int = BlobPayloadService.defaultMaxBlobBytes,
        applyQuarantine: @escaping QuarantineApplier,
        hasQuarantine: @escaping QuarantineChecker = BlobPayloadService.hasQuarantineAttribute(at:),
        transport: BlobPayloadTransport? = nil
    ) {
        self.previewRootDirectory = previewRootDirectory
        self.allowLocalhostDevelopment = allowLocalhostDevelopment
        self.maxBlobBytes = maxBlobBytes
        self.customTransport = transport
        self.applyQuarantine = applyQuarantine
        self.hasQuarantine = hasQuarantine
    }

    /// Creates a policy-validated, DNS-guarded, redirect-constrained, size-bounded streaming
    /// anonymous `URLSession` transport that sends zero OAuth tokens, zero cookies, and zero
    /// shared credentials.
    public static func makeLiveAnonymousTransport(
        allowLocalhostDevelopment: Bool = false,
        maxBytes: Int = BlobPayloadService.defaultMaxBlobBytes,
        maxRedirectHops: Int = AnonymousHTTPTransport.defaultMaxRedirectHops,
        dnsResolver: @escaping HostIPAddressResolver = AnonymousHTTPTransport.systemResolveIPAddresses,
        sessionConfiguration: URLSessionConfiguration? = nil
    ) -> BlobPayloadTransport {
        return { requestURL, onProgress in
            var request = URLRequest(url: requestURL)
            request.httpMethod = "GET"
            request.setValue("*/*", forHTTPHeaderField: "Accept")
            request.httpShouldHandleCookies = false

            let response: AnonymousHTTPResponse
            do {
                response = try await AnonymousHTTPTransport.fetch(
                    request: request,
                    maxBytes: maxBytes,
                    allowLocalhostDevelopment: allowLocalhostDevelopment,
                    maxRedirectHops: maxRedirectHops,
                    dnsResolver: dnsResolver,
                    sessionConfiguration: sessionConfiguration,
                    onProgress: onProgress
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch AnonymousHTTPTransportError.responseTooLarge(let limit) {
                throw BlobPayloadError.payloadTooLarge(maxBytes: limit)
            } catch AnonymousHTTPTransportError.nonHTTPResponse {
                throw BlobPayloadError.transportError("Non-HTTP response from PDS")
            } catch {
                throw BlobPayloadError.transportError(error.localizedDescription)
            }

            guard (200 ... 299).contains(response.statusCode) else {
                if response.statusCode == 404 {
                    let cid = URLComponents(url: requestURL, resolvingAgainstBaseURL: false)?
                        .queryItems?
                        .first(where: { $0.name == "cid" })?
                        .value ?? "unknown"
                    throw BlobPayloadError.blobNotFound(cid: cid)
                }
                throw BlobPayloadError.httpError(statusCode: response.statusCode)
            }

            return BlobPayloadResponse(
                data: response.data,
                contentType: response.contentType
            )
        }
    }

    /// Unauthenticated ephemeral `URLSession` transport that sends zero OAuth tokens,
    /// zero cookies, and zero shared credentials, with redirect validation, pre-flight DNS
    /// IP-range checks, and bounded streaming (50 MiB default).
    public static let liveAnonymousTransport: BlobPayloadTransport = makeLiveAnonymousTransport()

    /// Builds the canonical unauthenticated `com.atproto.sync.getBlob` endpoint URL on `pdsURL`.
    public static func buildPublicGetBlobURL(
        did: String,
        pdsURL: URL,
        cid: String,
        allowLocalhostDevelopment: Bool = false
    ) throws -> URL {
        let canonicalOrigin: URL
        do {
            canonicalOrigin = try DIDDocumentPDSResolver.canonicalPDSOrigin(
                from: pdsURL,
                allowLocalhostDevelopment: allowLocalhostDevelopment
            )
        } catch {
            throw BlobPayloadError.invalidPDSURL(pdsURL.absoluteString)
        }

        guard var components = URLComponents(url: canonicalOrigin, resolvingAgainstBaseURL: false) else {
            throw BlobPayloadError.invalidPDSURL(pdsURL.absoluteString)
        }

        components.path = "/xrpc/com.atproto.sync.getBlob"
        components.queryItems = [
            URLQueryItem(name: "did", value: did),
            URLQueryItem(name: "cid", value: cid)
        ]
        components.fragment = nil

        guard let url = components.url else {
            throw BlobPayloadError.invalidPDSURL(pdsURL.absoluteString)
        }
        return url
    }

    /// Fetches a public blob anonymously and verifies its bytes against the expected CIDv1 SHA-256 digest.
    public func fetchVerifiedBlob(
        _ locator: BlobLocator,
        maxBytes: Int? = nil,
        onProgress: (@Sendable (TransferState, Int64, Int64?) -> Void)? = nil
    ) async throws -> VerifiedBlobPayload {
        guard case .publicRepository(let did, let pdsURL) = locator.scope else {
            throw BlobPayloadError.unsupportedScope
        }

        let requestURL = try Self.buildPublicGetBlobURL(
            did: did,
            pdsURL: pdsURL,
            cid: locator.cid,
            allowLocalhostDevelopment: allowLocalhostDevelopment
        )
        try Task.checkCancellation()

        let effectiveMaxBytes = maxBytes ?? maxBlobBytes
        let activeTransport = customTransport ?? Self.makeLiveAnonymousTransport(
            allowLocalhostDevelopment: allowLocalhostDevelopment,
            maxBytes: effectiveMaxBytes
        )

        onProgress?(.running, 0, nil)
        let response = try await activeTransport(requestURL) { completed, total in
            onProgress?(.running, completed, total)
        }
        try Task.checkCancellation()

        if response.data.count > effectiveMaxBytes {
            throw BlobPayloadError.payloadTooLarge(maxBytes: effectiveMaxBytes)
        }

        let byteCount = Int64(response.data.count)
        onProgress?(.verifying, byteCount, byteCount)
        let verification = try Self.verify(data: response.data, expectedCID: locator.cid)

        return VerifiedBlobPayload(
            locator: locator,
            data: response.data,
            contentType: Self.normalizedMIMEType(response.contentType),
            verification: verification
        )
    }

    /// Computes the qualified temp preview file path:
    /// `<previewRootDirectory>/<sanitizedDID>/<cid>.<ext>` (or `<cid>` when extension is not allowlisted).
    public func previewFileURL(
        for locator: BlobLocator,
        mimeType: String?
    ) throws -> URL {
        guard case .publicRepository(let did, _) = locator.scope else {
            throw BlobPayloadError.unsupportedScope
        }
        let sanitizedDID = Self.sanitizedPathComponent(did)
        let sanitizedCID = Self.sanitizedPathComponent(locator.cid)
        let filename: String
        if let ext = Self.safePreviewFileExtension(forMIMEType: mimeType), !ext.isEmpty {
            filename = "\(sanitizedCID).\(ext)"
        } else {
            filename = sanitizedCID
        }
        return previewRootDirectory
            .appendingPathComponent(sanitizedDID, isDirectory: true)
            .appendingPathComponent(filename, isDirectory: false)
    }

    /// Resolves and validates the effective safe-preview MIME type against the allowlist.
    ///
    /// Both untrusted record metadata (`declaredMIMEType`, when present) and the verified
    /// server `Content-Type` header (`verifiedContentType`, when present) must be allowlisted
    /// and agree on canonical type. When `requireVerifiedContentType` is `true`, an absent
    /// server `Content-Type` fails closed with `.activeFormatDownloadOnly(mimeType: "unknown")`.
    static func resolveSafePreviewMIMEType(
        declaredMIMEType: String?,
        verifiedContentType: String?,
        requireVerifiedContentType: Bool = true
    ) throws -> String {
        let requestedMIME = Self.normalizedMIMEType(declaredMIMEType)
        if let requestedMIME, !Self.isSafePreviewFormat(mimeType: requestedMIME) {
            throw BlobPayloadError.activeFormatDownloadOnly(mimeType: requestedMIME)
        }

        let verifiedMIME = Self.normalizedMIMEType(verifiedContentType)
        if let verifiedMIME {
            guard Self.isSafePreviewFormat(mimeType: verifiedMIME) else {
                throw BlobPayloadError.activeFormatDownloadOnly(mimeType: verifiedMIME)
            }
            if let requestedMIME,
               Self.canonicalPreviewMIMEType(requestedMIME) != Self.canonicalPreviewMIMEType(verifiedMIME) {
                throw BlobPayloadError.activeFormatDownloadOnly(mimeType: verifiedMIME)
            }
            return verifiedMIME
        }

        if requireVerifiedContentType {
            throw BlobPayloadError.activeFormatDownloadOnly(mimeType: "unknown")
        }
        guard let requestedMIME, Self.isSafePreviewFormat(mimeType: requestedMIME) else {
            throw BlobPayloadError.activeFormatDownloadOnly(mimeType: requestedMIME ?? "unknown")
        }
        return requestedMIME
    }

    /// Fetches, CID-verifies, quarantines, and atomically writes a public blob into the qualified preview directory.
    ///
    /// Only allowlisted passive formats (`isSafePreviewFormat(mimeType:)`) are previewable by default;
    /// both untrusted record metadata (when present) and the verified HTTP `Content-Type` header must
    /// match the allowlist and agree on canonical type. Every materialized preview file receives
    /// `com.apple.quarantine` before returning, failing closed if quarantine cannot be applied.
    public func materializePreview(
        for locator: BlobLocator,
        mimeType: String? = nil,
        allowActiveFormats: Bool = false,
        maxBytes: Int? = nil,
        onProgress: (@Sendable (TransferState, Int64, Int64?) -> Void)? = nil
    ) async throws -> BlobPreviewResult {
        guard case .publicRepository = locator.scope else {
            throw BlobPayloadError.unsupportedScope
        }

        let requestedMIME = Self.normalizedMIMEType(mimeType)
        if !allowActiveFormats,
           let requestedMIME,
           !Self.isSafePreviewFormat(mimeType: requestedMIME) {
            throw BlobPayloadError.activeFormatDownloadOnly(mimeType: requestedMIME)
        }

        let effectiveMaxBytes = maxBytes ?? maxBlobBytes
        if let cached = try reusablePreviewFromDisk(
            for: locator,
            requestedMIME: requestedMIME,
            allowActiveFormats: allowActiveFormats,
            effectiveMaxBytes: effectiveMaxBytes,
            onProgress: onProgress
        ) {
            return cached
        }

        let verified = try await fetchVerifiedBlob(locator, maxBytes: maxBytes, onProgress: onProgress)
        let verifiedMIME = verified.contentType

        let effectiveMIME: String?
        if allowActiveFormats {
            effectiveMIME = verifiedMIME ?? requestedMIME
        } else {
            effectiveMIME = try Self.resolveSafePreviewMIMEType(
                declaredMIMEType: requestedMIME,
                verifiedContentType: verifiedMIME,
                requireVerifiedContentType: true
            )
        }

        let targetURL = try previewFileURL(for: locator, mimeType: effectiveMIME)
        try writeQuarantinedPreviewFile(verified.data, to: targetURL, removeEmptyParentOnFailure: false)

        return BlobPreviewResult(
            locator: locator,
            fileURL: targetURL,
            contentType: effectiveMIME,
            verification: verified.verification
        )
    }

    private func reusablePreviewFromDisk(
        for locator: BlobLocator,
        requestedMIME: String?,
        allowActiveFormats: Bool,
        effectiveMaxBytes: Int,
        onProgress: (@Sendable (TransferState, Int64, Int64?) -> Void)?
    ) throws -> BlobPreviewResult? {
        guard let candidate = try existingPreviewCandidate(
            for: locator,
            requestedMIME: requestedMIME,
            allowActiveFormats: allowActiveFormats
        ) else {
            return nil
        }

        let candidateURL = candidate.fileURL
        let resourceValues = try? candidateURL.resourceValues(
            forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        )
        guard resourceValues?.isRegularFile == true,
              resourceValues?.isSymbolicLink != true
        else {
            try? FileManager.default.removeItem(at: candidateURL)
            return nil
        }

        if let fileSize = resourceValues?.fileSize, fileSize > effectiveMaxBytes {
            try? FileManager.default.removeItem(at: candidateURL)
            return nil
        }

        let data: Data
        do {
            data = try Data(contentsOf: candidateURL)
        } catch {
            try? FileManager.default.removeItem(at: candidateURL)
            return nil
        }

        guard data.count <= effectiveMaxBytes else {
            try? FileManager.default.removeItem(at: candidateURL)
            return nil
        }

        let verification: BlobVerificationResult
        do {
            verification = try Self.verify(data: data, expectedCID: locator.cid)
        } catch {
            try? FileManager.default.removeItem(at: candidateURL)
            return nil
        }

        if !hasQuarantine(candidateURL) {
            do {
                try applyQuarantine(candidateURL)
            } catch {
                try? FileManager.default.removeItem(at: candidateURL)
                throw error
            }
        }

        try Task.checkCancellation()
        onProgress?(.verifying, verification.byteCount, verification.byteCount)
        return BlobPreviewResult(
            locator: locator,
            fileURL: candidateURL,
            contentType: candidate.contentType,
            verification: verification
        )
    }

    private func existingPreviewCandidate(
        for locator: BlobLocator,
        requestedMIME: String?,
        allowActiveFormats: Bool
    ) throws -> (fileURL: URL, contentType: String?)? {
        guard case .publicRepository(let did, _) = locator.scope else {
            throw BlobPayloadError.unsupportedScope
        }

        if let requestedMIME {
            let expectedURL = try previewFileURL(for: locator, mimeType: requestedMIME)
            guard FileManager.default.fileExists(atPath: expectedURL.path) else {
                return nil
            }
            return (expectedURL, Self.canonicalPreviewMIMEType(requestedMIME))
        }

        let didDirectory = previewRootDirectory.appendingPathComponent(
            Self.sanitizedPathComponent(did),
            isDirectory: true
        )
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: didDirectory,
            includingPropertiesForKeys: nil
        ) else {
            return nil
        }

        let sanitizedCID = Self.sanitizedPathComponent(locator.cid)
        for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let ext = entry.pathExtension.lowercased()
            if !ext.isEmpty,
               entry.deletingPathExtension().lastPathComponent == sanitizedCID,
               let inferredMIME = Self.safePreviewMIMETypeByExtension[ext] {
                return (entry, inferredMIME)
            }
            if allowActiveFormats, entry.lastPathComponent == sanitizedCID {
                return (entry, nil)
            }
        }
        return nil
    }

    /// Validates, CID-verifies, quarantines, and atomically materializes an already-fetched blob payload
    /// (for permissioned/record blobs or public blobs) into an isolated `0o700` app-private preview
    /// directory with `0o600` file permissions and a verified `com.apple.quarantine` attribute.
    ///
    /// Never performs network I/O; always verifies `data` against canonical raw CIDv1 SHA-256 `locator.cid`,
    /// enforces `isSafePreviewFormat(mimeType:)` and `safePreviewFileExtension(forMIMEType:)`, and fails
    /// closed if quarantine cannot be applied.
    public func materializeVerifiedPreview(
        for locator: BlobLocator,
        data: Data,
        declaredMIMEType: String? = nil,
        verifiedContentType: String? = nil,
        requireVerifiedContentType: Bool = true
    ) throws -> BlobPreviewResult {
        let verification = try Self.verify(data: data, expectedCID: locator.cid)
        let effectiveMIME = try Self.resolveSafePreviewMIMEType(
            declaredMIMEType: declaredMIMEType,
            verifiedContentType: verifiedContentType,
            requireVerifiedContentType: requireVerifiedContentType
        )

        let targetURL: URL
        let isIsolatedRecordPreview: Bool
        switch locator.scope {
        case .publicRepository:
            targetURL = try previewFileURL(for: locator, mimeType: effectiveMIME)
            isIsolatedRecordPreview = false
        case .permissionedSpace(_, let writerDID, _):
            let sanitizedWriter = Self.sanitizedPathComponent(writerDID)
            let sanitizedCID = Self.sanitizedPathComponent(locator.cid)
            let filename: String
            if let ext = Self.safePreviewFileExtension(forMIMEType: effectiveMIME), !ext.isEmpty {
                filename = "\(sanitizedCID).\(ext)"
            } else {
                filename = sanitizedCID
            }
            targetURL = previewRootDirectory
                .appendingPathComponent("Records", isDirectory: true)
                .appendingPathComponent(sanitizedWriter, isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
                .appendingPathComponent(filename, isDirectory: false)
            isIsolatedRecordPreview = true
        }

        try writeQuarantinedPreviewFile(
            data,
            to: targetURL,
            removeEmptyParentOnFailure: isIsolatedRecordPreview
        )

        return BlobPreviewResult(
            locator: locator,
            fileURL: targetURL,
            contentType: effectiveMIME,
            verification: verification
        )
    }

    private func writeQuarantinedPreviewFile(
        _ data: Data,
        to targetURL: URL,
        removeEmptyParentOnFailure: Bool
    ) throws {
        let parentDirectory = targetURL.deletingLastPathComponent()
        try PrivateFileStorage.createPrivateDirectory(at: previewRootDirectory, withIntermediateDirectories: true)
        try PrivateFileStorage.createPrivateDirectory(at: parentDirectory, withIntermediateDirectories: true)
        try data.write(to: targetURL, options: [.atomic])
        try FileManager.default.setAttributes(
            [.posixPermissions: PrivateFileStorage.filePermissions],
            ofItemAtPath: targetURL.path
        )
        try? PrivateFileStorage.excludeFromBackup(targetURL)
        do {
            try applyQuarantine(targetURL)
        } catch {
            try? FileManager.default.removeItem(at: targetURL)
            if removeEmptyParentOnFailure {
                try? FileManager.default.removeItem(at: parentDirectory)
            }
            throw error
        }
    }

    /// Deterministically removes a materialized preview file and, if it lived inside an isolated
    /// per-preview subdirectory under `Records/`, removes the now-empty parent directory as well.
    public static func cleanupPreviewFile(at fileURL: URL) {
        let fm = FileManager.default
        try? fm.removeItem(at: fileURL)
        let parentDir = fileURL.deletingLastPathComponent()
        let grandparentDir = parentDir.deletingLastPathComponent()
        let recordsDir = grandparentDir.deletingLastPathComponent()
        if recordsDir.lastPathComponent == "Records",
           let remaining = try? fm.contentsOfDirectory(atPath: parentDir.path),
           remaining.isEmpty {
            try? fm.removeItem(at: parentDir)
        }
    }

    /// Sweeps stale preview directories left behind in `rootDirectory` from previous sessions.
    public static func sweepStalePreviewDirectories(
        in rootDirectory: URL = BlobPayloadService.defaultPreviewRootDirectory
    ) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: rootDirectory.path) else { return }
        guard let entries = try? fm.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return
        }
        for entry in entries {
            try? fm.removeItem(at: entry)
        }
    }

    /// Returns `true` when `com.apple.quarantine` is present and non-empty on `fileURL`.
    public static func hasQuarantineAttribute(at fileURL: URL) -> Bool {
        let xattrSize = fileURL.withUnsafeFileSystemRepresentation { path -> Int in
            guard let path else { return -1 }
            return getxattr(path, quarantineAttributeName, nil, 0, 0, 0)
        }
        return xattrSize > 0
    }

    /// Applies the standard macOS `com.apple.quarantine` extended attribute to a materialized file
    /// using LaunchServices `quarantineProperties` (sandbox-compatible) and verifies persistence.
    public static func applyQuarantineAttribute(to fileURL: URL) throws {
        var targetURL = fileURL
        var resourceValues = URLResourceValues()
        resourceValues.quarantineProperties = [
            kLSQuarantineAgentNameKey as String: "ATProtoDrive",
            kLSQuarantineAgentBundleIdentifierKey as String: Bundle.main.bundleIdentifier ?? "blue.catbird.atprotodrive",
            kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String
        ]
        do {
            try targetURL.setResourceValues(resourceValues)
        } catch {
            throw BlobPayloadError.quarantineFailed(
                path: fileURL.path,
                reason: error.localizedDescription
            )
        }

        let xattrSize = fileURL.withUnsafeFileSystemRepresentation { path -> Int in
            guard let path else { return -1 }
            return getxattr(path, quarantineAttributeName, nil, 0, 0, 0)
        }
        guard xattrSize > 0 else {
            let code = errno
            let reason = code != 0
                ? "\(String(cString: strerror(code))) (errno \(code))"
                : "quarantine attribute not persisted"
            throw BlobPayloadError.quarantineFailed(
                path: fileURL.path,
                reason: reason
            )
        }
    }

    /// Fetches, CID-verifies, quarantines, and atomically writes a public blob to a user-selected
    /// `destinationURL` with balanced security-scoped resource access.
    public func downloadBlob(
        _ locator: BlobLocator,
        to destinationURL: URL,
        maxBytes: Int? = nil,
        onProgress: (@Sendable (TransferState, Int64, Int64?) -> Void)? = nil
    ) async throws -> BlobDownloadResult {
        try await downloadBlob(
            locator,
            to: destinationURL,
            publication: nil,
            maxBytes: maxBytes,
            onProgress: onProgress
        )
    }

    func downloadBlob(
        _ locator: BlobLocator, to destinationURL: URL,
        publication: PublicFilePublication?, maxBytes: Int? = nil, onProgress: TransferProgressHandler?
    ) async throws -> BlobDownloadResult {
        let verified = try await fetchVerifiedBlob(locator, maxBytes: maxBytes, onProgress: onProgress)
        try Task.checkCancellation()
        try await publication?.begin()
        try writeQuarantinedDownload(verified.data, to: destinationURL)
        return BlobDownloadResult(
            locator: locator,
            destinationURL: destinationURL,
            contentType: verified.contentType,
            verification: verified.verification
        )
    }

    /// Atomically writes already-verified download bytes to a user-selected `destinationURL`
    /// inside balanced security-scoped access and enforces fail-closed `com.apple.quarantine` tagging.
    public func writeQuarantinedDownload(
        _ data: Data,
        to destinationURL: URL
    ) throws {
        try Self.writeVerifiedDataAtomically(
            data,
            to: destinationURL,
            applyQuarantine: applyQuarantine
        )
    }

    /// Writes a verified blob into an already-opened private batch staging directory (`openat` with
    /// `O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC`), verifies stage ownership, and applies
    /// `com.apple.quarantine` fail-closed (unlinking the file on any failure).
    func writeQuarantinedStagedFile(
        _ data: Data,
        named name: String,
        inStageFD folder: Int32,
        parentFD parent: Int32,
        stageName stage: String,
        stageDirectoryURL: URL
    ) throws {
        let fd = openat(folder, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw DriveError.cannotWrite }
        do {
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            try handle.close()

            var opened = stat(), current = stat()
            guard fstat(folder, &opened) == 0,
                  fstatat(parent, stage, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  opened.st_dev == current.st_dev,
                  opened.st_ino == current.st_ino else {
                throw DriveError.cannotWrite
            }

            let stagedFileURL = stageDirectoryURL.appendingPathComponent(name, isDirectory: false)
            try applyQuarantine(stagedFileURL)
        } catch {
            unlinkat(folder, name, 0)
            throw error
        }
    }

    /// Atomically writes already-verified bytes to a user-selected URL while balancing
    /// App Sandbox security-scoped resource access and enforcing fail-closed `com.apple.quarantine`.
    public static func writeVerifiedDataAtomically(
        _ data: Data,
        to destinationURL: URL
    ) throws {
        try writeVerifiedDataAtomically(
            data,
            to: destinationURL,
            applyQuarantine: Self.applyQuarantineAttribute(to:)
        )
    }

    static func writeVerifiedDataAtomically(
        _ data: Data,
        to destinationURL: URL,
        applyQuarantine: QuarantineApplier,
        writeSiblingStage: SiblingStageWriter = BlobPayloadService.defaultWriteSiblingStage,
        createReplacementDirectory: ReplacementDirectoryProvider = BlobPayloadService.defaultCreateReplacementDirectory
    ) throws {
        let didStartAccessing = destinationURL.startAccessingSecurityScopedResource()
        defer {
            if didStartAccessing {
                destinationURL.stopAccessingSecurityScopedResource()
            }
        }
        let parentDirectory = destinationURL.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parentDirectory.path) {
            try FileManager.default.createDirectory(
                at: parentDirectory,
                withIntermediateDirectories: true
            )
        }

        // Stage in the destination directory first so quarantine is applied and verified
        // BEFORE atomic rename into place. If quarantine fails, any pre-existing file at
        // `destinationURL` remains untouched and no unquarantined payload is published.
        let stageURL = parentDirectory.appendingPathComponent(
            ".\(destinationURL.lastPathComponent).\(UUID().uuidString).tmp",
            isDirectory: false
        )
        let stagedSibling: Bool
        do {
            try writeSiblingStage(data, stageURL)
            stagedSibling = true
        } catch where isPermissionError(error) {
            // In strict App Sandbox single-file Powerbox grants (`NSSavePanel`), creating
            // an arbitrary sibling filename in `parentDirectory` may fail with EPERM while
            // item-replacement staging or creating a brand-new `destinationURL` is permitted.
            stagedSibling = false
        }

        if stagedSibling {
            do {
                try applyQuarantine(stageURL)
            } catch {
                try? FileManager.default.removeItem(at: stageURL)
                throw error
            }
            let renameResult = stageURL.withUnsafeFileSystemRepresentation { src in
                destinationURL.withUnsafeFileSystemRepresentation { dst in
                    guard let src, let dst else {
                        errno = EINVAL
                        return Int32(-1)
                    }
                    return rename(src, dst)
                }
            }
            guard renameResult == 0 else {
                let err = errno
                try? FileManager.default.removeItem(at: stageURL)
                throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
            }
            return
        }

        // Fallback 1: stage inside a system item-replacement directory and apply quarantine
        // BEFORE atomically replacing `destinationURL`. Works with App Sandbox single-file
        // Powerbox grants while preserving any existing destination file on failure.
        let replacementDirectory: URL?
        do {
            replacementDirectory = try createReplacementDirectory(destinationURL)
        } catch where isPermissionError(error) || isUnsupportedFeatureError(error) {
            replacementDirectory = nil
        }

        if let replacementDirectory {
            defer {
                try? FileManager.default.removeItem(at: replacementDirectory)
            }
            let fileName = destinationURL.lastPathComponent.isEmpty
                ? UUID().uuidString
                : destinationURL.lastPathComponent
            let replacementStageURL = replacementDirectory.appendingPathComponent(
                fileName,
                isDirectory: false
            )
            try data.write(to: replacementStageURL, options: [.withoutOverwriting])
            try applyQuarantine(replacementStageURL)
            _ = try FileManager.default.replaceItemAt(
                destinationURL,
                withItemAt: replacementStageURL
            )
            return
        }

        // Fallback 2: safe staging is unavailable. Decline the overwrite before touching an
        // existing destination so a failed quarantine can never destroy or corrupt prior bytes.
        guard !pathExistsOrInaccessible(at: destinationURL) else {
            throw BlobPayloadError.quarantineFailed(
                path: destinationURL.path,
                reason: "Safe staging is unavailable; refusing to overwrite existing file without pre-commit quarantine."
            )
        }

        // Destination does not exist yet: `.withoutOverwriting` enforces O_CREAT | O_EXCL so
        // an existing file can never be clobbered, and cleanup on quarantine failure only
        // removes the file created here.
        try data.write(to: destinationURL, options: [.withoutOverwriting])
        do {
            try applyQuarantine(destinationURL)
        } catch {
            try? FileManager.default.removeItem(at: destinationURL)
            throw error
        }
    }

    static func defaultWriteSiblingStage(_ data: Data, to stageURL: URL) throws {
        try data.write(to: stageURL, options: [.withoutOverwriting])
    }

    static func defaultCreateReplacementDirectory(for destinationURL: URL) throws -> URL {
        try FileManager.default.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: destinationURL,
            create: true
        )
    }

    private static func pathExistsOrInaccessible(at url: URL) -> Bool {
        var st = stat()
        let lstatResult = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else {
                errno = EINVAL
                return -1
            }
            return lstat(path, &st)
        }
        if lstatResult == 0 {
            return true
        }
        return errno != ENOENT
    }

    private static func isPermissionError(_ error: Error) -> Bool {
        if let cocoa = error as? CocoaError,
           cocoa.code == .fileWriteNoPermission || cocoa.code == .fileReadNoPermission {
            return true
        }
        if let posix = error as? POSIXError, posix.code == .EPERM || posix.code == .EACCES {
            return true
        }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain
            && (nsError.code == NSFileWriteNoPermissionError || nsError.code == NSFileReadNoPermissionError) {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain
            && (nsError.code == Int(EPERM) || nsError.code == Int(EACCES)) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSPOSIXErrorDomain
            && (underlying.code == Int(EPERM) || underlying.code == Int(EACCES)) {
            return true
        }
        return false
    }

    private static func isUnsupportedFeatureError(_ error: Error) -> Bool {
        if let cocoa = error as? CocoaError, cocoa.code == .featureUnsupported {
            return true
        }
        let nsError = error as NSError
        return nsError.domain == NSCocoaErrorDomain && nsError.code == NSFeatureUnsupportedError
    }

    /// Verifies raw blob bytes against a canonical lowercase base32 CIDv1 (`b...`)
    /// carrying a `raw` (`0x55`) codec and `sha2-256` (`0x12`, 32-byte) multihash.
    public static func verify(
        data: Data,
        expectedCID: String
    ) throws -> BlobVerificationResult {
        let expectedDigest = try extractRawSHA256Digest(from: expectedCID)
        let actualDigest = Data(CryptoKit.SHA256.hash(data: data))
        let expectedHex = hexString(expectedDigest)
        let actualHex = hexString(actualDigest)

        guard actualDigest == expectedDigest else {
            throw BlobPayloadError.cidDigestMismatch(
                cid: expectedCID,
                expectedSHA256: expectedHex,
                actualSHA256: actualHex
            )
        }

        return BlobVerificationResult(
            cid: expectedCID,
            sha256Hex: actualHex,
            byteCount: Int64(data.count)
        )
    }

    /// Extracts the 32-byte SHA-256 digest from a canonical base32 CIDv1 (`b...`) raw blob CID.
    public static func extractRawSHA256Digest(from cidString: String) throws -> Data {
        guard !cidString.isEmpty else {
            throw BlobPayloadError.invalidCID(cid: cidString, reason: "CID cannot be empty.")
        }
        if cidString.hasPrefix("Qm") {
            throw BlobPayloadError.unsupportedCID(
                cid: cidString,
                reason: "CIDv0 is not supported; expected base32 CIDv1 ('b...' prefix)."
            )
        }
        guard cidString.hasPrefix("b") else {
            throw BlobPayloadError.invalidCID(
                cid: cidString,
                reason: "Expected base32 multibase CIDv1 starting with 'b'."
            )
        }

        let base32Payload = String(cidString.dropFirst())
        guard !base32Payload.isEmpty else {
            throw BlobPayloadError.invalidCID(cid: cidString, reason: "CID payload is empty.")
        }

        let bytes = try decodeStrictBase32Lower(base32Payload, originalCID: cidString)
        var offset = 0

        let version = try decodeUnsignedVarint(bytes, offset: &offset, cid: cidString)
        guard version == 0x01 else {
            throw BlobPayloadError.unsupportedCID(
                cid: cidString,
                reason: "Unsupported CID version \(version); expected CIDv1."
            )
        }

        let codec = try decodeUnsignedVarint(bytes, offset: &offset, cid: cidString)
        guard codec == 0x55 else {
            throw BlobPayloadError.unsupportedCID(
                cid: cidString,
                reason: "Unsupported CID codec 0x\(String(codec, radix: 16)); expected raw (0x55)."
            )
        }

        let hashCode = try decodeUnsignedVarint(bytes, offset: &offset, cid: cidString)
        guard hashCode == 0x12 else {
            throw BlobPayloadError.unsupportedCID(
                cid: cidString,
                reason: "Unsupported multihash code 0x\(String(hashCode, radix: 16)); expected sha2-256 (0x12)."
            )
        }

        let digestLength = try decodeUnsignedVarint(bytes, offset: &offset, cid: cidString)
        guard digestLength == 32 else {
            throw BlobPayloadError.unsupportedCID(
                cid: cidString,
                reason: "Unsupported SHA-256 digest length \(digestLength); expected 32 bytes."
            )
        }

        guard bytes.count - offset == 32 else {
            throw BlobPayloadError.invalidCID(
                cid: cidString,
                reason: "CID multihash byte length does not match declared 32-byte digest."
            )
        }

        return Data(bytes[offset ..< (offset + 32)])
    }

    private static let safeInlineImageMIMETypes: Set<String> = [
        "image/png",
        "image/jpeg",
        "image/jpg",
        "image/gif",
        "image/webp",
        "image/tiff",
        "image/bmp",
        "image/heic",
        "image/avif"
    ]

    private static let safePreviewExtensions: [String: String] = [
        "image/png": "png",
        "image/jpeg": "jpg",
        "image/jpg": "jpg",
        "image/gif": "gif",
        "image/webp": "webp",
        "image/tiff": "tiff",
        "image/bmp": "bmp",
        "image/heic": "heic",
        "image/avif": "avif",
        "application/pdf": "pdf",
        "text/plain": "txt",
        "audio/mpeg": "mp3",
        "audio/wav": "wav",
        "audio/ogg": "ogg",
        "audio/mp4": "m4a",
        "video/mp4": "mp4",
        "video/quicktime": "mov",
        "video/webm": "webm"
    ]

    private static let safePreviewMIMETypeByExtension: [String: String] = [
        "png": "image/png",
        "jpg": "image/jpeg",
        "gif": "image/gif",
        "webp": "image/webp",
        "tiff": "image/tiff",
        "bmp": "image/bmp",
        "heic": "image/heic",
        "avif": "image/avif",
        "pdf": "application/pdf",
        "txt": "text/plain",
        "mp3": "audio/mpeg",
        "wav": "audio/wav",
        "ogg": "audio/ogg",
        "m4a": "audio/mp4",
        "mp4": "video/mp4",
        "mov": "video/quicktime",
        "webm": "video/webm"
    ]

    public static func isSafePreviewFormat(mimeType: String?) -> Bool {
        guard let normalized = normalizedMIMEType(mimeType) else { return false }
        return safePreviewExtensions[normalized] != nil
    }

    public static func isActiveDownloadOnlyFormat(mimeType: String?) -> Bool {
        !isSafePreviewFormat(mimeType: mimeType)
    }

    /// Returns `true` when `mimeType` is known (non-empty) and outside the safe-preview allowlist.
    ///
    /// Used by UI pre-checks so blobs without scanned record metadata (`mimeType == nil`) can still
    /// request a preview, while `materializePreview` fails closed unless the verified HTTP
    /// `Content-Type` header is allowlisted.
    public static func isKnownDownloadOnlyFormat(mimeType: String?) -> Bool {
        guard let normalized = normalizedMIMEType(mimeType) else { return false }
        return !isSafePreviewFormat(mimeType: normalized)
    }

    public static func safePreviewFileExtension(forMIMEType mimeType: String?) -> String? {
        guard let normalized = normalizedMIMEType(mimeType) else { return nil }
        return safePreviewExtensions[normalized]
    }

    public static func isInlinePreviewableImage(mimeType: String?) -> Bool {
        guard let normalized = normalizedMIMEType(mimeType) else { return false }
        return safeInlineImageMIMETypes.contains(normalized)
    }

    private static func canonicalPreviewMIMEType(_ normalized: String) -> String {
        normalized == "image/jpg" ? "image/jpeg" : normalized
    }

    public static func normalizedMIMEType(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let base = raw.split(separator: ";", maxSplits: 1).first.map(String.init) ?? raw
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty ? nil : trimmed
    }

    public static func fileExtension(forMIMEType mimeType: String?) -> String? {
        guard let normalized = normalizedMIMEType(mimeType) else { return nil }
        if let utType = UTType(mimeType: normalized),
           let ext = utType.preferredFilenameExtension {
            return ext
        }
        let fallbackMap: [String: String] = [
            "image/jpeg": "jpg",
            "image/jpg": "jpg",
            "image/png": "png",
            "image/gif": "gif",
            "image/webp": "webp",
            "image/svg+xml": "svg",
            "text/plain": "txt",
            "text/html": "html",
            "text/markdown": "md",
            "text/csv": "csv",
            "application/json": "json",
            "application/pdf": "pdf",
            "application/zip": "zip",
            "application/gzip": "gz",
            "application/octet-stream": "bin",
            "audio/mpeg": "mp3",
            "audio/wav": "wav",
            "audio/ogg": "ogg",
            "video/mp4": "mp4",
            "video/webm": "webm",
            "video/quicktime": "mov"
        ]
        return fallbackMap[normalized]
    }

    public static func sanitizedPathComponent(_ raw: String) -> String {
        let mapped = raw.unicodeScalars.map { scalar -> Character in
            let isSafe = (scalar.value >= 0x30 && scalar.value <= 0x39) // 0-9
                || (scalar.value >= 0x41 && scalar.value <= 0x5A) // A-Z
                || (scalar.value >= 0x61 && scalar.value <= 0x7A) // a-z
                || scalar == "_" || scalar == "-" || scalar == "."
            return isSafe ? Character(scalar) : "_"
        }
        let collapsed = String(mapped).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return collapsed.isEmpty ? "unknown" : collapsed
    }

    private static func decodeStrictBase32Lower(
        _ encoded: String,
        originalCID: String
    ) throws -> [UInt8] {
        var bitBuffer: UInt64 = 0
        var bitCount = 0
        var bytes: [UInt8] = []
        bytes.reserveCapacity((encoded.utf8.count * 5) / 8)

        for byte in encoded.utf8 {
            let value: UInt64
            switch byte {
            case UInt8(ascii: "a") ... UInt8(ascii: "z"):
                value = UInt64(byte - UInt8(ascii: "a"))
            case UInt8(ascii: "2") ... UInt8(ascii: "7"):
                value = UInt64(byte - UInt8(ascii: "2")) + 26
            default:
                throw BlobPayloadError.invalidCID(
                    cid: originalCID,
                    reason: "Invalid base32 character in CID."
                )
            }

            bitBuffer = (bitBuffer << 5) | value
            bitCount += 5

            while bitCount >= 8 {
                bitCount -= 8
                bytes.append(UInt8((bitBuffer >> bitCount) & 0xFF))
            }
            if bitCount == 0 {
                bitBuffer = 0
            } else {
                bitBuffer &= (1 << bitCount) - 1
            }
        }

        if bitCount >= 5 {
            throw BlobPayloadError.invalidCID(
                cid: originalCID,
                reason: "Non-canonical base32 length."
            )
        }
        if bitCount > 0 && bitBuffer != 0 {
            throw BlobPayloadError.invalidCID(
                cid: originalCID,
                reason: "Non-zero base32 padding bits."
            )
        }

        return bytes
    }

    private static func decodeUnsignedVarint(
        _ bytes: [UInt8],
        offset: inout Int,
        cid: String
    ) throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0

        while offset < bytes.count {
            let byte = bytes[offset]
            offset += 1
            if shift >= 64 {
                throw BlobPayloadError.invalidCID(cid: cid, reason: "Varint overflow in CID.")
            }
            result |= UInt64(byte & 0x7F) << shift
            if (byte & 0x80) == 0 {
                return result
            }
            shift += 7
        }

        throw BlobPayloadError.invalidCID(cid: cid, reason: "Truncated varint in CID.")
    }

    private static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}
