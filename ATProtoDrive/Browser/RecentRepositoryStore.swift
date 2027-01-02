import DriveCore
import Foundation
import Observation

public struct RecentRepositoryEnvelope: Codable, Sendable {
    public let version: Int
    public let entries: [OpenedRepositorySummary]
}

public protocol RecentRepositoryPersisting: Sendable {
    func load() async throws -> Data?
    func saveAtomically(_ data: Data) async throws
}

public actor MemoryRecentRepositoryPersistence: RecentRepositoryPersisting {
    public private(set) var data: Data?
    public init(data: Data? = nil) { self.data = data }
    public func load() async throws -> Data? { data }
    public func saveAtomically(_ data: Data) async throws { self.data = data }
}

public typealias AtomicDataWrite = @Sendable (Data, URL) throws -> Void

public actor FileRecentRepositoryPersistence: RecentRepositoryPersisting {
    public static let maximumFileBytes = 1024 * 1024

    public let fileURL: URL
    private let writeAtomically: AtomicDataWrite

    public init(
        fileURL: URL,
        writeAtomically: @escaping AtomicDataWrite = { data, url in
            try PrivateFileStorage.writePrivateFile(
                data,
                to: url,
                hardenDirectory: false,
                maximumBytes: FileRecentRepositoryPersistence.maximumFileBytes
            )
        }
    ) {
        self.fileURL = fileURL
        self.writeAtomically = writeAtomically
    }

    public static func live() throws -> FileRecentRepositoryPersistence {
        let applicationSupport = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        return .init(fileURL: applicationSupport
            .appendingPathComponent("ATProtoDrive", isDirectory: true)
            .appendingPathComponent("RecentRepositories-v1.json", isDirectory: false))
    }

    public func load() async throws -> Data? {
        guard let data = try PrivateFileStorage.readBoundedIfPresent(
            fileURL,
            maximumBytes: Self.maximumFileBytes
        ) else {
            return nil
        }
        try? PrivateFileStorage.hardenExistingPrivateFile(fileURL)
        return data
    }

    public func saveAtomically(_ data: Data) async throws {
        guard data.count <= Self.maximumFileBytes else {
            throw PrivateFileStorage.ReadError.tooLarge(maximumBytes: Self.maximumFileBytes)
        }
        try PrivateFileStorage.createPrivateDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try writeAtomically(data, fileURL)
    }
}

@MainActor @Observable
public final class RecentRepositoryStore {
    public private(set) var entries: [OpenedRepositorySummary] = []
    public private(set) var failure: BrowserFailure?
    private let persistence: any RecentRepositoryPersisting
    private let maximumCount: Int
    private var persistenceBlockedByRestoreFailure = false

    public init(
        persistence: any RecentRepositoryPersisting,
        maximumCount: Int = 20
    ) {
        precondition(maximumCount > 0)
        self.persistence = persistence
        self.maximumCount = maximumCount
    }

    public func restore() async {
        do {
            guard let data = try await persistence.load() else {
                persistenceBlockedByRestoreFailure = false
                failure = nil
                return
            }
            let envelope = try JSONDecoder().decode(RecentRepositoryEnvelope.self, from: data)
            guard envelope.version == 1 else {
                throw BrowserFailure.unsupported("Recent repository format \(envelope.version)")
            }
            entries = normalized(envelope.entries)
            persistenceBlockedByRestoreFailure = false
            failure = nil
        } catch {
            persistenceBlockedByRestoreFailure = true
            failure = BrowserFailure.normalize(error)
        }
    }

    public func remember(_ summary: OpenedRepositorySummary) async {
        entries = normalized([summary] + entries)
        await persist()
    }

    public func remove(id: String) async {
        let originalCount = entries.count
        entries.removeAll { $0.id == id }
        if entries.count != originalCount || failure != nil {
            await persist()
        }
    }

    public func clear() async {
        guard !entries.isEmpty || failure != nil else { return }
        entries.removeAll()
        await persist()
    }

    public func removeEntries(sourceAccountDID: String) async {
        let originalCount = entries.count
        entries.removeAll { $0.sourceAccountDID == sourceAccountDID }
        if entries.count != originalCount || failure != nil {
            await persist()
        }
    }

    private func normalized(_ values: [OpenedRepositorySummary]) -> [OpenedRepositorySummary] {
        let sorted = values
            .enumerated()
            .filter { !$0.element.did.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted {
                $0.element.lastOpenedAt == $1.element.lastOpenedAt
                    ? $0.offset < $1.offset
                    : $0.element.lastOpenedAt > $1.element.lastOpenedAt
            }

        var mergedByID: [String: OpenedRepositorySummary] = [:]
        var orderedIDs: [String] = []
        orderedIDs.reserveCapacity(min(sorted.count, maximumCount))

        for item in sorted {
            let entry = item.element
            let cleanedHandle = entry.handle?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedHandle = (cleanedHandle?.isEmpty == false) ? cleanedHandle : nil

            if let existing = mergedByID[entry.id] {
                if existing.handle == nil, let fallbackHandle = normalizedHandle {
                    mergedByID[entry.id] = OpenedRepositorySummary(
                        did: existing.did,
                        handle: fallbackHandle,
                        pdsURL: existing.pdsURL,
                        sourceAccountDID: existing.sourceAccountDID,
                        lastOpenedAt: existing.lastOpenedAt
                    )
                }
            } else {
                orderedIDs.append(entry.id)
                mergedByID[entry.id] = OpenedRepositorySummary(
                    did: entry.did,
                    handle: normalizedHandle,
                    pdsURL: entry.pdsURL,
                    sourceAccountDID: entry.sourceAccountDID,
                    lastOpenedAt: entry.lastOpenedAt
                )
            }
        }

        return orderedIDs
            .prefix(maximumCount)
            .compactMap { mergedByID[$0] }
    }

    private func persist() async {
        guard !persistenceBlockedByRestoreFailure else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(RecentRepositoryEnvelope(version: 1, entries: entries))
            try await persistence.saveAtomically(data)
            failure = nil
        } catch {
            failure = BrowserFailure.normalize(error)
        }
    }
}
