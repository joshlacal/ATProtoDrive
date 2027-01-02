import Foundation

/// What this Mac can put back after a server was restored from a backup.
public struct DriveRepair: Sendable {
    /// Missing from the server or newer here. These will be put back.
    public let missing: [DriveItem]
    /// On neither the server nor this Mac.
    public let lost: [DriveItem]
    /// The newest version is on neither, but an earlier one is.
    public let outdated: [DriveItem]
    /// The drive after the repair.
    public let catalog: DriveCatalog
    /// The older copy, checked against its own head.
    public let server: DriveV3State
    /// The offline copy this was made from.
    public let localRevision: Int?
    /// Snapshot of the offline catalog used to inspect local versions during selective repair.
    public let localCatalog: DriveCatalog?

    /// Without an offline copy, nobody can say what the server lost.
    public var comparesFiles: Bool { localRevision != nil }

    public var selectableIDs: Set<UUID> {
        Set(missing.map(\.id)).union(outdated.map(\.id))
    }

    public var summary: String {
        func items(_ count: Int) -> String { "\(count.formatted()) \(count == 1 ? "item" : "items")" }
        guard comparesFiles else {
            return "This Mac has no offline copy, so Drive can't tell what is missing. You can open the server's copy as it is."
        }
        var parts: [String] = []
        if !missing.isEmpty { parts.append("Repair from This Mac puts back \(items(missing.count)).") }
        if !outdated.isEmpty {
            parts.append("\(items(outdated.count)) will have an earlier version, because the newest one can't be recovered.")
        }
        if !lost.isEmpty { parts.append("\(items(lost.count)) can't be recovered.") }
        return parts.isEmpty ? "Nothing on this Mac is missing from the server's copy." : parts.joined(separator: " ")
    }

