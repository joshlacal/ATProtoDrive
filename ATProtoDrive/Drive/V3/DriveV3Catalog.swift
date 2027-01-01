import Foundation

extension DriveV3State {
    /// Entries this app can't read. They are kept as they are and never shown.
    var newerItems: Int { entries.count - readable.count }

    private var readable: [DriveV3Item] {
        entries.values.compactMap { entry in
            guard case .item(let item) = entry, (item.kind == .folder || item.kind == .shared) == item.versions.isEmpty,
                  Set(item.versions.map(\.id)).count == item.versions.count,
                  item.versions.allSatisfy({ (try? DriveVersion($0).validate()) != nil }) else { return nil }
            return item
        }
    }

    /// Every version whose contents the drive already holds.
    var storedVersions: [UUID: DriveV3Version] {
        var found: [UUID: DriveV3Version] = [:]
        for item in readable { for version in item.versions { found[version.id] = version } }
        return found
    }

    /// Never fails because of a name or a parent. Two Macs repair the same state the same way,
    /// and a repair is written only when the person changes that item.
    func catalog() throws -> DriveCatalog {
        let catalog = try DriveCatalog(revision: sequence, items: Self.settled(storedItems))
        try catalog.validate()
        return catalog
    }

    /// As stored. `catalog()` shows two items with one name differently.
    var storedItems: [UUID: DriveItem] { Dictionary(uniqueKeysWithValues: readable.map { ($0.id, DriveItem($0)) }) }

    static func settled(_ items: [UUID: DriveItem]) throws -> [UUID: DriveItem] {
        var items = items
        let ordered = items.keys.sorted { $0.uuidString < $1.uuidString }
        for id in ordered {
            guard var item = items[id] else { continue }
            item.name = usable(item.name)
            if let parent = item.parent, items[parent]?.isFolder != true { item.parent = nil }
            items[id] = item
        }
        breakLoops(ordered, &items)
        limitDepth(ordered, &items)
        try separateNames(ordered, &items)
        return items
    }

    private static func usable(_ name: String) -> String {
        if (try? DriveFormat.validate(name: name)) != nil { return name }
        var clean = String(String.UnicodeScalarView(name.unicodeScalars.map {
            $0 == "/" || $0 == ":" || CharacterSet.controlCharacters.contains($0) ? "-" : $0
        }))
        while clean.utf8.count > 255 { clean.removeLast() }
        return (try? DriveFormat.validate(name: clean)) == nil ? "Untitled" : clean
    }

    /// In each loop, the folder with the highest ID moves to the top.
    private static func breakLoops(_ ordered: [UUID], _ items: inout [UUID: DriveItem]) {
        var settled = Set<UUID>()
        for id in ordered {
            var path: [UUID] = [], onPath = Set<UUID>(), next: UUID? = id
            while let current = next, !settled.contains(current) {
                guard onPath.insert(current).inserted else {
                    let loop = path.drop { $0 != current }
                    if let highest = loop.max(by: { $0.uuidString < $1.uuidString }) { items[highest]?.parent = nil }
                    break
                }
                path.append(current)
                next = items[current]?.parent
            }
            settled.formUnion(path)
        }
    }

    private static func limitDepth(_ ordered: [UUID], _ items: inout [UUID: DriveItem]) {
        let children = Dictionary(grouping: ordered.filter { items[$0]?.parent != nil }) { items[$0]?.parent }
        var waiting = ordered.filter { items[$0]?.parent == nil }.map { ($0, 1) }
        while let (id, level) = waiting.popLast() {
            guard let inside = children[id] else { continue }
            var level = level
            if level >= DriveFormat.maximumDepth {
                items[id]?.parent = nil
                level = 1
            }
            waiting += inside.map { ($0, level + 1) }
        }
    }

    /// The item with the lower ID keeps a name that several want.
    private static func separateNames(_ ordered: [UUID], _ items: inout [UUID: DriveItem]) throws {
        var taken: [UUID?: Set<String>] = [:], repeated: [UUID] = []
        for id in ordered {
            guard let item = items[id], item.trashedAt == nil else { continue }
            if !taken[item.parent, default: []].insert(DriveFormat.nameKey(item.name)).inserted { repeated.append(id) }
        }
        for id in repeated {
            guard let item = items[id] else { continue }
            let name = try DriveCatalog.uniqueName(item.name, excluding: taken[item.parent, default: []])
            taken[item.parent, default: []].insert(DriveFormat.nameKey(name))
            items[id]?.name = name
        }
    }
}

