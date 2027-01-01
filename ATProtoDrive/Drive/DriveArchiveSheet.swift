import Observation
import SwiftUI

/// A successful copy lets the user confirm a separate save even after the
/// clipboard changes. Only the button reflects the current clipboard owner.
struct DriveCodeCopyFeedback {
    static let lifetime = 60
    private(set) var generation: Int?
    private(set) var hasCopied = false
    private(set) var copiedAt: Date?

    mutating func record(_ changeCount: Int?) {
        record(changeCount, at: Date())
    }

    mutating func record(_ changeCount: Int?, at date: Date) {
        generation = changeCount
        hasCopied = changeCount != nil
        copiedAt = changeCount != nil ? date : nil
    }

    mutating func refresh(observing expected: Int, current: Int) {
        if generation == expected, current != expected {
            generation = nil
            copiedAt = nil
        }
    }

    /// Remaining seconds before Drive automatically clears the recovery code from the clipboard.
    func remainingSeconds(at now: Date = Date()) -> Int? {
        guard generation != nil, let copiedAt else { return nil }
        let elapsed = max(0, Int(now.timeIntervalSince(copiedAt).rounded(.down)))
        return max(0, Self.lifetime - elapsed)
    }
}

/// Comparison result between an archived item and the active `On My Mac` library.
enum DriveArchiveCollision: Equatable, Sendable {
    case new
    case identical
    case newerOnMac(Date)
    case olderOnMac(Date)
    case folderExists

    var label: String {
        switch self {
        case .new: "New"
        case .identical: "Identical"
        case .newerOnMac: "Newer on Mac"
        case .olderOnMac: "Older on Mac"
        case .folderExists: "In Library"
        }
    }

    var symbolName: String {
        switch self {
        case .new: "plus.circle"
        case .identical: "checkmark.circle"
        case .newerOnMac: "exclamationmark.triangle.fill"
        case .olderOnMac: "clock.arrow.circlepath"
        case .folderExists: "folder"
        }
    }

    var isConflict: Bool {
        switch self {
        case .newerOnMac, .olderOnMac: true
        case .new, .identical, .folderExists: false
        }
    }
}

/// Filter segment for the inline archive outline table.
enum DriveArchiveFilter: String, CaseIterable, Identifiable, Equatable, Sendable {
    case all = "All"
    case conflicts = "Conflicts"
    case new = "New"

    var id: String { rawValue }
}

/// Per-item conflict resolution choice shown in `DriveArchiveInspector`.
enum DriveArchiveConflictResolution: String, CaseIterable, Identifiable, Equatable, Sendable {
    case keepLocal = "Keep Local"
    case restoreCopy = "Restore Copy"
    case replace = "Replace"

    var id: String { rawValue }

    var explanation: String {
        switch self {
        case .keepLocal:
            "Skips restoring this file and keeps the existing copy in On My Mac untouched."
        case .restoreCopy:
            "Restores the archived file alongside your local copy as a numbered copy."
        case .replace:
            "Moves the existing local file to Trash and restores the archived version in its place."
        }
    }
}

/// Computed restore execution plan combining tree selection with per-item conflict resolutions.
struct DriveArchiveRestorePlan: Equatable, Sendable {
    /// `nil` restores the entire archive; otherwise restores only the specified catalog item IDs.
    let selection: Set<UUID>?
    /// Local `On My Mac` item IDs whose conflicting copies should be moved to Trash before restore.
    let localIDsToReplace: Set<UUID>
    /// True when every selected item was marked `Keep Local`, leaving nothing to restore.
    let isEmptySelection: Bool
}

/// Hierarchical node in a verified `.atdlock` archive tree.
struct DriveArchiveTreeNode: Identifiable, Sendable {
    enum Section: String, Sendable {
        case files = "Files"
        case trash = "Trash"
    }

    let id: UUID
    let item: DriveItem
    let section: Section
    let relativePath: String
    let depth: Int
    let children: [DriveArchiveTreeNode]
    let collision: DriveArchiveCollision
    let preOrderIndex: Int
    let descendantCount: Int
    let hasDescendantConflict: Bool

    var descendantRange: Range<Int> {
        (preOrderIndex + 1)..<(preOrderIndex + 1 + descendantCount)
    }
}

/// Flattened visible row for rendering the expandable archive tree.
struct DriveArchiveTreeRow: Identifiable, Sendable {
    let node: DriveArchiveTreeNode
    let hasChildren: Bool
    let isExpanded: Bool

    var id: UUID { node.id }
}

/// Pure, testable hierarchical tree model for verified Drive archives.
struct DriveArchiveTree: Sendable {
    enum SelectionState: Equatable, Sendable {
        case none
        case partial
        case all
    }

    struct SelectionSummary: Equatable, Sendable {
        let isFullArchive: Bool
        let fileCount: Int
        let folderCount: Int
        let trashedCount: Int
        let totalBytes: Int64
        let canExtractToFinder: Bool

        var effectiveItemCount: Int { fileCount + folderCount }
    }

