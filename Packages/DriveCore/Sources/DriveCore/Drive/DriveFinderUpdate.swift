import Foundation

/// A read-only comparison followed by an explicit, additive update. Matching uses
/// the same normalized sibling names as the catalog. Existing IDs, stars, Trash
/// and history survive. No Finder path is persisted or sent to the server.
public struct DriveFinderUpdate: Sendable {
    public enum Action: Sendable { case add, version, blocked }

    public enum BlockedReason: Equatable, Sendable {
        case fileOverExistingFolder
        case folderOverExistingFile

        public var summary: String {
            switch self {
            case .fileOverExistingFolder:
                return "A folder with this name already exists in Drive."
            case .folderOverExistingFile:
                return "A file with this name already exists in Drive."
            }
        }
    }

    public struct Row: Identifiable, Sendable {
        public let item: DriveItem
        public let action: Action
        public let previous: DriveVersion?
        public var id: UUID { item.id }

        public init(item: DriveItem, action: Action, previous: DriveVersion?) {
            self.item = item
            self.action = action
            self.previous = previous
        }

        /// True when an incoming Finder file's modification date precedes the current Drive version.
        public var isOlderCopy: Bool {
            guard action == .version,
                  let previous,
                  let incomingDate = item.current?.date else {
                return false
            }
            return incomingDate < previous.date
        }

        /// Logical byte count that would be transferred when applying this row.
        public var transferBytes: Int64 {
            max(0, item.current?.size ?? 0)
        }
    }

    private struct Location: Hashable {
        let parent: UUID?
        let name: String
    }

    private let original: DriveCatalog
    private let parent: UUID?
    private let urls: [URL]
    private let incoming: DriveFiles.Comparison
    private let matched: [UUID: UUID]
    public let rows: [Row]
    public let unchanged: Int
    public let skipped: Int

    public var additions: Set<UUID> { Set(rows.lazy.filter { $0.action == .add }.map(\.id)) }
    public var versions: Set<UUID> { Set(rows.lazy.filter { $0.action == .version }.map(\.id)) }
    public var blocked: Set<UUID> { Set(rows.lazy.filter { $0.action == .blocked }.map(\.id)) }
    public var olderCopies: Set<UUID> { Set(rows.lazy.filter(\.isOlderCopy).map(\.id)) }
    public var selectable: Set<UUID> { Set(rows.lazy.filter { $0.action != .blocked }.map(\.id)) }

    public func blockedReason(for row: Row) -> BlockedReason? {
        guard row.action == .blocked else { return nil }
        return row.item.isFolder ? .folderOverExistingFile : .fileOverExistingFolder
    }

    public func selectedBytes(for selected: Set<UUID>) -> Int64 {
        rows.reduce(into: Int64(0)) { total, row in
            if selected.contains(row.id) {
                total += row.transferBytes
            }
        }
    }

    public func path(of row: Row) -> String {
        (incoming.catalog.ancestors(of: row.item).map(\.name) + [row.item.name]).joined(separator: " / ")
    }

    public func existingItem(for row: Row) -> DriveItem? {
        matched[row.id].flatMap { original.items[$0] }
    }

    private struct ScopedIncomingReadable: DriveReadable {
        let urls: [URL]
        let content: any DriveReadable

        func blocks(of version: DriveVersion) async throws -> [String] {
            try await content.blocks(of: version)
        }

        func get(_ block: DriveBlock) async throws -> Data {
            let scoped = urls.filter { $0.startAccessingSecurityScopedResource() }
            defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
            return try await content.get(block)
        }
    }

    public var incomingReadable: any DriveReadable {
        ScopedIncomingReadable(urls: urls, content: incoming.content)
    }

    public func readIncoming(_ version: DriveVersion, maximum: Int) async throws -> Data {
        try await DriveFiles.read(version, from: incomingReadable, maximum: maximum)
    }

