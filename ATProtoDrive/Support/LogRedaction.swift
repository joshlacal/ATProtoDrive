//
//  LogRedaction.swift
//  ATProtoDrive
//

import DriveCore
import Foundation
import Petrel

/// Safe, structured diagnostic metadata extracted from an `Error` for `OSLog` output.
///
/// Public log summaries only emit fixed diagnostic categories from bounded allowlists
/// (falling back to `"unknown"` for any unrecognized, multiline, or non-symbolic
/// domain or XRPC error value) plus numeric error/status codes. Free-form
/// `localizedDescription`, `errorDescription`, `userInfo` payloads, URLs, local
/// filesystem paths, account identifiers, and raw server error strings are never
/// copied into public logs so production logs and `sysdiagnose` archives do not
/// persist private user data.
struct LoggableErrorMetadata: Equatable, Sendable {
    static let unknownCategory = "unknown"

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

    /// Bounded allowlist of fixed diagnostic XRPC error categories.
    ///
    /// Petrel stores server-provided `ATProtoXRPCError.error` strings unmodified,
    /// so any value outside this exact allowlist (including unfamiliar, multiline,
    /// blank, or non-symbolic strings) maps to `"unknown"`.
    private static let allowedXRPCErrors: [String: String] = [
        // Space & repository lifecycle
        "SpaceDeleted": "SpaceDeleted",
        "SpaceNotFound": "SpaceNotFound",
        "RepoNotFound": "RepoNotFound",
        "RepoTakendown": "RepoTakendown",
        "RepoDeactivated": "RepoDeactivated",
        "RecordNotFound": "RecordNotFound",
        "BlobNotFound": "BlobNotFound",
        "InvalidSwap": "InvalidSwap",
        "PolicyMismatch": "PolicyMismatch",
        "InvalidSpaceMac": "InvalidSpaceMac",
        // Authentication, authorization, delegation & scopes
        "InvalidDelegationToken": "InvalidDelegationToken",
        "UserNotAuthorized": "UserNotAuthorized",
        "AppNotAuthorized": "AppNotAuthorized",
        "NotAuthorized": "NotAuthorized",
        "AccessDenied": "AccessDenied",
        "Forbidden": "Forbidden",
        "PermissionDenied": "PermissionDenied",
        "MissingScope": "MissingScope",
        "InsufficientScope": "InsufficientScope",
        "InvalidScope": "InvalidScope",
        "AuthError": "AuthError",
        "AuthenticationRequired": "AuthenticationRequired",
        "ExpiredToken": "ExpiredToken",
        "InvalidToken": "InvalidToken",
        // Standard XRPC & transport categories
        "InvalidRequest": "InvalidRequest",
        "MethodNotFound": "MethodNotFound",
        "MethodNotImplemented": "MethodNotImplemented",
        "XRPCNotSupported": "XRPCNotSupported",
        "UpstreamFailure": "UpstreamFailure",
        "UpstreamTimeout": "UpstreamTimeout",
        "RateLimitExceeded": "RateLimitExceeded",
        "InternalServerError": "InternalServerError",
        "EmptyResponse": "EmptyResponse",
        // App-synthesized XRPC categories
        "CreateSpaceFailed": "CreateSpaceFailed",
        "DeleteSpaceFailed": "DeleteSpaceFailed",
        "UpdateSpaceFailed": "UpdateSpaceFailed",
        "AddMemberFailed": "AddMemberFailed",
        "RemoveMemberFailed": "RemoveMemberFailed",
        "UpdateMemberPermissionsFailed": "UpdateMemberPermissionsFailed",
        "CreateRecordFailed": "CreateRecordFailed",
        "PutRecordFailed": "PutRecordFailed",
        "DeleteRecordFailed": "DeleteRecordFailed",
        "UploadBlobFailed": "UploadBlobFailed",
        "GetRepoFailed": "GetRepoFailed"
    ]

    /// Bounded allowlist of fixed diagnostic `NSError` domain categories.
    ///
    /// Arbitrary `NSError.domain` values and unfamiliar Swift error types are never
    /// copied into public logs; any domain outside this allowlist maps to `"unknown"`.
    private static let allowedNSErrorDomains: [String: String] = [
        NSCocoaErrorDomain: NSCocoaErrorDomain,
        NSURLErrorDomain: NSURLErrorDomain,
        NSPOSIXErrorDomain: NSPOSIXErrorDomain,
        NSOSStatusErrorDomain: NSOSStatusErrorDomain,
        NSMachErrorDomain: NSMachErrorDomain,
        "NSFileProviderErrorDomain": "NSFileProviderErrorDomain",
        "kCFErrorDomainCFNetwork": "kCFErrorDomainCFNetwork",
        "NSStreamSocketSSLErrorDomain": "NSStreamSocketSSLErrorDomain",
        "NSStreamSOCKSErrorDomain": "NSStreamSOCKSErrorDomain",
        "NSNetServicesErrorDomain": "NSNetServicesErrorDomain"
    ]

    static func sanitizedXRPCError(_ raw: String) -> String {
        allowedXRPCErrors[raw] ?? unknownCategory
    }

    static func sanitizedDomain(for error: Error, nsError: NSError) -> String {
        switch error {
        case is ATProtoXRPCError:
            return "ATProtoXRPCError"
        case is SpaceCredentialError:
            return "SpaceCredentialError"
        case is CancellationError:
            return "CancellationError"
        case is DecodingError:
            return "DecodingError"
        case is EncodingError:
            return "EncodingError"
        case is BackupError:
            return "BackupError"
        case is OpenSpaceError:
            return "OpenSpaceError"
        case is CreateSpaceError:
            return "CreateSpaceError"
        case is SpaceDeletionError:
            return "SpaceDeletionError"
        case is SpaceAdminError:
            return "SpaceAdminError"
        case is DriveSyncAuthError:
            return "DriveSyncAuthError"
        case is DriveOAuthError:
            return "DriveOAuthError"
        case is DriveKeychainError:
            return "DriveKeychainError"
        default:
            return allowedNSErrorDomains[nsError.domain] ?? unknownCategory
        }
    }
}

extension Error {
    /// Extracts structured, non-identifying metadata (allowlisted domain category,
    /// numeric code, and allowlisted XRPC/credential error categories) suitable for
    /// public `OSLog` fields.
    var redactedLogMetadata: LoggableErrorMetadata {
        if let xrpc = self as? ATProtoXRPCError {
            return LoggableErrorMetadata(
                domain: "ATProtoXRPCError",
                code: xrpc.statusCode,
                xrpcError: LoggableErrorMetadata.sanitizedXRPCError(xrpc.error),
                reason: nil
            )
        }

        let nsError = self as NSError
        let resolvedDomain = LoggableErrorMetadata.sanitizedDomain(for: self, nsError: nsError)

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