    let filesRoots: [DriveArchiveTreeNode]
    let trashRoots: [DriveArchiveTreeNode]
    let allItemIDs: Set<UUID>
    let expandableFolderIDs: Set<UUID>
    let conflictCount: Int
    /// Flat DFS pre-order list of all node IDs across `filesRoots` followed by `trashRoots`.
    let preOrderIDs: [UUID]
    /// Maps each node ID to its index in `preOrderIDs`.
    let preOrderIndexByID: [UUID: Int]
    /// Maps archived item IDs in the `Files` section to the matching local `On My Mac` item at the same normalized path.
    let localMatchesByID: [UUID: DriveItem]
    /// Direct lookup of tree nodes by item ID.
    let nodesByID: [UUID: DriveArchiveTreeNode]
    /// Maps each node ID to the exclusive end index of its subtree in `preOrderIDs`.
    private let subtreeEndByID: [UUID: Int]
    /// Tree-structure parent map (roots in both Files and Trash sections are omitted).
    private let parentMap: [UUID: UUID]
    /// Direct child IDs in tree order.
    private let childrenMap: [UUID: [UUID]]

    static func normalizedPath(of item: DriveItem, in catalog: DriveCatalog) -> String {
        let components = catalog.ancestors(of: item).map(\.name) + [item.name]
        return components.map { DriveFormat.nameKey($0) }.joined(separator: "/")
    }

