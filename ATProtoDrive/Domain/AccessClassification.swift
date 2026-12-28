import Foundation

public indirect enum AccessClassification: Hashable, Codable, Sendable {
    case publicRepository(did: String)
    case permissionedSpace(spaceURI: String, writerDID: String)
    case privateAppState(provider: String, accountDID: String)
    case localBackup(backupID: UUID, original: AccessClassification)

    /// Returns `true` when local storage for this classification must enforce
    /// `0o700`/`0o600` permissions and `isExcludedFromBackup = true`.
    public var requiresPrivateStorage: Bool {
        switch self {
        case .publicRepository:
            return false
        case .permissionedSpace, .privateAppState:
            return true
        case .localBackup(_, let original):
            return original.requiresPrivateStorage
        }
    }
}
