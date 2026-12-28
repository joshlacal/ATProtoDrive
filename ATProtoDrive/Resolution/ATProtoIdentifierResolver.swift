import Foundation
import Petrel

public struct SpaceURIReference: Hashable, Sendable {
    public let canonicalURI: String
    public let authorityDID: String
    public let spaceType: String
    public let skey: String
    public let isLegacyConverted: Bool

    public init(
        canonicalURI: String,
        authorityDID: String,
        spaceType: String,
        skey: String,
        isLegacyConverted: Bool = false
    ) {
        self.canonicalURI = canonicalURI
        self.authorityDID = authorityDID
        self.spaceType = spaceType
        self.skey = skey
        self.isLegacyConverted = isLegacyConverted
    }
}

public enum ATProtoIdentifierKind: Hashable, Sendable {
    case handle(String)
    case did(String)
    case spaceURI(SpaceURIReference)
    case invalidSpaceURI(String)

    public var rawIdentifier: String {
        switch self {
        case .handle(let handle): handle
        case .did(let did): did
        case .spaceURI(let ref): ref.canonicalURI
        case .invalidSpaceURI(let raw): raw
        }
    }

    public var handleValue: String? {
        guard case .handle(let handle) = self else { return nil }
        return handle
    }

    public var isNetworkResolvable: Bool {
        switch self {
        case .handle, .did: true
        case .spaceURI, .invalidSpaceURI: false
        }
    }
}

public enum ATProtoIdentifierClassification {
    /// Classifies a user-typed query into an ATProto handle, DID, or Space URI without performing network I/O.
    public static func classify(_ rawInput: String) -> ATProtoIdentifierKind? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains(where: \.isWhitespace) else {
            return nil
        }

        // 1. Space URIs: canonical `at:space/...` or legacy `at://{did}/space/...`
        if trimmed.hasPrefix("at:space") || isLegacySpaceCandidate(trimmed) {
            let legacyConverted = LegacySpaceURI.fromLegacySpaceUri(trimmed) != nil
            let normalized = LegacySpaceURI.normalized(trimmed)
            if let ref = try? SpaceRef(uriString: normalized) {
                return .spaceURI(
                    SpaceURIReference(
                        canonicalURI: ref.uriString(),
                        authorityDID: ref.spaceDID,
                        spaceType: ref.spaceType,
                        skey: ref.skey,
                        isLegacyConverted: legacyConverted
                    )
                )
            }
            return .invalidSpaceURI(trimmed)
        }

        // 2. DIDs (`did:plc:...` or `did:web:...`)
        if trimmed.hasPrefix("did:") {
            guard (try? DID(didString: trimmed)) != nil,
                  (try? DIDDocumentPDSResolver.documentURL(for: trimmed)) != nil else {
                return nil
            }
            return .did(trimmed)
        }

        // 3. Handles (e.g. `alice.bsky.social`, `@bob.example.com`)
        let candidate = trimmed.hasPrefix("@")
            ? String(trimmed.dropFirst()).lowercased()
            : trimmed.lowercased()
        guard candidate.contains("."),
              !candidate.contains("/"),
              !candidate.contains(":"),
              !candidate.contains("?"),
              !candidate.contains("#"),
              (try? Handle(handleString: candidate)) != nil else {
            return nil
        }
        return .handle(candidate)
    }

    private static func isLegacySpaceCandidate(_ input: String) -> Bool {
        guard input.hasPrefix("at://") else { return false }
        let rest = input.dropFirst("at://".count)
        guard let slash = rest.firstIndex(of: "/") else { return false }
        let path = rest[rest.index(after: slash)...]
        return path == "space" || path.hasPrefix("space/")
    }
}

public enum OmniResolutionResult: Hashable, Sendable {
    case repository(ResolvedRepository)
    case space(SpaceURIReference)

    public var repository: ResolvedRepository? {
        guard case .repository(let repo) = self else { return nil }
        return repo
    }

    public var space: SpaceURIReference? {
        guard case .space(let ref) = self else { return nil }
        return ref
    }
}

public protocol ATProtoIdentifierResolving: Sendable {
    func resolve(_ kind: ATProtoIdentifierKind) async throws -> OmniResolutionResult
}

public struct ATProtoIdentifierResolver: ATProtoIdentifierResolving {
    private let repositoryService: any PublicRepositoryServing

    public init(repositoryService: any PublicRepositoryServing = PublicRepositoryService()) {
        self.repositoryService = repositoryService
    }

    public func resolve(_ kind: ATProtoIdentifierKind) async throws -> OmniResolutionResult {
        switch kind {
        case .handle(let handle):
            let resolved = try await repositoryService.resolve(target: .publicIdentifier(handle))
            return .repository(resolved)
        case .did(let did):
            let resolved = try await repositoryService.resolve(target: .publicIdentifier(did))
            return .repository(resolved)
        case .spaceURI(let reference):
            return .space(reference)
        case .invalidSpaceURI(let raw):
            throw OpenSpaceError.invalidURI(
                "Expected at:space/{authorityDID}/{spaceType}/{skey} (got \"\(raw)\")."
            )
        }
    }
}

extension ResolvedRepository {
    /// Hostname portion of the resolved PDS endpoint (e.g. `pds.example.com`).
    public var pdsHost: String {
        pdsURL.host ?? pdsURL.absoluteString
    }

    /// Compact truncated DID suitable for inline resolution subtitles.
    public var compactDID: String {
        guard did.count > 22 else { return did }
        return "\(did.prefix(16))…"
    }
}
