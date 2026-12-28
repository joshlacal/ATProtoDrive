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
        }
    }
}

/// Single source of truth for ATProtoDrive OAuth client metadata, redirect URI,
/// narrowed Drive Space scopes, and URL validation across the main app,
/// File Provider extension, and background sync agent.
///
/// Note: Any change to `scope` must be coordinated with the hosted client metadata JSON
/// documents at `oauth-client-metadata.json` and `public-client-metadata.json` before shipping.
public enum DriveOAuthConfiguration: Sendable {
    public static let cabClientId = "https://atprotodrive.catbird.blue/oauth-client-metadata.json"
    public static let publicClientId = "https://atprotodrive.catbird.blue/public-client-metadata.json"
    public static let cabBackendURL = URL(string: "https://atprotodrive.catbird.blue")!

    public static let callbackScheme = "blue.catbird.atprotodrive"
    public static let callbackPath = "/callback"
    public static let redirectUri = "\(callbackScheme):\(callbackPath)"

    /// Maximum lifetime of an incomplete interactive login state token.
    public static let pendingLoginTTL: TimeInterval = 600

    /// ATProtoDrive Space types used for personal libraries and shared copies.
    public static let driveSpaceTypes: [String] = [
        "blue.catbird.drive.library",
        "blue.catbird.drive.share",
    ]

    /// Record collections stored inside ATProtoDrive Spaces.
    public static let driveCollections: [String] = [
        "blue.catbird.drive.vault",
        "blue.catbird.drive.revision",
        "blue.catbird.drive.block",
    ]

    /// Builds a least-privilege Space scope token restricted to a single Drive Space type
    /// and ATProtoDrive's Drive record collections.
    public static func driveSpaceScope(for spaceType: String) -> String {
        let collectionParams = driveCollections
            .map { "collection=\($0)" }
            .joined(separator: "&")
        return "space:\(spaceType)?authority=*&\(collectionParams)&manage=create&manage=update&manage=delete"
    }

    /// Blob upload scope required for uploading encrypted Drive files.
    public static let blobScope = "blob:application/octet-stream"

    /// Ordered list of least-privilege OAuth scopes requested by ATProtoDrive.
    public static let requestedScopes: [String] =
        ["atproto"] + driveSpaceTypes.map { driveSpaceScope(for: $0) } + [blobScope]

    /// Space-delimited OAuth scope string shared across the app, File Provider, and sync agent.
    public static let scope: String = requestedScopes.joined(separator: " ")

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
}
