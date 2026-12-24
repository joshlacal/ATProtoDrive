import Foundation

/// A three-way merge for drives where items can be deleted for good.
struct DriveMerge: Sendable {
    let catalog: DriveCatalog
    /// Edited here, deleted elsewhere, and without contents on this Mac.
    let dropped: [DriveItem]

    init(base: DriveCatalog, local: DriveCatalog, remote: DriveCatalog, hasContents: (DriveVersion) -> Bool) throws {
        guard remote.revision >= base.revision,
              remote.revision != base.revision || remote.items == base.items else { throw DriveError.offlineConflict }
        let deletedHere = Set(base.items.keys).subtracting(local.items.keys)
        let deletedThere = Set(base.items.keys).subtracting(remote.items.keys)

        // Deleted here: an edit there wins. So does restoring or changing a folder, for everything in it.
        var gone = deletedThere
        func editedThere(_ id: UUID) -> Bool { deletedHere.contains(id) && remote.items[id] != base.items[id] }
        for id in deletedHere.subtracting(deletedThere) {
            guard let item = remote.items[id] else { continue }
            if !editedThere(id), !remote.ancestors(of: item).contains(where: { editedThere($0.id) }) { gone.insert(id) }
        }

        // Deleted there: a file edited here comes back as a new item. An edit to something in Trash isn't worth that.
        var returning: [DriveItem] = [], dropped: [DriveItem] = []
        for id in deletedThere.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let item = local.items[id], item != base.items[id], !local.isTrashed(item) else { continue }
            guard let current = item.current, hasContents(current) else {
                dropped.append(item)
                continue
            }
            var copy = DriveItem(parent: item.parent, name: item.name, kind: item.kind, date: item.created,
                                 versions: item.versions.filter(hasContents).map {
                DriveVersion(date: $0.date, size: $0.size, blocks: $0.blocks, copyOf: $0.id)
            })
            copy.modified = item.modified
            copy.starred = item.starred
            returning.append(copy)
        }
        catalog = try DriveCatalog.combine(base: base, local: local, remote: remote, gone: gone, returning: returning)
        self.dropped = dropped
    }
}

extension DriveCatalog {
    /// Edits to different items combine. Anything ambiguous throws `.offlineConflict`. Items whose folder is in
    /// `gone` move to the top of the drive, still in Trash if that is where they were.
    static func combine(base: Self, local: Self, remote: Self, gone: Set<UUID> = [], returning: [DriveItem] = []) throws -> Self {
        var items = remote.items.filter { !gone.contains($0.key) }
        var edits = Set<UUID>()
        for (id, item) in local.items where !gone.contains(id) && base.items[id] != item {
            guard remote.items[id] == base.items[id] || remote.items[id] == item else { throw DriveError.offlineConflict }
            items[id] = item
            edits.insert(id)
        }

        var displaced: [DriveItem] = []
        if !gone.isEmpty {
            for (id, item) in items where item.parent.map(gone.contains) == true {
                var item = item
                let branch = edits.contains(id) ? local : remote
                if item.trashedAt == nil { item.trashedAt = branch.ancestors(of: item).compactMap(\.trashedAt).max() }
                item.parent = nil
                items[id] = nil
                displaced.append(item)
            }
        }
        let displacedIDs = Set(displaced.map(\.id))
        let settled = DriveCatalog(revision: remote.revision, items: items)
        for var item in returning {
            // Its folder may be missing, or thrown away.
            if let parent = item.parent, !displacedIDs.contains(parent), (try? settled.folder(parent)) == nil { item.parent = nil }
            displaced.append(item)
            edits.insert(item.id)
        }
        var taken: [UUID?: Set<String>] = [:]
        for var item in displaced.sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
            if item.trashedAt == nil {
                let names = taken[item.parent] ?? Set(items.values.filter {
                    $0.parent == item.parent && $0.trashedAt == nil
                }.map { DriveFormat.nameKey($0.name) })
                item.name = try uniqueName(item.name, excluding: names)
                taken[item.parent] = names.union([DriveFormat.nameKey(item.name)])
            }
            items[item.id] = item
        }

        let result = DriveCatalog(revision: remote.revision, items: items)
        do { try result.validate() }
        catch DriveError.duplicateName { throw DriveError.offlineConflict }
        catch DriveError.invalidLocation { throw DriveError.offlineConflict }
        // Moving a folder to Trash while someone else changes what it holds needs a decision.
        for (id, item) in result.items where edits.contains(id) || remote.items[id] != base.items[id] {
            let branch = edits.contains(id) ? local : remote
            guard result.isTrashed(item) == branch.isTrashed(item) else { throw DriveError.offlineConflict }
        }
        return result
    }
}