    public static func compare(_ urls: [URL], into parent: UUID?, catalog: DriveCatalog, storage: any DriveReadable = DriveNoContents(),
                               progress: DriveProgress = { _, _ in }) async throws -> DriveFinderUpdate {
        _ = try catalog.folder(parent)
        let scoped = urls.filter { $0.startAccessingSecurityScopedResource() }
        defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
        let incoming = try await DriveFiles.comparison(urls, progress: progress)
        var byLocation = [Location: DriveItem]()
        for item in catalog.items.values where item.trashedAt == nil {
            byLocation[Location(parent: item.parent, name: DriveFormat.nameKey(item.name))] = item
        }
        // Visit parents before children. A new nonempty folder is included only
        // when a selected change needs it, never because a sibling was compared.
        let children = Dictionary(grouping: incoming.catalog.items.values, by: \.parent)
        var stack = [DriveItem]()
        func push(_ id: UUID?) {
            stack += (children[id] ?? []).sorted { lhs, rhs in
                let order = lhs.name.localizedStandardCompare(rhs.name)
                if order != .orderedSame {
                    return order == .orderedDescending
                }
                return lhs.id.uuidString > rhs.id.uuidString
            }
        }
        push(nil)
        var rows = [Row]()
        var matched = [UUID: UUID]()
        var unchanged = 0, skipped = 0
        while let item = stack.popLast() {
            try Task.checkCancellation()
            let destination: UUID?
            if let id = item.parent {
                guard let mapped = matched[id] else {
                    skipped += 1
                    if item.isFolder { push(item.id) }
                    continue
                }
                destination = mapped
            } else { destination = parent }
            let location = Location(parent: destination, name: DriveFormat.nameKey(item.name))
            if item.isFolder { push(item.id) }
            if let existing = byLocation[location] {
                guard item.kind == existing.kind else {
                    skipped += 1
                    rows.append(Row(item: item, action: .blocked, previous: existing.current))
                    continue
                }
                matched[item.id] = existing.id
                guard !item.isFolder else { continue }
                if let new = item.current, let old = existing.current, new.size == old.size, try await storage.blocks(of: old) == new.blocks {
                    unchanged += 1
                } else {
                    rows.append(Row(item: item, action: .version, previous: existing.current))
                }
            } else {
                matched[item.id] = item.id
                if !item.isFolder || children[item.id] == nil {
                    rows.append(Row(item: item, action: .add, previous: nil))
                }
            }
        }
        return DriveFinderUpdate(original: catalog, parent: parent, urls: urls, incoming: incoming, matched: matched,
                                 rows: rows, unchanged: unchanged, skipped: skipped)
    }

    public func apply(_ selected: Set<UUID>, to storage: any DriveStorage,
                      maxConcurrency: Int = DriveBlockRunner.defaultMaxConcurrency,
                      progress: @escaping DriveProgress = { _, _ in }) async throws -> DriveChange {
        guard !selected.isEmpty, selected.isSubset(of: selectable) else { throw DriveError.noSelection }
        let scoped = urls.filter { $0.startAccessingSecurityScopedResource() }
        defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
        try incoming.recheck()
        guard try await storage.load() == original else { throw DriveError.conflict }
        var result = original
        var roots = Set<UUID>(), required = Set<UUID>()
        for id in selected {
            try Task.checkCancellation()
            guard let item = incoming.catalog.items[id] else { throw DriveError.missing }
            let parents = incoming.catalog.ancestors(of: item)
            guard let root = matched[parents.first?.id ?? id] else { throw DriveError.missing }
            roots.insert(root)
            required.insert(id)
            required.formUnion(parents.map(\.id))
        }
        for id in required {
            try Task.checkCancellation()
            guard var item = incoming.catalog.items[id], let target = matched[id] else { throw DriveError.missing }
            if target == id {
                if let sourceParent = item.parent {
                    guard let mapped = matched[sourceParent] else { throw DriveError.invalidLocation }
                    item.parent = mapped
                } else { item.parent = parent }
                try result.insert(item)
            } else if let version = item.current {
                try result.addVersion(version, to: target)
            }
        }
        // Each part is checked against the hash that was reviewed, so a file that changes now can't slip in.
        _ = maxConcurrency
        return DriveChange(try await storage.save(result, replacing: original, from: incoming.content, progress: progress), roots)
    }
}
