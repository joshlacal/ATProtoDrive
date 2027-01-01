import Foundation
import Petrel

/// Permanently deletes an account's own My Drive, for an owner who has lost its recovery code.
/// Every step can be repeated.
public struct DriveStartOver: Sendable {
    /// Every Space that has held this account's My Drive. One left behind could bring the lock back.
    public let spaces: [SpaceRef]
    public let vaultStore: any DriveVaultKeyStore
    public let marks: any DriveV3MarkStore
    public let exists: @Sendable (SpaceRef) async throws -> Bool
    public let delete: @Sendable (SpaceRef) async throws -> Void
    /// Outlives a quit, so that this Mac does not go on expecting a drive that is gone.
    public let isPending: @Sendable () -> Bool
    public let setPending: @Sendable (Bool) -> Void

    public init(
        owner: String, spaces: [SpaceRef], vaultStore: any DriveVaultKeyStore, marks: any DriveV3MarkStore,
        exists: @escaping @Sendable (SpaceRef) async throws -> Bool,
        delete: @escaping @Sendable (SpaceRef) async throws -> Void,
        isPending: @escaping @Sendable () -> Bool, setPending: @escaping @Sendable (Bool) -> Void
    ) throws {
        guard !spaces.isEmpty, spaces.allSatisfy({
            $0.spaceDID == owner && $0.spaceType == SpaceDriveStorage.personalType
        }) else { throw DriveError.readOnly }
        self.spaces = spaces
        self.vaultStore = vaultStore
        self.marks = marks
        self.exists = exists
        self.delete = delete
        self.isPending = isPending
        self.setPending = setPending
    }

    public func run() async throws {
        setPending(true)
        for space in spaces {
            try Task.checkCancellation()
            if try await exists(space) {
                do {
                    try await delete(space)
                } catch let error as any DriveV3ServerError where error.name == "SpaceNotFound" {}
                // Forgetting a drive that is still there would drop its protection against rollback.
                guard try await !exists(space) else { throw DriveError.unsupportedServer }
            }
            try forget(space)
        }
        setPending(false)
    }

    /// Finishes an interrupted run. Deletes nothing: only forgets what the server says is gone.
    public func finishIfInterrupted() async throws {
        guard isPending() else { return }
        for space in spaces where try await !exists(space) { try forget(space) }
        setPending(false)
    }

    private func forget(_ space: SpaceRef) throws {
        let uri = space.uriString()
        try vaultStore.removeRecoveryCode(for: uri)
        try vaultStore.setRotationStage(nil, for: uri)
        try marks.setMark(nil, for: uri)
        try vaultStore.setVaultState(nil, for: uri)
    }

    /// Whether the owner typed the name of the account whose drive goes.
    public static func confirms(_ typed: String, handle: String) -> Bool {
        func name(_ text: String) -> String {
            let text = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return text.hasPrefix("@") ? String(text.dropFirst()) : text
        }
        return !name(handle).isEmpty && name(typed) == name(handle)
    }
}