    static func build(archive: DriveCatalog, local: DriveCatalog?) -> DriveArchiveTree {
        var localByPath: [String: DriveItem] = [:]
        if let local {
            var localChildren: [UUID?: [DriveItem]] = [:]
            localChildren.reserveCapacity(local.items.count)
            for item in local.items.values where item.trashedAt == nil {
                localChildren[item.parent, default: []].append(item)
            }
            localByPath.reserveCapacity(local.items.count)
            func indexLocal(parentID: UUID?, normalizedPrefix: String, depth: Int) {
                guard depth < DriveFormat.maximumDepth, let children = localChildren[parentID] else { return }
                for item in children {
                    let component = DriveFormat.nameKey(item.name)
                    let normalized = normalizedPrefix.isEmpty ? component : "\(normalizedPrefix)/\(component)"
                    localByPath[normalized] = item
                    indexLocal(parentID: item.id, normalizedPrefix: normalized, depth: depth + 1)
                }
            }
            indexLocal(parentID: nil, normalizedPrefix: "", depth: 0)
        }

        var childrenByParent: [UUID?: [DriveItem]] = [:]
        childrenByParent.reserveCapacity(archive.items.count)
        for item in archive.items.values {
            let parentID = item.parent.flatMap { archive.items[$0] != nil ? $0 : nil }
            childrenByParent[parentID, default: []].append(item)
        }

        func itemOrder(_ lhs: DriveItem, _ rhs: DriveItem) -> Bool {
            if lhs.isFolder != rhs.isFolder { return lhs.isFolder }
            let order = lhs.name.localizedStandardCompare(rhs.name)
            return order == .orderedSame ? lhs.id.uuidString < rhs.id.uuidString : order == .orderedAscending
        }

        for key in childrenByParent.keys {
            childrenByParent[key]?.sort(by: itemOrder)
        }

        let itemCount = archive.items.count
        var preOrderIDs: [UUID] = []
        preOrderIDs.reserveCapacity(itemCount)
        var preOrderIndexByID: [UUID: Int] = [:]
        preOrderIndexByID.reserveCapacity(itemCount)
        var subtreeEndByID: [UUID: Int] = [:]
        subtreeEndByID.reserveCapacity(itemCount)
        var parentMap: [UUID: UUID] = [:]
        parentMap.reserveCapacity(itemCount)
        var childrenIDMap: [UUID: [UUID]] = [:]
        childrenIDMap.reserveCapacity(itemCount)
        var localMatchesByID: [UUID: DriveItem] = [:]
        var nodesByID: [UUID: DriveArchiveTreeNode] = [:]
        nodesByID.reserveCapacity(itemCount)
        var expandableIDs = Set<UUID>()
        var discoveredTrashRoots: [(item: DriveItem, displayPrefix: String)] = []
        var conflicts = 0

        func collision(
            for item: DriveItem,
            normalizedPath: String,
            inSection section: DriveArchiveTreeNode.Section
        ) -> DriveArchiveCollision {
            guard section == .files else { return .new }
            guard let existing = localByPath[normalizedPath] else { return .new }
            if item.isFolder && existing.isFolder {
                return .folderExists
            }
            if item.isFolder != existing.isFolder {
                return .newerOnMac(existing.modified)
            }
            if let archiveVersion = item.current, let localVersion = existing.current,
               archiveVersion.size == localVersion.size,
               archiveVersion.blocks == localVersion.blocks {
                return .identical
            }
            let archiveDate = item.current?.date ?? item.modified
            let localDate = existing.current?.date ?? existing.modified
            if localDate > archiveDate {
                return .newerOnMac(localDate)
            }
            return .olderOnMac(localDate)
        }

        func makeNode(
            _ item: DriveItem,
            section: DriveArchiveTreeNode.Section,
            depth: Int,
            parentInTree: UUID?,
            displayPrefix: String,
            normalizedPrefix: String
        ) -> DriveArchiveTreeNode {
            let myIndex = preOrderIDs.count
            preOrderIDs.append(item.id)
            preOrderIndexByID[item.id] = myIndex
            if let parentInTree {
                parentMap[item.id] = parentInTree
            }

            let displayPath = displayPrefix.isEmpty ? item.name : "\(displayPrefix)/\(item.name)"
            let normalizedPath: String
            if section == .files {
                let component = DriveFormat.nameKey(item.name)
                normalizedPath = normalizedPrefix.isEmpty ? component : "\(normalizedPrefix)/\(component)"
            } else {
                normalizedPath = ""
            }

            let rawChildren = depth < DriveFormat.maximumDepth ? (childrenByParent[item.id] ?? []) : []
            var childNodes: [DriveArchiveTreeNode] = []
            var anyChildConflict = false

            if section == .files {
                childNodes.reserveCapacity(rawChildren.count)
                for child in rawChildren {
                    if child.trashedAt != nil {
                        discoveredTrashRoots.append((item: child, displayPrefix: displayPath))
                    } else {
                        let node = makeNode(
                            child,
                            section: .files,
                            depth: depth + 1,
                            parentInTree: item.id,
                            displayPrefix: displayPath,
                            normalizedPrefix: normalizedPath
                        )
                        if node.collision.isConflict || node.hasDescendantConflict {
                            anyChildConflict = true
                        }
                        childNodes.append(node)
                    }
                }
            } else {
                childNodes.reserveCapacity(rawChildren.count)
                for child in rawChildren {
                    let node = makeNode(
                        child,
                        section: .trash,
                        depth: depth + 1,
                        parentInTree: item.id,
                        displayPrefix: displayPath,
                        normalizedPrefix: ""
                    )
                    if node.collision.isConflict || node.hasDescendantConflict {
                        anyChildConflict = true
                    }
                    childNodes.append(node)
                }
            }

            let subtreeEnd = preOrderIDs.count
            subtreeEndByID[item.id] = subtreeEnd
            let descendantCount = subtreeEnd - (myIndex + 1)
            childrenIDMap[item.id] = childNodes.map(\.id)
            if !childNodes.isEmpty {
                expandableIDs.insert(item.id)
            }

            if section == .files, let existing = localByPath[normalizedPath] {
                localMatchesByID[item.id] = existing
            }

            let itemCollision = collision(for: item, normalizedPath: normalizedPath, inSection: section)
            if itemCollision.isConflict {
                conflicts += 1
            }

            let node = DriveArchiveTreeNode(
                id: item.id,
                item: item,
                section: section,
                relativePath: displayPath,
                depth: depth,
                children: childNodes,
                collision: itemCollision,
                preOrderIndex: myIndex,
                descendantCount: descendantCount,
                hasDescendantConflict: anyChildConflict
            )
            nodesByID[item.id] = node
            return node
        }

        var filesRoots: [DriveArchiveTreeNode] = []
        let topLevel = childrenByParent[nil] ?? []
        filesRoots.reserveCapacity(topLevel.count)
        for item in topLevel {
            if item.trashedAt != nil {
                discoveredTrashRoots.append((item: item, displayPrefix: ""))
            } else {
                filesRoots.append(
                    makeNode(
                        item,
                        section: .files,
                        depth: 0,
                        parentInTree: nil,
                        displayPrefix: "",
                        normalizedPrefix: ""
                    )
                )
            }
        }

        discoveredTrashRoots.sort { itemOrder($0.item, $1.item) }
        let trashRoots = discoveredTrashRoots.map { entry in
            makeNode(
                entry.item,
                section: .trash,
                depth: 0,
                parentInTree: nil,
                displayPrefix: entry.displayPrefix,
                normalizedPrefix: ""
            )
        }

        return DriveArchiveTree(
            filesRoots: filesRoots,
            trashRoots: trashRoots,
            allItemIDs: Set(archive.items.keys),
            expandableFolderIDs: expandableIDs,
            conflictCount: conflicts,
            preOrderIDs: preOrderIDs,
            preOrderIndexByID: preOrderIndexByID,
            localMatchesByID: localMatchesByID,
            nodesByID: nodesByID,
            subtreeEndByID: subtreeEndByID,
            parentMap: parentMap,
            childrenMap: childrenIDMap
        )
    }

    func node(for id: UUID) -> DriveArchiveTreeNode? {
        nodesByID[id]
    }

    func localMatch(for id: UUID) -> DriveItem? {
        localMatchesByID[id]
    }

    func firstConflictOrFileID() -> UUID? {
        if let conflictID = preOrderIDs.first(where: { nodesByID[$0]?.collision.isConflict == true }) {
            return conflictID
        }
        if let fileID = preOrderIDs.first(where: { nodesByID[$0]?.item.isFolder == false }) {
            return fileID
        }
        return preOrderIDs.first
    }

