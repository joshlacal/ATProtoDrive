import Foundation
import Observation

/// The library owns storage and publishes invalidations. Navigation and selection
/// stay in their own window. Sign-in is never required to recover to this Mac.
@MainActor @Observable
final class DriveLibrary {
    let disk: DiskDriveStorage
    let backups: DriveBackupShelf
    private(set) var backupGeneration = 0
    private let offlineRoot: URL
    @ObservationIgnored private var replicas: [String: DriveReplica] = [:]
    private(set) var changes: [String: Int] = [:]
    let isSample: Bool

    #if DEBUG
    // Consumed once per temporary library. Opening a new window or refreshing
    // a sample must not bring back a sheet the reviewer dismissed.
    enum SampleDocument: String { case editor, inspector, comparison, move }
    @ObservationIgnored var sampleDocument: SampleDocument?
    #endif

    init(root: URL = DiskDriveStorage.liveRoot(), isSample: Bool = false) {
        disk = DiskDriveStorage(root: root)
        backups = DriveBackupShelf(root: root.appending(path: "Encrypted Backups", directoryHint: .isDirectory))
        offlineRoot = root.appending(path: "Offline", directoryHint: .isDirectory)
        self.isSample = isSample
    }

    func replica(for accountID: String) -> DriveReplica {
        if let current = replicas[accountID] { return current }
        let replica = DriveReplica(root: offlineRoot, account: accountID)
        replicas[accountID] = replica
        return replica
    }

    func replica(forTeamSpaceURI spaceURI: String) -> DriveReplica {
        replica(for: TeamDriveMetadata.replicaKey(for: spaceURI))
    }

    func changed(_ accountID: String? = nil) {
        changes[accountID ?? "local", default: 0] += 1
    }

    func backupsChanged() { backupGeneration += 1 }

    func token(_ accountID: String?) -> Int { changes[accountID ?? "local"] ?? 0 }
}

private actor DriveOutcome<Value: Sendable> {
    private var result: Result<Value, any Error>?

    func set(_ outcome: Result<Value, any Error>) { result = outcome }

    func value() throws -> Value {
        guard let result else { throw CancellationError() }
        return try result.get()
    }
}

extension TransferQueue {
    /// Use the existing account-parking fence, cancellation and Activity view for
    /// file operations. A retry needs a fresh catalog and user-selected access.
    @MainActor
    func driveOperation<Value: Sendable>(
        _ title: String, accounts: Set<String> = [], kind: TransferKind = .custom,
        recordDestination: Bool = false, onStart: (UUID) -> Void = { _ in },
        perform: @escaping @Sendable (@escaping DriveProgress) async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        let result = DriveOutcome<Value>()
        let id = enqueueAndRun(kind: kind, title: title, requiredAccountDIDs: accounts, allowRetry: false) { report in
            do {
                report(.running, 0, nil)
                let value = try await perform { count, total in report(.running, count, total) }
                try Task.checkCancellation()
                await result.set(.success(value))
                // Temporary inputs (for example a downloaded archive) are never destinations.
                return recordDestination ? value as? URL : nil
            } catch {
                await result.set(.failure(error))
                throw error
            }
        }
        onStart(id)
        await withTaskCancellationHandler {
            await waitForJob(id: id)
        } onCancel: {
            Task { @MainActor in self.cancel(jobID: id) }
        }
        try Task.checkCancellation()
        if let state = job(id: id)?.state, state == .cancelled || state == .interrupted { throw CancellationError() }
        return try await result.value()
    }
}
