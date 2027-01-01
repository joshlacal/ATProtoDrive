import Foundation

/// Canonical lifecycle state for every durable transfer job in ATProtoDrive.
public enum TransferState: String, Codable, Hashable, Sendable, CaseIterable {
    case queued
    case discovering
    case waitingForPermission
    case running
    case paused
    case verifying
    case completed
    case interrupted
    case cancelled
    case failed

    /// Whether the job is currently non-terminal and awaiting or executing work.
    public var isActive: Bool {
        switch self {
        case .queued, .discovering, .waitingForPermission, .running, .paused, .verifying:
            true
        case .completed, .interrupted, .cancelled, .failed:
            false
        }
    }

    /// Whether the job was actively in flight when the app terminated and must
    /// normalize to `.interrupted` on relaunch.
    public var requiresRelaunchNormalization: Bool {
        switch self {
        case .queued, .discovering, .running, .paused, .verifying:
            true
        case .waitingForPermission, .completed, .interrupted, .cancelled, .failed:
            false
        }
    }

    /// Whether the job is in a finished (non-active) state eligible for Clear Finished.
    public var isFinished: Bool {
        !isActive
    }

    /// Whether the job is disposable finished history (`.completed` or `.cancelled`)
    /// that can be automatically pruned under history retention limits without losing
    /// active or recoverable (`.failed` / `.interrupted`) work.
    public var isDisposableHistory: Bool {
        switch self {
        case .completed, .cancelled:
            true
        case .queued, .discovering, .waitingForPermission, .running, .paused, .verifying, .interrupted, .failed:
            false
        }
    }

    /// Whether the job state permits an explicit user retry.
    public var isRetryable: Bool {
        switch self {
        case .interrupted, .failed, .cancelled:
            true
        case .queued, .discovering, .waitingForPermission, .running, .paused, .verifying, .completed:
            false
        }
    }

    public var displayLabel: String {
        switch self {
        case .queued:
            "Queued"
        case .discovering:
            "Discovering"
        case .waitingForPermission:
            "Waiting for Permission"
        case .running:
            "Running"
        case .paused:
            "Paused"
        case .verifying:
            "Verifying"
        case .completed:
            "Completed"
        case .interrupted:
            "Interrupted"
        case .cancelled:
            "Cancelled"
        case .failed:
            "Failed"
        }
    }

    public var symbolName: String {
        switch self {
        case .queued:
            "clock"
        case .discovering:
            "magnifyingglass"
        case .waitingForPermission:
            "hand.raised"
        case .running:
            "arrow.down.circle"
        case .paused:
            "pause.circle"
        case .verifying:
            "checkmark.shield"
        case .completed:
            "checkmark.circle.fill"
        case .interrupted:
            "pause.circle.fill"
        case .cancelled:
            "xmark.circle.fill"
        case .failed:
            "exclamationmark.triangle.fill"
        }
    }

    public var phaseDescription: String {
        switch self {
        case .queued:
            "Waiting in queue"
        case .discovering:
            "Scanning items"
        case .waitingForPermission:
            "Waiting for permission"
        case .running:
            "Transferring"
        case .paused:
            "Paused"
        case .verifying:
            "Verifying integrity"
        case .completed:
            "Completed"
        case .interrupted:
            "Interrupted"
        case .cancelled:
            "Cancelled"
        case .failed:
            "Failed"
        }
    }
}

/// High-level category of a durable transfer job.
public enum TransferKind: String, Codable, Hashable, Sendable, CaseIterable {
    case blobDownload
    case blobPreview
    case backupExport
    case recordAttachment
    case custom

    public var displayLabel: String {
        switch self {
        case .blobDownload:
            "File Download"
        case .blobPreview:
            "File Preview"
        case .backupExport:
            "Backup Export"
        case .recordAttachment:
            "Record Attachment"
        case .custom:
            "Transfer"
        }
    }

    public var symbolName: String {
        switch self {
        case .blobDownload:
            "arrow.down.doc"
        case .blobPreview:
            "eye"
        case .backupExport:
            "externaldrive.badge.timemachine"
        case .recordAttachment:
            "paperclip"
        case .custom:
            "arrow.left.arrow.right"
        }
    }
}