    func descendantRange(of id: UUID) -> Range<Int> {
        guard let start = preOrderIndexByID[id], let end = subtreeEndByID[id], start + 1 <= end else {
            return 0..<0
        }
        return (start + 1)..<end
    }

    func descendantCount(of id: UUID) -> Int {
        descendantRange(of: id).count
    }

    func descendantIDs(of id: UUID) -> ArraySlice<UUID> {
        preOrderIDs[descendantRange(of: id)]
    }

    func parentID(of id: UUID) -> UUID? {
        parentMap[id]
    }

    func childIDs(of id: UUID) -> [UUID] {
        childrenMap[id] ?? []
    }

    func flattenedRows(
        section: DriveArchiveTreeNode.Section,
        expanded: Set<UUID>,
        filter: String
    ) -> [DriveArchiveTreeRow] {
        flattenedRows(section: section, expanded: expanded, filter: filter, statusFilter: .all)
    }

    func flattenedRows(
        section: DriveArchiveTreeNode.Section,
        expanded: Set<UUID>,
        filter: String,
        conflictsOnly: Bool
    ) -> [DriveArchiveTreeRow] {
        flattenedRows(
            section: section,
            expanded: expanded,
            filter: filter,
            statusFilter: conflictsOnly ? .conflicts : .all
        )
    }

    func flattenedRows(
        section: DriveArchiveTreeNode.Section,
        expanded: Set<UUID>,
        filter: String,
        statusFilter: DriveArchiveFilter
    ) -> [DriveArchiveTreeRow] {
        let roots = section == .files ? filesRoots : trashRoots
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)

        if query.isEmpty && statusFilter == .all {
            var rows: [DriveArchiveTreeRow] = []
            func visit(_ node: DriveArchiveTreeNode) {
                let hasChildren = !node.children.isEmpty
                let isExpanded = expanded.contains(node.id)
                rows.append(DriveArchiveTreeRow(node: node, hasChildren: hasChildren, isExpanded: isExpanded))
                if hasChildren && isExpanded {
                    for child in node.children { visit(child) }
                }
            }
            for root in roots { visit(root) }
            return rows
        }

        var rows: [DriveArchiveTreeRow] = []
        @discardableResult
        func visitFiltered(_ node: DriveArchiveTreeNode) -> Bool {
            let matchesQuery = query.isEmpty
                || node.item.name.localizedStandardContains(query)
                || node.relativePath.localizedStandardContains(query)
            let matchesStatus: Bool
            switch statusFilter {
            case .all:
                matchesStatus = true
            case .conflicts:
                matchesStatus = node.collision.isConflict
            case .new:
                matchesStatus = node.section == .files && node.collision == .new && !node.item.isFolder
            }
            let selfMatches = matchesQuery && matchesStatus

            let slotIndex = rows.count
            rows.append(DriveArchiveTreeRow(node: node, hasChildren: !node.children.isEmpty, isExpanded: false))
            var anyChildMatches = false
            for child in node.children where visitFiltered(child) {
                anyChildMatches = true
            }
            guard selfMatches || anyChildMatches else {
                rows.removeLast()
                return false
            }
            if anyChildMatches {
                rows[slotIndex] = DriveArchiveTreeRow(node: node, hasChildren: !node.children.isEmpty, isExpanded: true)
            }
            return true
        }
        for root in roots { visitFiltered(root) }
        return rows
    }

    func selectionState(for id: UUID, in selection: Set<UUID>) -> SelectionState {
        if selection.contains(id) {
            return .all
        }
        let range = descendantRange(of: id)
        guard !range.isEmpty else {
            return .none
        }
        var selectedCount = 0
        for index in range where selection.contains(preOrderIDs[index]) {
            selectedCount += 1
        }
        if selectedCount == 0 {
            return .none
        }
        return selectedCount == range.count ? .all : .partial
    }

    /// Computes exact item counts, effective byte total, and Finder extraction eligibility
    /// for either the full archive (`selection.isEmpty`) or a user subset.
    func selectionSummary(for selection: Set<UUID>, in catalog: DriveCatalog) -> SelectionSummary {
        let isFull = selection.isEmpty
        let effectiveIDs: Set<UUID>
        if isFull {
            effectiveIDs = Set(catalog.items.keys)
        } else {
            var expanded = selection
            for id in selection {
                expanded.formUnion(descendantIDs(of: id))
            }
            effectiveIDs = expanded
        }

        var files = 0
        var folders = 0
        var trashed = 0
        var bytes: Int64 = 0

        for id in effectiveIDs {
            guard let item = catalog.items[id] else { continue }
            if item.isFolder {
                folders += 1
            } else {
                files += 1
                bytes += item.current?.size ?? 0
            }
            if catalog.isTrashed(item) {
                trashed += 1
            }
        }

        let canExtract: Bool
        if isFull {
            canExtract = catalog.items.values.contains { $0.parent == nil && $0.trashedAt == nil }
        } else {
            canExtract = !selection.isEmpty && selection.allSatisfy { id in
                guard let item = catalog.items[id] else { return false }
                return !catalog.isTrashed(item)
            }
        }

        return SelectionSummary(
            isFullArchive: isFull,
            fileCount: files,
            folderCount: folders,
            trashedCount: trashed,
            totalBytes: bytes,
            canExtractToFinder: canExtract
        )
    }

    /// Toggles `id` with cascading folder selection while preserving exact child deselection
    /// when unchecking an item inside a previously selected folder.
    func toggleSelection(of id: UUID, in selection: inout Set<UUID>) {
        let descendants = descendantIDs(of: id)
        let currentlySelected = selectionState(for: id, in: selection) == .all

        if currentlySelected {
            // If an ancestor folder was selected as a whole, expand it into its remaining children first.
            var chain: [UUID] = []
            var cursor = parentID(of: id)
            while let parentID = cursor {
                chain.append(parentID)
                cursor = self.parentID(of: parentID)
            }
            for ancestorID in chain.reversed() where selection.contains(ancestorID) {
                selection.remove(ancestorID)
                for childID in childIDs(of: ancestorID) {
                    selection.insert(childID)
                }
            }
            selection.remove(id)
            for descendantID in descendants {
                selection.remove(descendantID)
            }
        } else {
            selection.insert(id)
            for descendantID in descendants {
                selection.insert(descendantID)
            }
            // Promote parent folders whose children are now all selected.
            var cursor = parentID(of: id)
            while let parentID = cursor {
                let children = childIDs(of: parentID)
                if !children.isEmpty && children.allSatisfy({ selection.contains($0) }) {
                    selection.insert(parentID)
                }
                cursor = self.parentID(of: parentID)
            }
        }
    }
}

