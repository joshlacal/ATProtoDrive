import Darwin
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

    private enum CachedKey: Sendable {
        case unknown
        case opened(Data)
        case invalid
    }

    private struct Entry: Sendable {
        let sealed: SealedUpload
        var cachedKey: CachedKey
    }

    private let file: URL
    private let ttl: TimeInterval
    private let now: @Sendable () -> Date
    private var entries: [Entry] = []
    private var isLoaded = false
    private var cachedKeyFingerprint: Data?
    private var filePrepared = false
    private var needsCompaction = false

#if DEBUG
    private(set) var appendCountForTesting = 0
    private(set) var compactionCountForTesting = 0
    private(set) var openJournalCountForTesting = 0
    var isLoadedForTesting: Bool { isLoaded }
    var cachedUnwrappedCountForTesting: Int {
        entries.reduce(0) { count, entry in
            if case .opened = entry.cachedKey { return count + 1 }
            return count
        }
    }
#endif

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
        var loaded: [Entry]
        var repaired = false
        if let data = try? Data(contentsOf: file) {
            // A damaged or legacy plaintext journal only costs uploading again.
            (loaded, repaired) = Self.parse(data)
        } else {
            loaded = []
        }
        let pruned = Self.prune(&loaded, ttl: ttl, now: current)
        self.entries = loaded
        if pruned || repaired {
            do {
                try Self.compact(loaded.map(\.sealed), to: file)
                self.filePrepared = true
#if DEBUG
                self.compactionCountForTesting += 1
#endif
            } catch {
                self.needsCompaction = true
            }
        }
    }

    func clearCache() {
        cachedKeyFingerprint = nil
        for index in entries.indices {
            entries[index].cachedKey = .unknown
        }
    }

    public func uploads(for version: UUID, keys: DriveV3Keys) -> [DriveV3Upload] {
        let current = now()
        ensureLoaded(at: current)
        if Self.prune(&entries, ttl: ttl, now: current) {
            try? compactNow()
        }
        ensureCacheKey(keys)
        var result: [DriveV3Upload] = []
        for index in entries.indices where entries[index].sealed.version == version {
            guard let key = unwrappedKey(at: index, keys: keys) else { continue }
            let sealed = entries[index].sealed
            result.append(
                DriveV3Upload(
                    version: sealed.version,
                    firstBlock: sealed.firstBlock,
                    hashes: sealed.hashes,
                    key: key,
                    blob: sealed.blob,
                    createdAt: sealed.createdAt
                )
            )
        }
        return result
    }

    /// For any version, because importing the same file again gives it new IDs.
    public func recent(now: Date? = nil, keys: DriveV3Keys) -> [DriveV3Upload] {
        let current = now ?? self.now()
        ensureLoaded(at: current)
        if Self.prune(&entries, ttl: ttl, now: current) {
            try? compactNow()
        }
        ensureCacheKey(keys)
        var result: [DriveV3Upload] = []
        result.reserveCapacity(entries.count)
        for index in entries.indices {
            guard let key = unwrappedKey(at: index, keys: keys) else { continue }
            let sealed = entries[index].sealed
            result.append(
                DriveV3Upload(
                    version: sealed.version,
                    firstBlock: sealed.firstBlock,
                    hashes: sealed.hashes,
                    key: key,
                    blob: sealed.blob,
                    createdAt: sealed.createdAt
                )
            )
        }
        return result
    }

    public func add(_ upload: DriveV3Upload, keys: DriveV3Keys) throws {
        let current = now()
        ensureLoaded(at: current)
        let pruned = Self.prune(&entries, ttl: ttl, now: current)
        ensureCacheKey(keys)
        let sealedKey = try keys.sealJournal(upload.key, version: upload.version)
        let sealed = SealedUpload(
            schema: Self.schemaVersion,
            version: upload.version,
            firstBlock: upload.firstBlock,
            hashes: upload.hashes,
            sealedKey: sealedKey,
            blob: upload.blob,
            createdAt: upload.createdAt
        )
        let cached: CachedKey = upload.key.count == 32 ? .opened(upload.key) : .invalid
        entries.append(Entry(sealed: sealed, cachedKey: cached))
        if pruned || needsCompaction {
            try compactNow()
        } else {
            try Self.append(sealed, to: file, prepared: &filePrepared)
#if DEBUG
            appendCountForTesting += 1
#endif
        }
    }

    public func finish(_ version: UUID) throws {
        let current = now()
        ensureLoaded(at: current)
        let pruned = Self.prune(&entries, ttl: ttl, now: current)
        let hadVersion = entries.contains { $0.sealed.version == version }
        guard pruned || hadVersion else { return }
        entries.removeAll { $0.sealed.version == version }
        try compactNow()
    }

    /// Removes journal entries whose unwrapped part key is in `partKeys`, and forgets expired entries.
    public func finish(keys partKeys: Set<Data>, v3Keys: DriveV3Keys) throws {
        let current = now()
        ensureLoaded(at: current)
        let pruned = Self.prune(&entries, ttl: ttl, now: current)
        let beforeCount = entries.count
        if !partKeys.isEmpty {
            ensureCacheKey(v3Keys)
            var kept: [Entry] = []
            kept.reserveCapacity(entries.count)
            for index in entries.indices {
                if let key = unwrappedKey(at: index, keys: v3Keys), partKeys.contains(key) {
                    continue
                }
                kept.append(entries[index])
            }
            entries = kept
        }
        guard pruned || entries.count < beforeCount else { return }
        try compactNow()
    }

    private func ensureCacheKey(_ keys: DriveV3Keys) {
        guard cachedKeyFingerprint != keys.journalCacheKey else { return }
        cachedKeyFingerprint = keys.journalCacheKey
        for index in entries.indices {
            entries[index].cachedKey = .unknown
        }
    }

