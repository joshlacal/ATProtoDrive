import Foundation

/// A read-only comparison followed by an explicit, additive update. Matching uses
/// the same normalized sibling names as the catalog. Existing IDs, stars, Trash
/// and history survive. No Finder path is persisted or sent to the server.
struct DriveFinderUpdate: Sendable {
    enum Action: Sendable { case add, version, blocked }

    enum BlockedReason: Equatable, Sendable {
        case fileOverExistingFolder
        case folderOverExistingFile

        var summary: String {
            switch self {
            case .fileOverExistingFolder:
                return "A folder with this name already exists in Drive."
            case .folderOverExistingFile:
                return "A file with this name already exists in Drive."
            }
        }
    }

    struct Row: Identifiable, Sendable {
        let item: DriveItem
        let action: Action
        let previous: DriveVersion?
        var id: UUID { item.id }

        /// True when an incoming Finder file's modification date precedes the current Drive version.
        var isOlderCopy: Bool {
            guard action == .version,
                  let previous,
                  let incomingDate = item.current?.date else {
                return false
            }
            return incomingDate < previous.date
        }

        /// Logical byte count that would be transferred when applying this row.
        var transferBytes: Int64 {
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
    let rows: [Row]
    let unchanged: Int
    let skipped: Int

    var additions: Set<UUID> { Set(rows.lazy.filter { $0.action == .add }.map(\.id)) }
    var versions: Set<UUID> { Set(rows.lazy.filter { $0.action == .version }.map(\.id)) }
    var blocked: Set<UUID> { Set(rows.lazy.filter { $0.action == .blocked }.map(\.id)) }
    var olderCopies: Set<UUID> { Set(rows.lazy.filter(\.isOlderCopy).map(\.id)) }
    var selectable: Set<UUID> { Set(rows.lazy.filter { $0.action != .blocked }.map(\.id)) }

    func blockedReason(for row: Row) -> BlockedReason? {
        guard row.action == .blocked else { return nil }
        return row.item.isFolder ? .folderOverExistingFile : .fileOverExistingFolder
    }

    func selectedBytes(for selected: Set<UUID>) -> Int64 {
        rows.reduce(into: Int64(0)) { total, row in
            if selected.contains(row.id) {
                total += row.transferBytes
            }
        }
    }

    func path(of row: Row) -> String {
        (incoming.catalog.ancestors(of: row.item).map(\.name) + [row.item.name]).joined(separator: " / ")
    }

    func existingItem(for row: Row) -> DriveItem? {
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

    var incomingReadable: any DriveReadable {
        ScopedIncomingReadable(urls: urls, content: incoming.content)
    }

    func readIncoming(_ version: DriveVersion, maximum: Int) async throws -> Data {
        try await DriveFiles.read(version, from: incomingReadable, maximum: maximum)
    }

    static func compare(_ urls: [URL], into parent: UUID?, catalog: DriveCatalog, storage: any DriveReadable = DriveNoContents(),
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

    func apply(_ selected: Set<UUID>, to storage: any DriveStorage,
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

enum DriveFinderUpdateNotice: Equatable, Sendable {
    case encrypted
    case unencrypted

    var message: String {
        switch self {
        case .encrypted:
            "Files and folder names are encrypted on this Mac before upload. Check hidden files before continuing."
        case .unencrypted:
            "The server can read uploaded files. Check hidden files before continuing, or turn on end-to-end encryption."
        }
    }

    var systemImage: String {
        switch self {
        case .encrypted: "lock.shield.fill"
        case .unencrypted: "exclamationmark.triangle"
        }
    }

    static func resolve(hasAccount: Bool, isEncrypted: Bool, isTeamDrive: Bool = false) -> Self? {
        guard hasAccount else { return nil }
        return (isEncrypted || isTeamDrive) ? .encrypted : .unencrypted
    }
}

/// Pure filtering, categorization, breadcrumb, and hidden-row selection accounting
/// for reviewed Finder Updates so UI counters remain exact under search and filter pills.
enum DriveFinderUpdateReviewModel {
    enum FilterCategory: String, CaseIterable, Identifiable, Sendable {
        case all = "All"
        case new = "New"
        case modified = "Modified"
        case olderCopy = "Older Copy"
        case blocked = "Blocked"

        var id: String { rawValue }
    }

    struct CategoryCounts: Equatable, Sendable {
        let all: Int
        let new: Int
        let modified: Int
        let olderCopy: Int
        let blocked: Int

        func count(for category: FilterCategory) -> Int {
            switch category {
            case .all: all
            case .new: new
            case .modified: modified
            case .olderCopy: olderCopy
            case .blocked: blocked
            }
        }
    }

    struct SelectionSummary: Equatable, Sendable {
        let totalRows: Int
        let visibleRows: Int
        let totalSelected: Int
        let visibleSelected: Int
        let hiddenSelected: Int
        let selectedIncomingBytes: Int64
    }

    nonisolated static func category(for row: DriveFinderUpdate.Row) -> FilterCategory {
        switch row.action {
        case .add:
            return .new
        case .blocked:
            return .blocked
        case .version:
            if let previous = row.previous, let incoming = row.item.current, incoming.date < previous.date {
                return .olderCopy
            }
            return .modified
        }
    }

    nonisolated static func categoryCounts(in rows: [DriveFinderUpdate.Row]) -> CategoryCounts {
        var newCount = 0
        var modifiedCount = 0
        var olderCount = 0
        var blockedCount = 0
        for row in rows {
            switch category(for: row) {
            case .new: newCount += 1
            case .modified: modifiedCount += 1
            case .olderCopy: olderCount += 1
            case .blocked: blockedCount += 1
            case .all: break
            }
        }
        return CategoryCounts(
            all: rows.count,
            new: newCount,
            modified: modifiedCount,
            olderCopy: olderCount,
            blocked: blockedCount
        )
    }

    nonisolated static func filteredRows(
        in plan: DriveFinderUpdate,
        category: FilterCategory,
        query: String
    ) -> [DriveFinderUpdate.Row] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return plan.rows.filter { row in
            if category != .all && Self.category(for: row) != category {
                return false
            }
            if trimmed.isEmpty { return true }
            return plan.path(of: row).localizedStandardContains(trimmed)
        }
    }

    nonisolated static func splitBreadcrumb(path: String) -> (name: String, parentBreadcrumb: String?) {
        let parts = path.components(separatedBy: " / ").filter { !$0.isEmpty }
        guard let name = parts.last else { return (path, nil) }
        guard parts.count > 1 else { return (name, nil) }
        return (name, parts.dropLast().joined(separator: " › "))
    }

    nonisolated static func selectionSummary(
        in plan: DriveFinderUpdate,
        visibleRows: [DriveFinderUpdate.Row],
        selected: Set<UUID>
    ) -> SelectionSummary {
        let validSelected = selected.intersection(plan.selectable)
        let visibleIDs = Set(visibleRows.map(\.id))
        let visibleSelected = validSelected.intersection(visibleIDs).count
        let hiddenSelected = validSelected.count - visibleSelected
        let bytes = plan.rows.reduce(Int64(0)) { sum, row in
            guard validSelected.contains(row.id) else { return sum }
            return sum + (row.item.current?.size ?? 0)
        }
        return SelectionSummary(
            totalRows: plan.rows.count,
            visibleRows: visibleRows.count,
            totalSelected: validSelected.count,
            visibleSelected: visibleSelected,
            hiddenSelected: hiddenSelected,
            selectedIncomingBytes: bytes
        )
    }
}
