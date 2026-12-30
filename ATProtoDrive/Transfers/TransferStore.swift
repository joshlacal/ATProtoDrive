import Foundation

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

    public let fileURL: URL
    private let readData: DataReader
    private let writeData: AtomicDataWriter

    public init(
        fileURL: URL = TransferStore.defaultFileURL(),
        readData: @escaping DataReader = TransferStore.defaultReadData,
        writeData: @escaping AtomicDataWriter = TransferStore.defaultWriteData
    ) {
        self.fileURL = fileURL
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
    /// Rejects encoded payloads larger than `maximumFileBytes` before invoking the
    /// atomic writer so any previously readable file at `fileURL` stays intact.
    public func save(_ jobs: [TransferJobRecord]) throws {
        let encoder = Self.makeEncoder()
        let data = try encoder.encode(Self.sortedRecords(jobs))
        guard data.count <= Self.maximumFileBytes else {
            throw PrivateFileStorage.ReadError.tooLarge(maximumBytes: Self.maximumFileBytes)
        }
        try writeData(data, fileURL)
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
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
}