extension DriveVersion {
    init(_ version: DriveV3Version) {
        self.init(id: version.id, date: version.date, size: version.size, blocks: nil)
    }
}

extension DriveItem {
    init(_ item: DriveV3Item) {
        self.init(id: item.id, parent: item.parent, name: item.name, kind: item.kind, date: item.created,
                  versions: item.versions.map(DriveVersion.init), sharedMount: item.sharedMount)
        modified = item.modified
        starred = item.starred
        trashedAt = item.trashedAt
    }

    fileprivate func storedForm() -> DriveItem {
        var copy = DriveItem(id: id, parent: parent, name: name, kind: kind, date: created.wholeMilliseconds,
                             versions: versions.suffix(DriveCatalog.maximumVersions).map {
            DriveVersion(id: $0.id, date: $0.date.wholeMilliseconds, size: $0.size, blocks: nil, copyOf: $0.copyOf)
        }, sharedMount: sharedMount)
        copy.modified = modified.wholeMilliseconds
        copy.starred = starred
        copy.trashedAt = trashedAt?.wholeMilliseconds
        return copy
    }
}

private extension Date {
    var wholeMilliseconds: Date { Date(timeIntervalSince1970: (timeIntervalSince1970 * 1000).rounded() / 1000) }
}

extension DriveCatalog {
    static let maximumVersions = 500

    /// What a v3 drive gives back for this catalog: no lists, whole milliseconds, the newest 500 versions.
    func storedForm() -> DriveCatalog {
        DriveCatalog(revision: revision, items: items.mapValues { $0.storedForm() })
    }
}

/// What to write so that a drive showing one catalog shows another.
struct DriveV3Changes: Sendable {
    /// Parents first.
    let folders: [DriveItem]
    /// Changed files that need no new contents.
    let items: [DriveItem]
    let uploads: [(item: DriveItem, new: [DriveVersion])]
    let remove: Set<UUID>
    let dropContents: Set<String>

    init(from shown: DriveCatalog, to draft: DriveCatalog, state: DriveV3State) throws {
        let shown = shown.storedForm(), draft = draft.storedForm(), stored = state.storedVersions
        var folders: [(item: DriveItem, depth: Int)] = [], items: [DriveItem] = []
        var uploads: [(item: DriveItem, new: [DriveVersion])] = []
        var after = Set<String>()
        func keep(_ version: DriveV3Version) { for ref in version.content where ref.repo == nil { after.insert(ref.key) } }

        for item in draft.items.values.sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
            let before = shown.items[item.id]
            guard before != item else {
                // What this app doesn't show, such as a version beyond the limit, stays too.
                if case .item(let kept) = state.entries[item.id] { kept.versions.forEach(keep) }
                continue
            }
            let allowsKindTransition = before == nil
                || before?.kind == item.kind
                || (before?.kind == .folder && item.kind == .shared)
            guard allowsKindTransition else { throw DriveError.invalidData }
            if item.isFolder {
                folders.append((item, draft.ancestors(of: item).count))
                continue
            }
            var new: [DriveVersion] = []
            for version in item.versions where version.size > 0 {
                if let known = stored[version.id] ?? version.copyOf.flatMap({ stored[$0] }) {
                    guard known.size == version.size else { throw DriveError.invalidData }
                    keep(known)
                } else { new.append(version) }
            }
            if new.isEmpty { items.append(item) } else { uploads.append((item, new)) }
        }
        self.folders = folders.sorted { $0.depth < $1.depth }.map(\.item)
        self.items = items
        self.uploads = uploads
        remove = Set(shown.items.keys).subtracting(draft.items.keys)
        // An item this app can't read may use any of them.
        dropContents = state.newerItems > 0 ? [] : Set(state.contentDigests.keys).subtracting(after)
    }
}