    /// Where both sides have an item, this Mac's copy counts. Nothing the server has is removed, versions included.
    ///
    /// Another Mac may have repaired the drive already. `edited` then names the items changed here and not yet sent.
    /// For the rest the server's names and places count, and the newer contents do.
    public init(server: DriveV3State, local: DriveCatalog?, edited: Set<UUID>? = nil, removed: Set<UUID> = [],
                has: @Sendable (DriveVersion) async -> Bool) async throws {
        let theirs = try server.catalog()
        self.server = server
        localRevision = local?.revision
        localCatalog = local
        guard let local else {
            (missing, lost, outdated, catalog) = ([], [], [], theirs)
            return
        }
        var kept: [UUID: DriveItem] = [:], missing: [DriveItem] = [], lost: [DriveItem] = [], outdated: [DriveItem] = []
        for item in local.items.values {
            let there = theirs.items[item.id]
            guard there == nil || there?.kind == item.kind else { throw DriveError.invalidData }
            var mine = item
            if let edited, let there, !edited.contains(item.id) { mine = there }
            var isOutdated = false
            if !item.isFolder {
                var versions: [DriveVersion] = []
                for version in item.versions where await has(version) { versions.append(version) }
                let theirs = there?.versions ?? []
                guard let newest = versions.last else {
                    if there == nil { lost.append(item) } else { outdated.append(item) }
                    continue
                }
                isOutdated = newest.id != item.current?.id && !theirs.contains { $0.id == item.current?.id }
                if edited != nil, let current = theirs.last, !versions.contains(where: { $0.id == current.id }),
                   theirs.contains(where: { $0.id == newest.id }) || current.date > newest.date {
                    mine.versions = versions.filter { version in !theirs.contains { $0.id == version.id } } + theirs
                } else {
                    let known = Set(item.versions.map(\.id))
                    mine.versions = theirs.filter { !known.contains($0.id) } + versions
                }
            }
            kept[item.id] = mine
            if isOutdated { outdated.append(item) } else if mine != there { missing.append(mine) }
        }

        // Names here stay. A file only the server has makes way for them.
        var names: [UUID?: Set<String>] = [:]
        for item in kept.values where item.trashedAt == nil { names[item.parent, default: []].insert(DriveFormat.nameKey(item.name)) }
        for var item in theirs.items.values.sorted(by: { $0.id.uuidString < $1.id.uuidString }) where kept[item.id] == nil && !removed.contains(item.id) {
            if item.trashedAt == nil {
                item.name = try DriveCatalog.uniqueName(item.name, excluding: names[item.parent] ?? [])
                names[item.parent, default: []].insert(DriveFormat.nameKey(item.name))
            }
            kept[item.id] = item
        }
        catalog = try DriveCatalog(revision: theirs.revision, items: DriveV3State.settled(kept)).storedForm()
        try catalog.validate()
        func byName(_ a: DriveItem, _ b: DriveItem) -> Bool {
            a.name == b.name ? a.id.uuidString < b.id.uuidString : a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        self.missing = missing.sorted(by: byName)
        self.lost = lost.sorted(by: byName)
        self.outdated = outdated.sorted(by: byName)
    }

    public init(missing: [DriveItem], lost: [DriveItem], outdated: [DriveItem] = [], catalog: DriveCatalog, server: DriveV3State, localRevision: Int?, localCatalog: DriveCatalog? = nil) {
        (self.missing, self.lost, self.outdated) = (missing, lost, outdated)
        (self.catalog, self.server, self.localRevision, self.localCatalog) = (catalog, server, localRevision, localCatalog)
    }

    /// Returns a selective repair plan restoring only `selectedIDs` (plus any missing ancestor folders required
    /// for catalog validity) from this Mac, while preserving the server's copy for unchecked items.
    public func selecting(_ selectedIDs: Set<UUID>) throws -> DriveRepair {
        guard comparesFiles else { return self }
        let allSelectable = selectableIDs
        let chosen = selectedIDs.intersection(allSelectable)
        if chosen == allSelectable { return self }

        let theirs = try server.catalog()
        // Include any ancestor folders that exist in `catalog` (repaired) but are missing from `theirs`.
        var effectiveIDs = chosen
        for id in chosen {
            var cursor = catalog.items[id]?.parent
            while let parentID = cursor {
                if theirs.items[parentID] == nil, catalog.items[parentID] != nil {
                    effectiveIDs.insert(parentID)
                }
                cursor = catalog.items[parentID]?.parent
            }
        }

        var kept: [UUID: DriveItem] = [:]
        // Start with the server's catalog so nothing the server already has is ever deleted.
        for (id, item) in theirs.items {
            kept[id] = item
        }
        // Apply selected items from the repaired catalog.
        for id in effectiveIDs {
            if let repairedItem = catalog.items[id] {
                kept[id] = repairedItem
            }
        }
        // Ensure unique non-trashed names per parent folder after selective merge.
        var names: [UUID?: Set<String>] = [:]
        for id in effectiveIDs {
            if let item = kept[id], item.trashedAt == nil {
                names[item.parent, default: []].insert(DriveFormat.nameKey(item.name))
            }
        }
        for (id, var item) in kept.sorted(by: { $0.key.uuidString < $1.key.uuidString }) where !effectiveIDs.contains(id) {
            if item.trashedAt == nil {
                item.name = try DriveCatalog.uniqueName(item.name, excluding: names[item.parent] ?? [])
                names[item.parent, default: []].insert(DriveFormat.nameKey(item.name))
                kept[id] = item
            }
        }

        let selectiveCatalog = try DriveCatalog(revision: theirs.revision, items: DriveV3State.settled(kept)).storedForm()
        try selectiveCatalog.validate()
        let selectedMissing = missing.filter { effectiveIDs.contains($0.id) }
        let selectedOutdated = outdated.filter { effectiveIDs.contains($0.id) }
        return DriveRepair(
            missing: selectedMissing,
            lost: lost,
            outdated: selectedOutdated,
            catalog: selectiveCatalog,
            server: server,
            localRevision: localRevision,
            localCatalog: localCatalog
        )
    }
}

extension DriveV3Storage {
    /// Changes nothing. Throws `.conflict` when the server isn't behind any more.
    public func planRepair(from replica: DriveReplica?) async throws -> DriveRepair {
        let server = try await store.olderState()
        let local = try await replica?.catalog(of: spaceURI)
        let stored = server.storedVersions
        return try await DriveRepair(server: server, local: local) { version in
            if version.size == 0 { return true }
            if let known = stored[version.id] ?? version.copyOf.flatMap({ stored[$0] }) { return known.size == version.size }
            return await replica?.contains(version) == true
        }
    }

    /// First the offline copy records everything as edits to the older copy. Then the head moves past what any
    /// sync here has seen, and an ordinary sync sends the edits. An interruption leaves edits for the next sync.
    /// The other order would make the missing files look like files deleted on another Mac.
    public func repair(_ plan: DriveRepair, from replica: DriveReplica?, progress: @escaping DriveProgress) async throws -> DriveCatalog {
        if let revision = plan.localRevision {
            guard let replica else { throw DriveError.offline }
            try await replica.rebase(onto: plan.server.catalog(), with: plan.catalog, replacing: revision, space: spaceURI)
        }
        let next = try await store.accept(plan.server)
        remember(next)
        guard let replica, plan.localRevision != nil else { return try next.catalog() }
        return try await replica.sync(with: self, owner: replica.account, downloadAllBlocks: false, waitForLock: .seconds(10),
                                      progress: progress).catalog
    }
}
