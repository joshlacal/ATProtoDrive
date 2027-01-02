import DriveCore
import Foundation

public enum BrowserFailure: Error, LocalizedError, Equatable, Sendable {
    case offline
    case rateLimited(retryAfter: Date?)
    case authorizationRefused
    case notFound(resource: String)
    case http(endpoint: String, statusCode: Int)
    case decodeFailure(endpoint: String, statusCode: Int)
    case invalidIdentifier(String)
    case identityMismatch(expected: String, actual: String)
    case invalidDIDDocument(String)
    case unsupported(String)
    case transport(String)

    /// Short, calm title suitable for macOS banners, sheets, and status popovers.
    public var displayTitle: String {
        switch self {
        case .offline:
            return "You’re Offline"
        case .rateLimited:
            return "Server Asked to Slow Down"
        case .authorizationRefused:
            return "Account Reconnection Needed"
        case .notFound:
            return "Item Not Found"
        case .http(_, let statusCode):
            switch statusCode {
            case 401:
                return "Account Reconnection Needed"
            case 403:
                return "Permission Denied"
            case 404:
                return "Not Found on Server"
            case 408, 504:
                return "Server Timed Out"
            case 413, 507:
                return "Storage Limit Reached"
            case 429:
                return "Server Asked to Slow Down"
            case 500 ... 599:
                return "Server Temporarily Unavailable"
            default:
                return "Server Request Failed"
            }
        case .decodeFailure:
            return "Unexpected Server Response"
        case .invalidIdentifier:
            return "Invalid Handle or Identifier"
        case .identityMismatch:
            return "Account Identity Mismatch"
        case .invalidDIDDocument:
            return "Account Directory Record Invalid"
        case .unsupported(let feature):
            if Self.mentionsVaultLock(feature) {
                return "Vault Locked"
            }
            if Self.mentionsQuota(feature) {
                return "Storage Limit Reached"
            }
            return "Not Supported by Server"
        case .transport:
            return "Connection Interrupted"
        }
    }

    public var errorDescription: String? {
        switch self {
        case .offline:
            return "You’re offline. Check your network connection and try again."
        case .rateLimited(let retryAfter):
            if let retryAfter {
                return "The server asked ATProtoDrive to wait before trying again (retry after \(Self.formattedRetryTime(retryAfter)))."
            }
            return "The server asked ATProtoDrive to wait. Try again in a moment."
        case .authorizationRefused:
            return "Permission was declined or your session expired. Reconnect this account and try again."
        case .notFound(let resource):
            return "Could not find \(Self.sanitizedEndpointOrLabel(resource))."
        case .http(let endpoint, let statusCode):
            let label = Self.sanitizedEndpointOrLabel(endpoint)
            switch statusCode {
            case 401:
                return "Authentication is required by \(label) (HTTP 401). Reconnect this account and try again."
            case 403:
                return "Access was denied by \(label) (HTTP 403)."
            case 404:
                return "The requested item was not found on \(label) (HTTP 404)."
            case 408, 504:
                return "\(label) timed out while responding (HTTP \(statusCode))."
            case 413, 507:
                return "\(label) reported a storage or size limit (HTTP \(statusCode))."
            case 429:
                return "\(label) asked ATProtoDrive to slow down (HTTP 429). Try again in a moment."
            case 500 ... 599:
                return "\(label) is temporarily unavailable (HTTP \(statusCode))."
            default:
                return "\(label) could not complete the request (HTTP \(statusCode))."
            }
        case .decodeFailure(let endpoint, let statusCode):
            let label = Self.sanitizedEndpointOrLabel(endpoint)
            return "Received an unexpected response from \(label) (HTTP \(statusCode))."
        case .invalidIdentifier(let identifier):
            return "“\(identifier)” is not a valid handle or decentralized identifier (DID)."
        case .identityMismatch(let expected, let actual):
            return "Identity mismatch: expected \(expected), but the server returned \(actual)."
        case .invalidDIDDocument(let reason):
            return "The account’s DID document is invalid: \(reason)"
        case .unsupported(let feature):
            return feature.hasSuffix(".") ? feature : "Not supported: \(feature)"
        case .transport(let summary):
            return "Connection problem (\(summary)). Check your network and try again."
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .offline:
            return "Reconnect to the internet, then refresh or retry. Any offline Drive files stay available on this Mac."
        case .rateLimited:
            return "Wait briefly and try again. ATProtoDrive will not lose your local changes."
        case .authorizationRefused:
            return "Open Account Settings and choose Reconnect Account to sign in again."
        case .notFound:
            return "Refresh the view to make sure the item or record still exists on the server."
        case .http(_, let statusCode):
            switch statusCode {
            case 401:
                return "Open Account Settings and choose Reconnect Account to refresh your session."
            case 403:
                return "Check that this account has permission for the repository or Space, or reconnect to refresh OAuth scopes."
            case 404:
                return "Verify the identifier or refresh to pick up changes made on another device."
            case 408, 500 ... 599:
                return "Wait a moment and try again. If the problem continues, check your server status in Account Settings."
            case 413, 507:
                return "Free space on your account server or empty Trash before retrying."
            case 429:
                return "Wait briefly and try again."
            default:
                return "Try again in a moment, or check Server & Account Diagnostics if the problem persists."
            }
        case .decodeFailure:
            return "Try refreshing. If this persists, confirm your server runs a compatible AT Protocol version."
        case .invalidIdentifier:
            return "Enter a full handle (such as alice.bsky.social) or a DID starting with did:."
        case .identityMismatch:
            return "Reconnect this account to verify your session identity."
        case .invalidDIDDocument:
            return "Check the account’s DID directory record and #atproto_pds service entry in Account Settings."
        case .unsupported(let feature):
            if Self.mentionsVaultLock(feature) {
                return "Enter your 40-character recovery code in My Drive to unlock this Mac."
            }
            if Self.mentionsQuota(feature) {
                return "Free space on the destination disk or account server, then try again."
            }
            return "Check Server & Account Diagnostics to confirm which Spaces capabilities your server advertises."
        case .transport:
            return "Check your network connection or firewall settings and try again."
        }
    }