/// Observable explorer state owned by `DriveArchiveSheet`.
/// Caches flattened rows so focus, preview loading, and selection changes never re-flatten the tree,
/// and tracks per-folder selected descendant counts so `selectionState(for:)` executes in O(1) time.
@MainActor @Observable
final class DriveArchiveExplorerState {
    private(set) var archiveTree: DriveArchiveTree?
    private(set) var expandedFolders: Set<UUID> = []
    private(set) var selection: Set<UUID> = []
    var focusedItemID: UUID?
    var loadingPreviewID: UUID?
    var statusFilter: DriveArchiveFilter = .all {
        didSet {
            if !suppressFlatten && oldValue != statusFilter {
                recomputeRows()
            }
        }
    }
    var conflictsOnly: Bool {
        get { statusFilter == .conflicts }
        set { statusFilter = newValue ? .conflicts : .all }
    }
    var search = "" {
        didSet {
            if !suppressFlatten && oldValue != search {
                recomputeRows()
            }
        }
    }

    private(set) var conflictResolutions: [UUID: DriveArchiveConflictResolution] = [:]
    private(set) var filesRows: [DriveArchiveTreeRow] = []
    private(set) var trashRows: [DriveArchiveTreeRow] = []
    private(set) var allVisibleRows: [DriveArchiveTreeRow] = []

    private var selectedDescendantCounts: [UUID: Int] = [:]

    @ObservationIgnored
    private var suppressFlatten = false

    @ObservationIgnored
    private(set) var flattenCount = 0

    var hasMatches: Bool { !allVisibleRows.isEmpty }
    var isSelective: Bool { !selection.isEmpty }

    func load(
        tree: DriveArchiveTree?,
        initialExpanded: Set<UUID>? = nil,
        initialSelection: Set<UUID> = [],
        initialFocusedID: UUID? = nil
    ) {
        suppressFlatten = true
        archiveTree = tree
        selection = initialSelection
        selectedDescendantCounts = [:]
        conflictResolutions = [:]
        focusedItemID = initialFocusedID
        loadingPreviewID = nil
        statusFilter = .all
        search = ""
        if let tree {
            expandedFolders = initialExpanded ?? Set(tree.filesRoots.filter { !$0.children.isEmpty }.map(\.id))
            if !initialSelection.isEmpty {
                rebuildSelectedDescendantCounts(in: tree)
            }
        } else {
            expandedFolders = []
        }
        suppressFlatten = false
        recomputeRows()
    }

    func reset() {
        load(tree: nil)
    }

    func resetFilters() {
        guard statusFilter != .all || !search.isEmpty else { return }
        suppressFlatten = true
        statusFilter = .all
        search = ""
        suppressFlatten = false
        recomputeRows()
    }

    func node(for id: UUID) -> DriveArchiveTreeNode? {
        archiveTree?.node(for: id)
    }

    func localMatch(for id: UUID) -> DriveItem? {
        archiveTree?.localMatch(for: id)
    }

    func resolution(for id: UUID) -> DriveArchiveConflictResolution {
        conflictResolutions[id] ?? .restoreCopy
    }

    func setResolution(_ resolution: DriveArchiveConflictResolution, for id: UUID) {
        if resolution == .restoreCopy {
            conflictResolutions.removeValue(forKey: id)
        } else {
            conflictResolutions[id] = resolution
        }
    }

