//
//  LogRedaction.swift
//  ATProtoDrive
//

import Foundation
import Petrel

/// Safe, structured diagnostic metadata extracted from an `Error` for `OSLog` output.
///
/// Explicitly excludes free-form `localizedDescription`, `errorDescription`,
/// `userInfo` payloads, URLs, local filesystem paths, account identifiers, and
/// raw server error messages so production logs and `sysdiagnose` archives do
/// not persist private user data.
struct LoggableErrorMetadata: Equatable, Sendable {
    let domain: String
    let code: Int
    let xrpcError: String?
    let reason: String?

    var formatted: String {
        var parts = ["domain=\(domain)", "code=\(code)"]
        if let xrpcError, !xrpcError.isEmpty {
            parts.append("xrpcError=\(xrpcError)")
        }
        if let reason, !reason.isEmpty {
            parts.append("reason=\(reason)")
        }
        return parts.joined(separator: " ")
    }
}

extension Error {
    /// Extracts structured, non-identifying metadata (domain, code, and symbolic
    /// XRPC/credential error identifiers) suitable for public `OSLog` fields.
    var redactedLogMetadata: LoggableErrorMetadata {
        if let xrpc = self as? ATProtoXRPCError {
            let trimmedSymbol = xrpc.error.trimmingCharacters(in: .whitespacesAndNewlines)
            let symbol = trimmedSymbol.isEmpty ? "unknown" : trimmedSymbol
            return LoggableErrorMetadata(
                domain: "ATProtoXRPCError",
                code: xrpc.statusCode,
                xrpcError: symbol,
                reason: nil
            )
        }

        let nsError = self as NSError
        let resolvedDomain = nsError.domain.isEmpty
            ? String(describing: type(of: self))
            : nsError.domain

        if let credError = self as? SpaceCredentialError {
            let reason: String
            switch credError {
            case .spaceDeleted:
                reason = "spaceDeleted"
            case .authorizationRefused:
                reason = "authorizationRefused"
            case .tokenRejected:
                reason = "tokenRejected"
            case .missingDelegationToken:
                reason = "missingDelegationToken"
            case .exchangeFailed:
                reason = "exchangeFailed"
            case .invalidToken:
                reason = "invalidToken"
            case .invalidResponse:
                reason = "invalidResponse"
            case .invalidKey:
                reason = "invalidKey"
            case .invalidSpaceRef:
                reason = "invalidSpaceRef"
            case .insecureURL:
                reason = "insecureURL"
            }
            return LoggableErrorMetadata(
                domain: resolvedDomain,
                code: nsError.code,
                xrpcError: nil,
                reason: reason
            )
        }

        return LoggableErrorMetadata(
            domain: resolvedDomain,
            code: nsError.code,
            xrpcError: nil,
            reason: nil
        )
    }

    /// Compact formatted representation of `redactedLogMetadata` for `OSLog`.
    var redactedLogSummary: String {
        redactedLogMetadata.formatted
    }
}
