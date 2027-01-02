import DriveCore
import Foundation

/// Capacity errors thrown by `TransferStore.save(_:)` before overwriting persisted state.
public enum TransferStoreError: LocalizedError, Equatable, Sendable {
    case recordLimitExceeded(count: Int, limit: Int)
    case payloadSizeLimitExceeded(byteCount: Int, limit: Int)

    public var errorDescription: String? {
        switch self {
        case let .recordLimitExceeded(count, limit):
            return "Transfer history capacity exceeded (\(count) records; limit \(limit)). Clear finished or interrupted transfers before persisting more."
        case let .payloadSizeLimitExceeded(byteCount, limit):
            return "Transfer history size limit exceeded (\(byteCount) bytes; limit \(limit) bytes). Clear finished or interrupted transfers before persisting more."
        }
    }
}

/// Atomic JSON persistence for durable `TransferJobRecord` history.
///
/// Stores metadata-only records at a configurable `fileURL` (defaulting to
/// `Application Support/ATProtoDrive/transfers.json`). On relaunch, previously
/// in-flight jobs (`queued`, `discovering`, `running`, `verifying`) normalize to
/// `.interrupted` so stale active states never hang across app restarts.
public struct TransferStore: Sendable {
    public typealias DataReader = @Sendable (URL) throws -> Data?
    public typealias AtomicDataWriter = @Sendable (Data, URL) throws -> Void

    public struct LoadResult: Hashable, Sendable {
        public let records: [TransferJobRecord]
        public let normalizedInFlight: Bool

        public init(records: [TransferJobRecord], normalizedInFlight: Bool) {
            self.records = records
            self.normalizedInFlight = normalizedInFlight
        }
    }

    public static let relaunchInterruptionMessage =
        "Interrupted because ATProtoDrive closed before the transfer finished."
    public static let maximumFileBytes = 4 * 1024 * 1024
    public static let defaultMaxPersistedRecordCount = 2_000
    public static let defaultMaxPersistedBytes = maximumFileBytes

    public let fileURL: URL
    public let maxPersistedRecordCount: Int
    public let maxPersistedBytes: Int
    private let readData: DataReader
    private let writeData: AtomicDataWriter

    public init(
        fileURL: URL = TransferStore.defaultFileURL(),
        maxPersistedRecordCount: Int = TransferStore.defaultMaxPersistedRecordCount,
        maxPersistedBytes: Int = TransferStore.defaultMaxPersistedBytes,
        readData: @escaping DataReader = TransferStore.defaultReadData,
        writeData: @escaping AtomicDataWriter = TransferStore.defaultWriteData
    ) {
        self.fileURL = fileURL
        self.maxPersistedRecordCount = max(0, maxPersistedRecordCount)
        self.maxPersistedBytes = max(0, maxPersistedBytes)
        self.readData = readData
        self.writeData = writeData
    }

    /// Computes the default persistence URL without creating directories on disk.
    public static func defaultFileURL() -> URL {
        let baseDirectory = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first ?? FileManager.default.temporaryDirectory
        return baseDirectory
            .appendingPathComponent("ATProtoDrive", isDirectory: true)
            .appendingPathComponent("transfers.json", isDirectory: false)
    }

    public static func defaultReadData(from fileURL: URL) throws -> Data? {
        guard let data = try PrivateFileStorage.readBoundedIfPresent(
            fileURL,
            maximumBytes: Self.maximumFileBytes
        ) else {
            return nil
        }
        try? PrivateFileStorage.hardenExistingPrivateFile(fileURL)
        return data.isEmpty ? nil : data
    }

    public static func defaultWriteData(_ data: Data, to fileURL: URL) throws {
        try PrivateFileStorage.writePrivateFile(
            data,
            to: fileURL,
            hardenDirectory: true,
            maximumBytes: Self.maximumFileBytes
        )
    }