    func resolvedRestorePlan() -> DriveArchiveRestorePlan {
        guard let tree = archiveTree else {
            return DriveArchiveRestorePlan(
                selection: selection.isEmpty ? nil : selection,
                localIDsToReplace: [],
                isEmptySelection: false
            )
        }

        let effectiveIDs: Set<UUID>
        if selection.isEmpty {
            effectiveIDs = tree.allItemIDs
        } else {
            var expanded = selection
            for id in selection {
                expanded.formUnion(tree.descendantIDs(of: id))
            }
            effectiveIDs = expanded
        }

        var excludedIDs = Set<UUID>()
        var localIDsToReplace = Set<UUID>()
        for id in effectiveIDs {
            guard let node = tree.node(for: id), node.collision.isConflict else { continue }
            switch resolution(for: id) {
            case .keepLocal:
                excludedIDs.insert(id)
            case .restoreCopy:
                break
            case .replace:
                if let local = tree.localMatch(for: id) {
                    localIDsToReplace.insert(local.id)
                }
            }
        }

        guard !excludedIDs.isEmpty else {
            return DriveArchiveRestorePlan(
                selection: selection.isEmpty ? nil : selection,
                localIDsToReplace: localIDsToReplace,
                isEmptySelection: false
            )
        }

        // Remove excluded items and any ancestor folders containing them so
        // DriveCatalog.recoverySelection recreates required parents without pulling
        // excluded children back in.
        var adjusted = effectiveIDs
        adjusted.subtract(excludedIDs)
        for excludedID in excludedIDs {
            var cursor = tree.parentID(of: excludedID)
            while let ancestorID = cursor {
                adjusted.remove(ancestorID)
                cursor = tree.parentID(of: ancestorID)
            }
        }

        return DriveArchiveRestorePlan(
            selection: adjusted,
            localIDsToReplace: localIDsToReplace,
            isEmptySelection: adjusted.isEmpty
        )
    }

    func toggleExpanded(_ id: UUID) {
        if expandedFolders.contains(id) {
            expandedFolders.remove(id)
        } else {
            expandedFolders.insert(id)
        }
        recomputeRows()
    }

    func setExpanded(_ ids: Set<UUID>) {
        guard expandedFolders != ids else { return }
        expandedFolders = ids
        recomputeRows()
    }

    func selectionState(for id: UUID) -> DriveArchiveTree.SelectionState {
        if selection.contains(id) {
            return .all
        }
        guard let tree = archiveTree else { return .none }
        let totalDescendants = tree.descendantCount(of: id)
        guard totalDescendants > 0 else { return .none }
        let selectedCount = selectedDescendantCounts[id] ?? 0
        if selectedCount <= 0 {
            return .none
        }
        return selectedCount == totalDescendants ? .all : .partial
    }

    func selectAll() {
        guard let tree = archiveTree else { return }
        selection = tree.allItemIDs
        var counts: [UUID: Int] = [:]
        counts.reserveCapacity(tree.preOrderIDs.count)
        for id in tree.preOrderIDs {
            let count = tree.descendantCount(of: id)
            if count > 0 {
                counts[id] = count
            }
        }
        selectedDescendantCounts = counts
    }

    func clearSelection() {
        guard !selection.isEmpty else { return }
        selection = []
        selectedDescendantCounts = [:]
    }

    func toggleSelection(of id: UUID) {
        guard let tree = archiveTree, tree.preOrderIndexByID[id] != nil else { return }
        let descendants = tree.descendantIDs(of: id)
        let currentlySelected = selectionState(for: id) == .all

        if currentlySelected {
            // If an ancestor folder was selected as a whole, expand it into its remaining children first.
            var chain: [UUID] = []
            var cursor = tree.parentID(of: id)
            while let parentID = cursor {
                chain.append(parentID)
                cursor = tree.parentID(of: parentID)
            }
            for ancestorID in chain.reversed() where selection.contains(ancestorID) {
                removeSingleFromSelection(ancestorID, in: tree)
                for childID in tree.childIDs(of: ancestorID) {
                    insertSingleIntoSelection(childID, in: tree)
                }
            }

            let wasSelected = selection.contains(id) ? 1 : 0
            let prevDescSelected = selectedDescendantCounts[id] ?? 0
            let removedCount = wasSelected + prevDescSelected

            selection.remove(id)
            selectedDescendantCounts.removeValue(forKey: id)
            for descendantID in descendants {
                selection.remove(descendantID)
                selectedDescendantCounts.removeValue(forKey: descendantID)
            }

            if removedCount > 0 {
                var ancestorCursor = tree.parentID(of: id)
                while let ancestorID = ancestorCursor {
                    let next = (selectedDescendantCounts[ancestorID] ?? 0) - removedCount
                    if next <= 0 {
                        selectedDescendantCounts.removeValue(forKey: ancestorID)
                    } else {
                        selectedDescendantCounts[ancestorID] = next
                    }
                    ancestorCursor = tree.parentID(of: ancestorID)
                }
            }
        } else {
            let prevDescSelected = selectedDescendantCounts[id] ?? 0
            let totalSubtreeNodes = 1 + descendants.count
            let newlySelected = totalSubtreeNodes - prevDescSelected

            selection.insert(id)
            if !descendants.isEmpty {
                selectedDescendantCounts[id] = descendants.count
            }
            for descendantID in descendants {
                selection.insert(descendantID)
                let count = tree.descendantCount(of: descendantID)
                if count > 0 {
                    selectedDescendantCounts[descendantID] = count
                }
            }

            if newlySelected > 0 {
                var ancestorCursor = tree.parentID(of: id)
                while let ancestorID = ancestorCursor {
                    selectedDescendantCounts[ancestorID, default: 0] += newlySelected
                    ancestorCursor = tree.parentID(of: ancestorID)
                }
            }

            // Promote parent folders whose children are now all selected.
            var promoteCursor = tree.parentID(of: id)
            while let ancestorID = promoteCursor {
                let children = tree.childIDs(of: ancestorID)
                if !children.isEmpty && children.allSatisfy({ selection.contains($0) }) {
                    insertSingleIntoSelection(ancestorID, in: tree)
                }
                promoteCursor = tree.parentID(of: ancestorID)
            }
        }
    }

