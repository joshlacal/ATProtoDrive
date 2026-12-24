import Foundation
import Petrel

enum DriveSyncAuthError: LocalizedError, Equatable, Sendable {
    case accountNotFound
    case authenticationRequired

    var errorDescription: String? {
        switch self {
        case .accountNotFound:
            "This account is not connected to ATProtoDrive."
        case .authenticationRequired:
            "Open ATProtoDrive to reconnect this account."
        }
    }
}

/// Constructs pinned `ATProtoClient` instances inside the File Provider extension
/// and background sync agent using the shared Keychain access group.
enum DriveSharedAuthClient {
    static let cabClientId = "https://atprotodrive.catbird.blue/oauth-client-metadata.json"
    static let publicClientId = "https://atprotodrive.catbird.blue/public-client-metadata.json"
    static let cabBackendURL = URL(string: "https://atprotodrive.catbird.blue")!
    static let redirectUri = "blue.catbird.atprotodrive:/callback"
    /// Every sign-in asks for this. Both client metadata documents must list all of it, or servers refuse the sign-in.
    static let scope = "atproto space:*?authority=*&collection=*&manage=create&manage=update&manage=delete blob:application/octet-stream"

    /// Whether these granted scopes let Drive upload files.
    static func canUpload(_ granted: Set<String>) -> Bool {
        ATProtoScopeSet(rawScopes: granted).allowsBlob(.init(mime: "application/octet-stream"))
    }

    static func namespace(for did: String) -> String {
        "atprotodrive.\(did)"
    }

    /// The account's drive, in whichever format it has. When the server's limit is reached this storage stops
    /// instead of waiting, because its callers hold a lock that other processes need.
    static func makePersonalStorage(
        for did: String,
        replica: DriveReplica,
        configStore: DriveSharedConfigStore = DriveSharedConfigStore()
    ) async throws -> any DriveCloudStorage {
        guard let record = configStore.loadAccounts().first(where: { $0.id == did }) else {
            throw DriveSyncAuthError.accountNotFound
        }
        let isCAB = record.authMode == "cab"
        let client = try await ATProtoClient(
            oauthConfig: OAuthConfig(
                clientId: isCAB ? cabClientId : publicClientId,
                redirectUri: redirectUri,
                scope: scope
            ),
            namespace: namespace(for: did),
            authMode: isCAB ? .cab(backendURL: cabBackendURL) : .publicOAuth,
            accessGroup: DriveSharedContainer.keychainAccessGroup,
            accountSelectionMode: .pinned(did: did)
        )
        let (storedDID, _, _) = await client.getActiveAccountInfo()
        guard storedDID == did else {
            throw DriveSyncAuthError.authenticationRequired
        }
        let location = try await DriveLocator.live(client: client, did: did)
            .locate(hasCurrentCopy: replica.copiesCurrentDrive())
        if location == .current { return try SpaceDriveStorage.personal(client: client, did: did) }
        return try DriveV3Storage.personal(client: client, did: did, replica: replica, policy: .stop)
    }

    static func isAuthError(_ error: Error) -> Bool {
        if let auth = error as? DriveSyncAuthError, auth == .authenticationRequired || auth == .accountNotFound {
            return true
        }
        if let drive = error as? DriveError, [.disconnected, .accountChanged, .uploadPermissionMissing].contains(drive) {
            return true
        }
        if let petrelAuth = error as? AuthError {
            switch petrelAuth {
            case .noActiveAccount, .tokenRefreshFailed, .invalidCredentials, .authorizationFailed:
                return true
            default:
                return false
            }
        }
        return false
    }

    static func isNetworkUnreachableError(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .timedOut,
                 .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
                 .internationalRoamingOff, .dataNotAllowed:
                return true
            default:
                return false
            }
        }
        if let posix = error as? POSIXError {
            switch posix.code {
            case .ENETDOWN, .ENETUNREACH, .ENETRESET, .ECONNABORTED, .ECONNRESET, .ETIMEDOUT, .EHOSTDOWN, .EHOSTUNREACH:
                return true
            default:
                return false
            }
        }
        return false
    }
}