#if DEBUG
    public var isLoadedForTesting: Bool { isLoaded }
#endif

    private func unwrappedKey(at index: Int, keys: DriveV3Keys) -> Data? {
        switch entries[index].cachedKey {
        case .opened(let key):
            return key
        case .invalid:
            return nil
        case .unknown:
#if DEBUG
            openJournalCountForTesting += 1
#endif
            let sealed = entries[index].sealed
            if let key = try? keys.openJournal(sealed.sealedKey, version: sealed.version), key.count == 32 {
                entries[index].cachedKey = .opened(key)
                return key
            }
            entries[index].cachedKey = .invalid
            return nil
        }
    }

    private func compactNow() throws {
        try Self.compact(entries.map(\.sealed), to: file)
        filePrepared = true
        needsCompaction = false
#if DEBUG
        compactionCountForTesting += 1
#endif
    }

    private static func prune(_ entries: inout [Entry], ttl: TimeInterval, now: Date) -> Bool {
        let before = entries.count
        entries.removeAll { now.timeIntervalSince($0.sealed.createdAt) >= ttl }
        return entries.count != before
    }

    private static func parse(_ data: Data) -> (entries: [Entry], repaired: Bool) {
        guard !data.isEmpty else { return ([], false) }
        guard let firstNonWhitespace = data.first(where: { $0 != 0x20 && $0 != 0x09 && $0 != 0x0A && $0 != 0x0D }) else {
            return ([], true)
        }
        if firstNonWhitespace == UInt8(ascii: "[") {
            let decoded = (try? JSONDecoder().decode([SealedUpload].self, from: data)) ?? []
            let valid = decoded
                .filter { $0.schema == Self.schemaVersion }
                .map { Entry(sealed: $0, cachedKey: .unknown) }
            return (valid, true)
        }

        let decoder = JSONDecoder()
        var entries: [Entry] = []
        var repaired = data.last != 0x0A
        let lines = data.split(separator: 0x0A, omittingEmptySubsequences: false)
        for (index, rawLine) in lines.enumerated() {
            let line = rawLine.last == 0x0D ? rawLine.dropLast() : rawLine
            if line.isEmpty {
                if index != lines.count - 1 {
                    repaired = true
                }
                continue
            }
            if let decoded = try? decoder.decode(SealedUpload.self, from: Data(line)),
               decoded.schema == Self.schemaVersion {
                entries.append(Entry(sealed: decoded, cachedKey: .unknown))
            } else {
                repaired = true
            }
        }
        return (entries, repaired)
    }

    private static func append(_ entry: SealedUpload, to file: URL, prepared: inout Bool) throws {
        var line = try JSONEncoder().encode(entry)
        line.append(0x0A)
        let folder = file.deletingLastPathComponent()
        if !prepared {
            try PrivateFileStorage.createPrivateDirectory(at: folder, withIntermediateDirectories: true)
        }
        let mode = mode_t(PrivateFileStorage.filePermissions)
        var fd = open(file.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, mode)
        if fd < 0 && errno == ENOENT && prepared {
            prepared = false
            try PrivateFileStorage.createPrivateDirectory(at: folder, withIntermediateDirectories: true)
            fd = open(file.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, mode)
        }
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(fd) }
        if !prepared {
            guard fchmod(fd, mode) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            try PrivateFileStorage.excludeFromBackup(file)
            prepared = true
        }
        try writeAll(line, to: fd)
    }

    private static func compact(_ entries: [SealedUpload], to file: URL) throws {
        var encoded = Data()
        if !entries.isEmpty {
            let encoder = JSONEncoder()
            for entry in entries {
                encoded.append(try encoder.encode(entry))
                encoded.append(0x0A)
            }
        }
        try PrivateFileStorage.writePrivateFile(encoded, to: file)
    }

    private static func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var written = 0
            while written < rawBuffer.count {
                let count = write(fd, base.advanced(by: written), rawBuffer.count - written)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                if count == 0 {
                    throw POSIXError(.EIO)
                }
                written += count
            }
        }
    }
}