    private func rebuildSelectedDescendantCounts(in tree: DriveArchiveTree) {
        var counts: [UUID: Int] = [:]
        for selectedID in selection {
            var cursor = tree.parentID(of: selectedID)
            while let ancestorID = cursor {
                counts[ancestorID, default: 0] += 1
                cursor = tree.parentID(of: ancestorID)
            }
        }
        selectedDescendantCounts = counts
    }

    private func insertSingleIntoSelection(_ id: UUID, in tree: DriveArchiveTree) {
        guard selection.insert(id).inserted else { return }
        var cursor = tree.parentID(of: id)
        while let ancestorID = cursor {
            selectedDescendantCounts[ancestorID, default: 0] += 1
            cursor = tree.parentID(of: ancestorID)
        }
    }

    private func removeSingleFromSelection(_ id: UUID, in tree: DriveArchiveTree) {
        guard selection.remove(id) != nil else { return }
        var cursor = tree.parentID(of: id)
        while let ancestorID = cursor {
            let next = (selectedDescendantCounts[ancestorID] ?? 0) - 1
            if next <= 0 {
                selectedDescendantCounts.removeValue(forKey: ancestorID)
            } else {
                selectedDescendantCounts[ancestorID] = next
            }
            cursor = tree.parentID(of: ancestorID)
        }
    }

    private func recomputeRows() {
        guard let tree = archiveTree else {
            filesRows = []
            trashRows = []
            allVisibleRows = []
            return
        }
        flattenCount += 1
        let nextFilesRows = tree.flattenedRows(
            section: .files,
            expanded: expandedFolders,
            filter: search,
            statusFilter: statusFilter
        )
        let nextTrashRows = statusFilter != .all
            ? []
            : tree.flattenedRows(
                section: .trash,
                expanded: expandedFolders,
                filter: search,
                statusFilter: .all
            )
        filesRows = nextFilesRows
        trashRows = nextTrashRows
        allVisibleRows = nextFilesRows + nextTrashRows
    }
}

/// Target destination for restoring a verified `.drive` `.atdlock` archive.
enum DriveArchiveRestoreDestination: Hashable, Identifiable, Sendable {
    case local
    case cloudDrive(accountDID: String, handle: String)
    case teamDrive(accountDID: String, accountHandle: String, metadata: TeamDriveMetadata)

    var id: String {
        switch self {
        case .local:
            "local"
        case .cloudDrive(let did, _):
            "cloud|\(did)"
        case .teamDrive(let did, _, let metadata):
            "team|\(did)|\(metadata.spaceURI)"
        }
    }

    var browserSource: BrowserSource {
        switch self {
        case .local:
            .global(.localDrive)
        case .cloudDrive(let did, _):
            .account(did: did, destination: .drive)
        case .teamDrive(let did, _, _):
            .account(did: did, destination: .teamDrives)
        }
    }

    var shortName: String {
        switch self {
        case .local:
            return "On My Mac"
        case .cloudDrive(let did, let handle):
            let label = handle.isEmpty ? did : "@\(handle)"
            return "My Drive — \(label)"
        case .teamDrive(_, _, let metadata):
            return metadata.displayTitle
        }
    }

    var buttonTargetName: String {
        switch self {
        case .local: "This Mac"
        case .cloudDrive: "My Drive"
        case .teamDrive: "Team Drive"
        }
    }

    var selectiveButtonTargetName: String {
        switch self {
        case .local: "Mac"
        case .cloudDrive: "My Drive"
        case .teamDrive: "Team Drive"
        }
    }

    var symbolName: String {
        switch self {
        case .local: "internaldrive"
        case .cloudDrive: "icloud"
        case .teamDrive: "folder.badge.person.crop"
        }
    }