    /// Loads persisted transfer records from disk in a single pass and reports
    /// whether any in-flight record required relaunch normalization.
    ///
    /// When `normalizeInFlight` is `true` (default for app relaunch), any jobs left in
    /// `.queued`, `.discovering`, `.running`, `.paused`, or `.verifying` are transitioned to
    /// `.interrupted` with a clear explanation.
    public func loadWithStatus(
        normalizeInFlight: Bool = true,
        now: Date = Date()
    ) throws -> LoadResult {
        guard let data = try readData(fileURL), !data.isEmpty else {
            return LoadResult(records: [], normalizedInFlight: false)
        }
        let decoder = Self.makeDecoder()
        let decoded = try decoder.decode([TransferJobRecord].self, from: data)
        guard normalizeInFlight else {
            return LoadResult(
                records: Self.sortedRecords(decoded),
                normalizedInFlight: false
            )
        }
        var normalizedAny = false
        let normalized = decoded.map { record -> TransferJobRecord in
            guard record.state.requiresRelaunchNormalization else {
                return record
            }
            normalizedAny = true
            var updated = record
            updated.state = .interrupted
            if updated.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
                updated.errorMessage = Self.relaunchInterruptionMessage
            }
            updated.updatedAt = now
            // Preserve non-secret retryDescriptor so relaunch-interrupted Drive jobs remain retryable.
            return updated
        }
        return LoadResult(
            records: Self.sortedRecords(normalized),
            normalizedInFlight: normalizedAny
        )
    }

    /// Loads persisted transfer records from disk.
    ///
    /// When `normalizeInFlight` is `true` (default for app relaunch), any jobs left in
    /// `.queued`, `.discovering`, `.running`, `.paused`, or `.verifying` are transitioned to
    /// `.interrupted` with a clear explanation.
    public func load(
        normalizeInFlight: Bool = true,
        now: Date = Date()
    ) throws -> [TransferJobRecord] {
        try loadWithStatus(normalizeInFlight: normalizeInFlight, now: now).records
    }

    /// Atomically encodes and writes transfer job metadata to `fileURL`.
    ///
    /// Enforces `maxPersistedRecordCount`, `maxPersistedBytes`, and `maximumFileBytes`
    /// before invoking the atomic writer so persistence stays bounded and capacity errors
    /// surface without overwriting existing persisted state or silently disposing of pending work.
    public func save(_ jobs: [TransferJobRecord]) throws {
        if jobs.count > maxPersistedRecordCount {
            throw TransferStoreError.recordLimitExceeded(
                count: jobs.count,
                limit: maxPersistedRecordCount
            )
        }
        let encoder = Self.makeEncoder()
        let data = try encoder.encode(Self.sortedRecords(jobs))
        let effectiveMaxBytes = min(maxPersistedBytes, Self.maximumFileBytes)
        if data.count > effectiveMaxBytes {
            throw TransferStoreError.payloadSizeLimitExceeded(
                byteCount: data.count,
                limit: effectiveMaxBytes
            )
        }
        try writeData(data, fileURL)
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    public static func sortedRecords(_ records: [TransferJobRecord]) -> [TransferJobRecord] {
        records.sorted { lhs, rhs in
            switch (lhs.priorityOrder, rhs.priorityOrder) {
            case let (left?, right?) where left != right:
                return left < right
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            default:
                if lhs.createdAt != rhs.createdAt {
                    return lhs.createdAt > rhs.createdAt
                }
                return lhs.id.uuidString < rhs.id.uuidString
            }
        }
    }

    /// Bounds disposable finished history (`.completed` and `.cancelled`) while never
    /// pruning active jobs or recoverable attention work (`.failed` and `.interrupted`).
    ///
    /// Disposable history is capped to the remaining slots under `maxFinishedCount`
    /// (after accounting for `.failed` and `.interrupted` records) and, when provided,
    /// under `maxPersistedRecordCount` (after accounting for all non-disposable records).
    public static func pruneFinishedHistory(
        _ records: [TransferJobRecord],
        maxFinishedCount: Int,
        maxPersistedRecordCount: Int? = nil
    ) -> (records: [TransferJobRecord], prunedIDs: Set<UUID>) {
        let finishedLimit = max(0, maxFinishedCount)
        var nonDisposableCount = 0
        var recoverableFinishedCount = 0
        var disposable: [TransferJobRecord] = []

        for record in records {
            if record.state.isDisposableHistory {
                disposable.append(record)
            } else {
                nonDisposableCount += 1
                if record.state.isFinished {
                    recoverableFinishedCount += 1
                }
            }
        }

        var disposableLimit = max(0, finishedLimit - recoverableFinishedCount)
        if let maxPersistedRecordCount {
            let persistenceLimit = max(0, maxPersistedRecordCount)
            disposableLimit = min(disposableLimit, max(0, persistenceLimit - nonDisposableCount))
        }

        guard disposable.count > disposableLimit else {
            return (records, [])
        }

        let rankedDisposable = disposable.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt > rhs.createdAt
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }

        let keptDisposableIDs = Set(rankedDisposable.prefix(disposableLimit).map(\.id))
        var kept: [TransferJobRecord] = []
        kept.reserveCapacity(records.count - (disposable.count - disposableLimit))
        var prunedIDs: Set<UUID> = []
        prunedIDs.reserveCapacity(disposable.count - disposableLimit)

        for record in records {
            if !record.state.isDisposableHistory || keptDisposableIDs.contains(record.id) {
                kept.append(record)
            } else {
                prunedIDs.insert(record.id)
            }
        }
        return (kept, prunedIDs)
    }
}