/// Non-secret, codable description of a replayable Drive transfer operation.
///
/// Security invariant: `TransferRetryDescriptor` stores only plain filesystem paths,
/// account DIDs, Space URIs, and Drive item identifiers. It NEVER stores recovery codes,
/// OAuth tokens, DPoP keys, Space credentials, or security-scoped file bookmarks.
public enum TransferRetryDescriptor: Hashable, Codable, Sendable {
    case driveUpload(
        accountDID: String?,
        teamSpaceURI: String?,
        sourcePaths: [String],
        destinationFolderID: UUID?,
        replacingItemID: UUID?,
        starImported: Bool
    )
    case driveExport(
        accountDID: String?,
        teamSpaceURI: String?,
        itemIDs: [UUID],
        destinationDirectoryPath: String,
        versionID: UUID?
    )
    case driveOfflineSync(
        accountDID: String?,
        teamSpaceURI: String?,
        enable: Bool,
        preserve: Bool
    )
    case driveVerifyOffline(
        accountDID: String?,
        teamSpaceURI: String?
    )
    case driveFinderCompare(
        accountDID: String?,
        teamSpaceURI: String?,
        sourcePaths: [String],
        folderID: UUID?
    )
    case driveCopy(
        sourceAccountDID: String?,
        sourceTeamSpaceURI: String?,
        destinationAccountDID: String?,
        itemIDs: [UUID]
    )

    /// Local filesystem path that can be revealed in Finder for "Open Source", if applicable.
    public var sourceLocationPath: String? {
        switch self {
        case .driveUpload(_, _, let sourcePaths, _, _, _):
            return sourcePaths.first
        case .driveFinderCompare(_, _, let sourcePaths, _):
            return sourcePaths.first
        case .driveExport(_, _, _, let destinationDirectoryPath, _):
            return destinationDirectoryPath
        case .driveOfflineSync, .driveVerifyOffline, .driveCopy:
            return nil
        }
    }

    /// Account DID owning the source library, or `nil` for On My Mac.
    public var sourceAccountDID: String? {
        switch self {
        case .driveUpload(let accountDID, _, _, _, _, _),
             .driveExport(let accountDID, _, _, _, _),
             .driveOfflineSync(let accountDID, _, _, _),
             .driveVerifyOffline(let accountDID, _),
             .driveFinderCompare(let accountDID, _, _, _):
            return accountDID
        case .driveCopy(let sourceAccountDID, _, _, _):
            return sourceAccountDID
        }
    }

    /// Team Space URI owning the source library, if applicable.
    public var sourceTeamSpaceURI: String? {
        switch self {
        case .driveUpload(_, let teamSpaceURI, _, _, _, _),
             .driveExport(_, let teamSpaceURI, _, _, _),
             .driveOfflineSync(_, let teamSpaceURI, _, _),
             .driveVerifyOffline(_, let teamSpaceURI),
             .driveFinderCompare(_, let teamSpaceURI, _, _):
            return teamSpaceURI
        case .driveCopy(_, let sourceTeamSpaceURI, _, _):
            return sourceTeamSpaceURI
        }
    }
}

/// Bounded automatic retry policy for transient network and server failures.
public struct TransferRetryPolicy: Equatable, Sendable {
    public let maxAutomaticRetries: Int
    public let baseDelay: Duration
    public let maxDelay: Duration

    public static let `default` = TransferRetryPolicy(
        maxAutomaticRetries: 2,
        baseDelay: .milliseconds(500),
        maxDelay: .seconds(8)
    )

    public static let none = TransferRetryPolicy(
        maxAutomaticRetries: 0,
        baseDelay: .zero,
        maxDelay: .zero
    )

    public init(
        maxAutomaticRetries: Int = 2,
        baseDelay: Duration = .milliseconds(500),
        maxDelay: Duration = .seconds(8)
    ) {
        self.maxAutomaticRetries = max(0, maxAutomaticRetries)
        self.baseDelay = baseDelay
        self.maxDelay = maxDelay
    }

    /// Computes exponential backoff delay for a 1-based retry attempt (`attempt >= 1`).
    public func delay(forAttempt attempt: Int) -> Duration {
        guard attempt >= 1, baseDelay > .zero else { return .zero }
        let shift = min(attempt - 1, 10)
        let multiplier = 1 << shift
        let scaled = baseDelay * multiplier
        return min(scaled, maxDelay)
    }
}

/// Optional protocol implemented by errors that carry an HTTP status code so
/// `TransferQueue` can automatically retry HTTP 429 and 5xx responses.
public protocol TransferHTTPStatusError: Error {
    var transferHTTPStatusCode: Int? { get }
}

