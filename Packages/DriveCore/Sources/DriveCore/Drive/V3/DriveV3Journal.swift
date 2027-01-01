import Foundation
import Petrel

/// One uploaded part that no record refers to yet.
public struct DriveV3Upload: Equatable, Sendable {
    public let version: UUID
    public let firstBlock: Int
    /// 32 bytes per block, in order.
    public let hashes: Data
    public let key: Data
    public let blob: Blob
    public let createdAt: Date

    public init(
        version: UUID,
        firstBlock: Int,
        hashes: Data,
        key: Data,
        blob: Blob,
        createdAt: Date = Date()
    ) {
        self.version = version
        self.firstBlock = firstBlock
        self.hashes = hashes
        self.key = key
        self.blob = blob
        self.createdAt = createdAt
    }
}

/// Remembers uploaded parts, so an interrupted upload resumes after a restart.
/// Part encryption keys are AEAD-wrapped under the Space's `DriveV3Keys` journal subkey,
/// and entries expire automatically after `ttl`.
/// Only one process may use a journal file.
public actor DriveV3Journal {
    public static let defaultTTL: TimeInterval = 24 * 60 * 60
    private static let schemaVersion = 2

    private struct SealedUpload: Codable, Equatable, Sendable {
        let schema: Int
        let version: UUID
        let firstBlock: Int
        let hashes: Data
        let sealedKey: Data
        let blob: Blob
        let createdAt: Date
    }
    private let file: URL
    private let ttl: TimeInterval
    private let now: @Sendable () -> Date
    private var entries: [SealedUpload] = []
    private var isLoaded = false

    public init(
        file: URL,
        ttl: TimeInterval = defaultTTL,
        now: @escaping @Sendable () -> Date = Date.init
    ) throws {
        self.file = file
        self.ttl = ttl
        self.now = now
    }

    private func ensureLoaded(at current: Date) {
        guard !isLoaded else { return }
        isLoaded = true
        var loaded: [SealedUpload]
        if let data = try? Data(contentsOf: file) {
            // A damaged or legacy plaintext journal only costs uploading again.
            let decoded = (try? JSONDecoder().decode([SealedUpload].self, from: data)) ?? []
            loaded = decoded.filter { $0.schema == Self.schemaVersion }
        } else {
            loaded = []
        }
        let pruned = Self.prune(&loaded, ttl: ttl, now: current)
        self.entries = loaded
        if pruned {
            try? Self.write(loaded, to: file)
        }
    }

    public func uploads(for version: UUID, keys: DriveV3Keys) -> [DriveV3Upload] {
        let current = now()
        ensureLoaded(at: current)
        if Self.prune(&entries, ttl: ttl, now: current) {
            try? Self.write(entries, to: file)
        }
        return entries.compactMap { entry in
            guard entry.version == version,
                  let key = try? keys.openJournal(entry.sealedKey, version: entry.version),
                  key.count == 32 else {
                return nil
            }
            return DriveV3Upload(
                version: entry.version,
                firstBlock: entry.firstBlock,
                hashes: entry.hashes,
                key: key,
                blob: entry.blob,
                createdAt: entry.createdAt
            )
        }
    }

    /// For any version, because importing the same file again gives it new IDs.
    public func recent(now: Date? = nil, keys: DriveV3Keys) -> [DriveV3Upload] {
        let current = now ?? self.now()
        ensureLoaded(at: current)
        if Self.prune(&entries, ttl: ttl, now: current) {
            try? Self.write(entries, to: file)
        }
        return entries.compactMap { entry in
            guard let key = try? keys.openJournal(entry.sealedKey, version: entry.version),
                  key.count == 32 else {
                return nil
            }
            return DriveV3Upload(
                version: entry.version,
                firstBlock: entry.firstBlock,
                hashes: entry.hashes,
                key: key,
                blob: entry.blob,
                createdAt: entry.createdAt
            )
        }
    }

    public func add(_ upload: DriveV3Upload, keys: DriveV3Keys) throws {
        let current = now()
        ensureLoaded(at: current)
        _ = Self.prune(&entries, ttl: ttl, now: current)
        let sealedKey = try keys.sealJournal(upload.key, version: upload.version)
        entries.append(
            SealedUpload(
                schema: Self.schemaVersion,
                version: upload.version,
                firstBlock: upload.firstBlock,
                hashes: upload.hashes,
                sealedKey: sealedKey,
                blob: upload.blob,
                createdAt: upload.createdAt
            )
        )
        try Self.write(entries, to: file)
    }

    public func finish(_ version: UUID) throws {
        let current = now()
        ensureLoaded(at: current)
        let pruned = Self.prune(&entries, ttl: ttl, now: current)
        let hadVersion = entries.contains { $0.version == version }
        guard pruned || hadVersion else { return }
        entries.removeAll { $0.version == version }
        try Self.write(entries, to: file)
    }

    /// Removes journal entries whose unwrapped part key is in `partKeys`, and forgets expired entries.
    public func finish(keys partKeys: Set<Data>, v3Keys: DriveV3Keys) throws {
        let current = now()
        ensureLoaded(at: current)
        let pruned = Self.prune(&entries, ttl: ttl, now: current)
        let beforeCount = entries.count
        if !partKeys.isEmpty {
            entries.removeAll { entry in
                guard let key = try? v3Keys.openJournal(entry.sealedKey, version: entry.version) else { return false }
                return partKeys.contains(key)
            }
        }
        guard pruned || entries.count < beforeCount else { return }
        try Self.write(entries, to: file)
    }

#if DEBUG
    public var isLoadedForTesting: Bool { isLoaded }
#endif

    private static func prune(_ entries: inout [SealedUpload], ttl: TimeInterval, now: Date) -> Bool {
        let before = entries.count
        entries.removeAll { now.timeIntervalSince($0.createdAt) >= ttl }
        return entries.count != before
    }

    private static func write(_ entries: [SealedUpload], to file: URL) throws {
        let encoded = try JSONEncoder().encode(entries)
        try PrivateFileStorage.writePrivateFile(encoded, to: file)
    }
}
