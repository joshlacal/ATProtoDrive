//
//  DriveOAuthConfiguration.swift
//  ATProtoDrive
//

import Foundation

/// Errors raised while validating OAuth URLs, pending login state, or interactive sessions.
public enum DriveOAuthError: LocalizedError, Equatable, Sendable {
    case invalidAuthorizationURL
    case invalidCallbackScheme
    case invalidCallbackPath
    case missingCallbackState
    case unknownPendingLogin
    case expiredPendingLogin
    case userCancelled
    case sessionStartFailed
    case missingCallbackURL
    case authorizationError(code: String, description: String?)

    public var errorDescription: String? {
        switch self {
        case .invalidAuthorizationURL:
            return "The server returned an invalid OAuth authorization URL. Only HTTPS authorization URLs with a valid host are allowed."
        case .invalidCallbackScheme:
            return "The OAuth callback URL did not match ATProtoDrive's expected callback scheme."
        case .invalidCallbackPath:
            return "The OAuth callback URL did not match ATProtoDrive's expected callback path."
        case .missingCallbackState:
            return "The OAuth callback URL is missing the required state parameter."
        case .unknownPendingLogin:
            return "The OAuth callback does not match any active sign-in attempt."
        case .expiredPendingLogin:
            return "This sign-in attempt expired before completion. Please try signing in again."
        case .userCancelled:
            return "Sign-in was canceled."
        case .sessionStartFailed:
            return "Could not start the system authentication session."
        case .missingCallbackURL:
            return "The authentication session finished without returning a callback URL."
        case .authorizationError(let code, let description):
            if let description, !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "Authorization failed (\(code)): \(description)"
            }
            return "Authorization failed (\(code)). Please try signing in again."
        }
    }
}

/// Single source of truth for ATProtoDrive OAuth client metadata, redirect URI,
/// OAuth scopes, and URL validation across the main app,
/// File Provider extension, and background sync agent.
///
/// Note: `scope` MUST remain byte-for-byte synchronized with the hosted client metadata JSON
/// documents at `oauth-client-metadata.json` and `public-client-metadata.json` (and must retain
/// `blob:application/octet-stream` and `space:*` for Storage v3, Team Drives, and Spaces).
public enum DriveOAuthConfiguration: Sendable {
    public static let cabClientId = "https://atprotodrive.catbird.blue/oauth-client-metadata.json"
    public static let publicClientId = "https://atprotodrive.catbird.blue/public-client-metadata.json"
    public static let cabBackendURL = URL(string: "https://atprotodrive.catbird.blue")!

    public static let callbackScheme = "blue.catbird.atprotodrive"
    public static let callbackPath = "/callback"
    public static let redirectUri = "\(callbackScheme):\(callbackPath)"

    /// Maximum lifetime of an incomplete interactive login state token.
    public static let pendingLoginTTL: TimeInterval = 600

    /// Space scope synchronized with hosted client metadata (covers Storage v1/v2/v3, Team Drives, and Spaces).
    public static let spaceScope = "space:*?authority=*&collection=*&manage=create&manage=update&manage=delete"

    /// Blob upload scope required for uploading encrypted Drive files.
    public static let blobScope = "blob:application/octet-stream"

    /// Ordered list of OAuth scopes requested by ATProtoDrive.
    public static let requestedScopes: [String] = ["atproto", spaceScope, blobScope]

    /// Space-delimited OAuth scope string shared across the app, File Provider, and sync agent.
    public static let scope = "atproto space:*?authority=*&collection=*&manage=create&manage=update&manage=delete blob:application/octet-stream"

    public static func namespace(for did: String) -> String {
        "atprotodrive.\(did)"
    }

    /// Validates an outbound OAuth authorization URL before presenting `ASWebAuthenticationSession`.
    /// Requires an `https` scheme (case-insensitive) and a non-empty host.
    @discardableResult
    public static func validateAuthorizationURL(_ url: URL) throws -> URL {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme,
              scheme.caseInsensitiveCompare("https") == .orderedSame,
              let host = components.host,
              !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DriveOAuthError.invalidAuthorizationURL
        }
        return url
    }

    /// Validates an inbound OAuth callback URL against ATProtoDrive's exact scheme and path,
    /// returning the required non-empty `state` query parameter.
    public static func validateCallbackURL(_ url: URL) throws -> String {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme,
              scheme.caseInsensitiveCompare(callbackScheme) == .orderedSame else {
            throw DriveOAuthError.invalidCallbackScheme
        }

        let host = components.host ?? ""
        guard host.isEmpty, components.path == callbackPath else {
            throw DriveOAuthError.invalidCallbackPath
        }

        guard let state = components.queryItems?.first(where: { $0.name == "state" })?.value,
              !state.isEmpty else {
            throw DriveOAuthError.missingCallbackState
        }

        return state
    }

    /// Inspects an OAuth callback URL for server-reported error parameters (`error` / `error_description`).
    public static func callbackError(from url: URL) -> DriveOAuthError? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let errorCode = components.queryItems?.first(where: { $0.name == "error" })?.value,
              !errorCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        let normalizedCode = errorCode.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalizedCode.caseInsensitiveCompare("access_denied") == .orderedSame {
            return .userCancelled
        }

        let description = components.queryItems?
            .first(where: { $0.name == "error_description" })?
            .value?
            .replacingOccurrences(of: "+", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return .authorizationError(code: normalizedCode, description: description)
    }
}