/// Durable metadata record for a transfer job.
///
/// Security invariant: `TransferJobRecord` persists only scalar metadata, progress counters,
/// local destination paths, required account DIDs, non-secret retry descriptors, and redacted
/// error summaries. It NEVER persists OAuth tokens, DPoP keys, Space credentials, recovery codes,
/// security-scoped file bookmarks, network clients, or record bodies.
public struct TransferJobRecord: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public let kind: TransferKind
    public var title: String
    public var subtitle: String?
    public var state: TransferState
    public var requiredAccountDIDs: Set<String>
    public var bytesCompleted: Int64
    public var totalBytes: Int64?
    public var destinationPath: String?
    public var errorMessage: String?
    public let createdAt: Date
    public var updatedAt: Date
    public var priorityOrder: Int?
    public var phaseDescription: String?
    public var itemsCompleted: Int?
    public var totalItems: Int?
    public var retryDescriptor: TransferRetryDescriptor?

    public init(
        id: UUID = UUID(),
        kind: TransferKind,
        title: String,
        subtitle: String? = nil,
        state: TransferState = .queued,
        requiredAccountDIDs: Set<String> = [],
        bytesCompleted: Int64 = 0,
        totalBytes: Int64? = nil,
        destinationPath: String? = nil,
        errorMessage: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        priorityOrder: Int? = nil,
        phaseDescription: String? = nil,
        itemsCompleted: Int? = nil,
        totalItems: Int? = nil,
        retryDescriptor: TransferRetryDescriptor? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.state = state
        self.requiredAccountDIDs = requiredAccountDIDs
        self.bytesCompleted = bytesCompleted
        self.totalBytes = totalBytes
        self.destinationPath = destinationPath
        self.errorMessage = errorMessage
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.priorityOrder = priorityOrder
        self.phaseDescription = phaseDescription
        self.itemsCompleted = itemsCompleted
        self.totalItems = totalItems
        self.retryDescriptor = retryDescriptor
    }

    public var fractionCompleted: Double? {
        guard let totalBytes, totalBytes > 0 else { return nil }
        return min(1.0, max(0.0, Double(bytesCompleted) / Double(totalBytes)))
    }

    public var destinationURL: URL? {
        destinationPath.map { URL(fileURLWithPath: $0) }
    }

    public var effectivePhaseLabel: String {
        if state.isActive && state != .paused, let phaseDescription {
            let trimmed = phaseDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return state.displayLabel
    }

    public var itemProgressLabel: String? {
        if let totalItems, totalItems > 0 {
            let completed = min(max(0, itemsCompleted ?? 0), totalItems)
            let unit = totalItems == 1 ? "item" : "items"
            if state == .completed {
                return "\(totalItems) \(unit)"
            }
            return "\(completed) of \(totalItems) \(unit)"
        }
        if let itemsCompleted, itemsCompleted > 0 {
            let unit = itemsCompleted == 1 ? "item" : "items"
            return "\(itemsCompleted) \(unit)"
        }
        return nil
    }

    public var isRelaunchInterrupted: Bool {
        state == .interrupted && errorMessage == TransferStore.relaunchInterruptionMessage
    }

    public var isAccountRemovalInterrupted: Bool {
        state == .interrupted && errorMessage == TransferQueue.accountRemovalInterruptionMessage
    }
}

/// Live, non-persisted transfer telemetry for an in-flight job.
public struct TransferTelemetry: Hashable, Sendable {
    public let bytesPerSecond: Double?
    public let estimatedSecondsRemaining: TimeInterval?

    public init(
        bytesPerSecond: Double? = nil,
        estimatedSecondsRemaining: TimeInterval? = nil
    ) {
        self.bytesPerSecond = bytesPerSecond
        self.estimatedSecondsRemaining = estimatedSecondsRemaining
    }

    public var formattedThroughput: String? {
        guard let bytesPerSecond, bytesPerSecond.isFinite, bytesPerSecond > 0 else { return nil }
        let formatted = ByteCountFormatter.string(
            fromByteCount: Int64(bytesPerSecond.rounded()),
            countStyle: .file
        )
        return "\(formatted)/s"
    }

    public var formattedETA: String? {
        guard let estimatedSecondsRemaining,
              estimatedSecondsRemaining.isFinite,
              estimatedSecondsRemaining >= 0 else { return nil }
        let totalSeconds = Int(estimatedSecondsRemaining.rounded())
        let hours = totalSeconds / 3_600
        let minutes = (totalSeconds % 3_600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }
}

/// Receipt returned by `TransferQueue.markAccountsUnavailable(_:)` after every matching
/// in-flight job has been cancelled, fenced, transitioned to `.interrupted`, and durably saved.
public struct TransferAccountParkingReceipt: Hashable, Sendable {
    public let accountDIDs: Set<String>
    public let parkedJobIDs: [UUID]
    public let parkedAt: Date

    public init(
        accountDIDs: Set<String>,
        parkedJobIDs: [UUID],
        parkedAt: Date = Date()
    ) {
        self.accountDIDs = accountDIDs
        self.parkedJobIDs = parkedJobIDs
        self.parkedAt = parkedAt
    }
}