    var accountDID: String? {
        switch self {
        case .local: nil
        case .cloudDrive(let did, _): did
        case .teamDrive(let did, _, _): did
        }
    }

    var isCloud: Bool {
        self != .local
    }
}

/// Readiness state for a restore destination before committing blocks.
enum DriveArchiveRestoreReadiness: Equatable, Sendable {
    case ready
    case checking
    case locked
    case readOnly
    case unavailable(String)

    var isReady: Bool {
        self == .ready
    }

    var statusSuffix: String {
        switch self {
        case .ready: "Unlocked"
        case .checking: "Checking…"
        case .locked: "Locked"
        case .readOnly: "Read-only"
        case .unavailable: "Unavailable"
        }
    }

    var blockingMessage: String? {
        switch self {
        case .ready:
            nil
        case .checking:
            "Checking Labyrinth vault status and write access for this destination…"
        case .locked:
            "This drive’s Labyrinth vault is locked on this Mac. Unlock it in ATProtoDrive before restoring to it."
        case .readOnly:
            "You have read-only access to this Team Shared Drive. Choose On My Mac or a writable drive to restore."
        case .unavailable(let reason):
            reason
        }
    }
}

/// Thin compatibility wrapper forwarding to `DriveArchiveWorkspaceView` so existing
/// tests and previews continue to compile and render identically while all production
/// entry points route inline via `BrowserSession.openArchiveSession(_:)`.
struct DriveArchiveSheet: View {
    let source: DriveArchive.Source?
    let library: DriveLibrary
    let store: BackupStore
    let queue: TransferQueue
    var accounts: Set<String> = []
    var isSelection = false
    var attachment: DriveArchive.Attachment?
    var initialURL: URL?
    var onRestoredFiles: (@MainActor (BrowserSource) -> Void)?

    #if DEBUG
    private let previewSummary: DriveArchive.Summary?
    private let previewTree: DriveArchiveTree?
    private let previewInputURL: URL?
    private let previewSelection: Set<UUID>
    #endif

    @Environment(\.dismiss) private var dismiss

    init(
        source: DriveArchive.Source?,
        library: DriveLibrary,
        store: BackupStore,
        queue: TransferQueue,
        accounts: Set<String> = [],
        isSelection: Bool = false,
        attachment: DriveArchive.Attachment? = nil,
        initialURL: URL? = nil,
        onRestoredFiles: (@MainActor (BrowserSource) -> Void)? = nil
    ) {
        self.source = source
        self.library = library
        self.store = store
        self.queue = queue
        self.accounts = accounts
        self.isSelection = isSelection
        self.attachment = attachment
        self.initialURL = initialURL
        self.onRestoredFiles = onRestoredFiles
        #if DEBUG
        self.previewSummary = nil
        self.previewTree = nil
        self.previewInputURL = nil
        self.previewSelection = []
        #endif
    }

    #if DEBUG
    init(
        previewVerifiedSummary: DriveArchive.Summary,
        previewTree: DriveArchiveTree,
        previewInputURL: URL,
        previewSelection: Set<UUID> = [],
        library: DriveLibrary,
        store: BackupStore,
        queue: TransferQueue
    ) {
        self.source = nil
        self.library = library
        self.store = store
        self.queue = queue
        self.initialURL = previewInputURL
        self.previewSummary = previewVerifiedSummary
        self.previewTree = previewTree
        self.previewInputURL = previewInputURL
        self.previewSelection = previewSelection
    }
    #endif

    var body: some View {
        Group {
            #if DEBUG
            if let previewSummary, let previewTree, let previewInputURL {
                DriveArchiveWorkspaceView(
                    previewVerifiedSummary: previewSummary,
                    previewTree: previewTree,
                    previewInputURL: previewInputURL,
                    previewSelection: previewSelection,
                    library: library,
                    store: store,
                    queue: queue
                )
            } else {
                liveWorkspace
            }
            #else
            liveWorkspace
            #endif
        }
        .frame(minWidth: 680, idealWidth: 960, minHeight: 520, idealHeight: 680)
    }

    private var liveWorkspace: some View {
        DriveArchiveWorkspaceView(
            archiveSession: ActiveArchiveSession(
                source: source,
                accounts: accounts,
                isSelection: isSelection,
                attachment: attachment,
                initialURL: initialURL,
                originLabel: "Backups",
                onRestoredFiles: onRestoredFiles
            ),
            library: library,
            store: store,
            queue: queue,
            onClose: { dismiss() }
        )
    }

    @discardableResult
    nonisolated static func copyRecoveryCode(
        _ code: String,
        clearAfter: TimeInterval = SecurePasteboard.defaultClearDelay,
        pasteboard: any PasteboardWriting = AppKitPasteboard(),
        schedule: SecurePasteboard.Scheduler = SecurePasteboard.defaultScheduler
    ) -> Int? {
        SecurePasteboard.copySecret(
            code,
            clearAfter: clearAfter,
            pasteboard: pasteboard,
            schedule: schedule
        )
    }
}
