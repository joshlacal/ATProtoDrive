import Foundation

/// A read-only comparison followed by an explicit, additive update. Matching uses
/// the same normalized sibling names as the catalog. Existing IDs, stars, Trash
/// and history survive. No Finder path is persisted or sent to the server.
struct DriveFinderUpdate: Sendable {
    enum Action: Sendable { case add, version, blocked }

    struct Row: Identifiable, Sendable {
        let item: DriveItem
        let action: Action
        let previous: DriveVersion?
        var id: UUID { item.id }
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
    var selectable: Set<UUID> { Set(rows.lazy.filter { $0.action != .blocked }.map(\.id)) }

    func path(of row: Row) -> String {
        (incoming.catalog.ancestors(of: row.item).map(\.name) + [row.item.name]).joined(separator: " / ")
    }

    func existingItem(for row: Row) -> DriveItem? {
        matched[row.id].flatMap { original.items[$0] }
    }

    private struct ScopedIncomingReadable: DriveReadable {
        let urls: [URL]
        let content: any DriveReadable

        func get(_ key: String) async throws -> Data {
            let scoped = urls.filter { $0.startAccessingSecurityScopedResource() }
            defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
            return try await content.get(key)
        }
    }

    var incomingReadable: any DriveReadable {
        ScopedIncomingReadable(urls: urls, content: incoming.content)
    }

    func readIncoming(_ version: DriveVersion, maximum: Int) async throws -> Data {
        try await DriveFiles.read(version, from: incomingReadable, maximum: maximum)
    }

    static func compare(_ urls: [URL], into parent: UUID?, catalog: DriveCatalog,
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
            stack += (children[id] ?? []).sorted { $0.name.localizedStandardCompare($1.name) == .orderedDescending }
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
                if item.current?.size == existing.current?.size, item.current?.blocks == existing.current?.blocks {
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
               progress: DriveProgress = { _, _ in }) async throws -> DriveChange {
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
        _ = try result.encoded()
        let existing = try original.blockSizes()
        let needed = try result.blockSizes().filter { existing[$0.key] == nil }
        let entries = needed.map { DriveBlockEntry(key: $0.key, size: $0.value) }
        let total = needed.values.reduce(Int64(0)) { $0 + Int64($1) }
        let content = incoming.content
        var done: Int64 = 0
        progress(0, total)
        try await DriveBlockRunner.run(
            entries,
            maxConcurrency: maxConcurrency,
            operation: { entry in
                let bytes = try await content.verified(entry.key, size: entry.size)
                try Task.checkCancellation()
                try await storage.put(bytes, key: entry.key)
                return Int64(bytes.count)
            },
            onComplete: { size in
                done += size
                progress(done, total)
            }
        )
        try incoming.recheck()
        return DriveChange(try await storage.save(result), roots)
    }
}