    /// True when retrying the same operation later is likely to succeed without user re-configuration.
    public var isRetryable: Bool {
        switch self {
        case .offline, .rateLimited, .transport:
            return true
        case .http(_, let statusCode):
            return statusCode == 408
                || statusCode == 429
                || ((500 ... 599).contains(statusCode) && statusCode != 501 && statusCode != 507)
        case .authorizationRefused, .notFound, .decodeFailure, .invalidIdentifier,
             .identityMismatch, .invalidDIDDocument, .unsupported:
            return false
        }
    }

    /// True when the user should reconnect their account via OAuth.
    public var requiresReauthentication: Bool {
        switch self {
        case .authorizationRefused:
            return true
        case .http(_, let statusCode):
            return statusCode == 401
        default:
            return false
        }
    }

    /// True when the failure reflects a storage quota or payload size limit.
    public var isQuotaFailure: Bool {
        switch self {
        case .http(_, let statusCode):
            return statusCode == 413 || statusCode == 507
        case .unsupported(let feature):
            return Self.mentionsQuota(feature)
        default:
            return false
        }
    }

    /// True when the failure is due to missing authentication or insufficient permissions.
    public var isPermissionFailure: Bool {
        switch self {
        case .authorizationRefused:
            return true
        case .http(_, let statusCode):
            return statusCode == 401 || statusCode == 403
        default:
            return false
        }
    }

    private static func formattedRetryTime(_ date: Date) -> String {
        date.formatted(
            date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated,
            time: .shortened
        )
    }

    private static func sanitizedEndpointOrLabel(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "the server" }
        if var components = URLComponents(string: trimmed),
           let scheme = components.scheme?.lowercased(),
           scheme == "http" || scheme == "https",
           let host = components.host, !host.isEmpty {
            components.user = nil
            components.password = nil
            components.query = nil
            components.fragment = nil
            let cleanPath = components.path
            if cleanPath.isEmpty || cleanPath == "/" {
                return host
            }
            return "\(host)\(cleanPath)"
        }
        if let queryStart = trimmed.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            let prefix = String(trimmed[..<queryStart])
            return prefix.isEmpty ? "the server" : prefix
        }
        return trimmed
    }

    private static func mentionsVaultLock(_ text: String) -> Bool {
        text.localizedStandardContains("locked") || text.localizedStandardContains("recovery code")
    }

    private static func mentionsQuota(_ text: String) -> Bool {
        text.localizedStandardContains("storage")
            || text.localizedStandardContains("quota")
            || text.localizedStandardContains("free space")
            || text.localizedStandardContains("disk space")
    }
}

public extension BrowserFailure {
    static func normalize(_ error: any Error) -> BrowserFailure {
        if let failure = error as? BrowserFailure { return failure }

        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff:
                return .offline
            case .timedOut:
                return .transport("Request timed out")
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                return .transport("Server unreachable")
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot:
                return .transport("Secure connection failed")
            case .userAuthenticationRequired:
                return .authorizationRefused
            default:
                return .transport("Network error (\(urlError.code.rawValue))")
            }
        }

        if let posix = error as? POSIXError {
            switch posix.code {
            case .ENETDOWN, .ENETUNREACH, .ENETRESET, .EHOSTUNREACH, .ECONNABORTED, .ECONNRESET:
                return .offline
            case .ETIMEDOUT:
                return .transport("Request timed out")
            default:
                break
            }
        }

        if let driveError = error as? DriveError {
            switch driveError {
            case .offline:
                return .offline
            case .paused(let until):
                return .rateLimited(retryAfter: until)
            case .disconnected, .accountChanged, .uploadPermissionMissing, .readOnly:
                return .authorizationRefused
            case .missing:
                return .notFound(resource: "item")
            case .vaultLocked, .vaultMissing, .storageFull, .unsupportedServer, .insufficientDiskSpace:
                return .unsupported(driveError.errorDescription ?? String(describing: driveError))
            default:
                return .transport(String(describing: type(of: error)))
            }
        }

        if let syncAuthError = error as? DriveSyncAuthError {
            switch syncAuthError {
            case .accountNotFound, .authenticationRequired:
                return .authorizationRefused
            }
        }

        return .transport(String(describing: type(of: error)))
    }
}
