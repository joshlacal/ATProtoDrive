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
    static let scope = "atproto space:*?authority=*&collection=*&manage=create&manage=update&manage=delete"

    static func namespace(for did: String) -> String {
        "atprotodrive.\(did)"
    }

    static func makePersonalStorage(
        for did: String,
        configStore: DriveSharedConfigStore = DriveSharedConfigStore()
    ) async throws -> SpaceDriveStorage {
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
        return try SpaceDriveStorage.personal(client: client, did: did)
    }

    static func makeTeamDriveStorage(
        spaceURI: String,
        groupDID: String,
        accountDID: String,
        configStore: DriveSharedConfigStore = DriveSharedConfigStore()
    ) async throws -> TeamDriveStorage {
        guard let record = configStore.loadAccounts().first(where: { $0.id == accountDID }) else {
            throw DriveSyncAuthError.accountNotFound
        }
        let ref = try SpaceRef(uriString: spaceURI)
        guard ref.spaceType == DriveV3GroupHost.teamDriveSpaceType, ref.spaceDID == groupDID else {
            throw DriveError.wrongPolicy
        }
        let isCAB = record.authMode == "cab"
        let client = try await ATProtoClient(
            oauthConfig: OAuthConfig(
                clientId: isCAB ? cabClientId : publicClientId,
                redirectUri: redirectUri,
                scope: scope
            ),
            namespace: namespace(for: accountDID),
            authMode: isCAB ? .cab(backendURL: cabBackendURL) : .publicOAuth,
            accessGroup: DriveSharedContainer.keychainAccessGroup,
            accountSelectionMode: .pinned(did: accountDID)
        )
        let (storedDID, _, _) = await client.getActiveAccountInfo()
        guard storedDID == accountDID else {
            throw DriveSyncAuthError.authenticationRequired
        }
        let calls = DriveV3ClientCalls(client: client, expectedDID: accountDID)
        return try TeamDriveStorage(space: ref, groupDID: groupDID, calls: calls)
    }

    static func isAuthError(_ error: Error) -> Bool {
        if let auth = error as? DriveSyncAuthError, auth == .authenticationRequired || auth == .accountNotFound {
            return true
        }
        if let drive = error as? DriveError, drive == .disconnected || drive == .accountChanged {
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
