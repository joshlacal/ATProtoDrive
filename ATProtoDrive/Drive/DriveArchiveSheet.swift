import AppKit
import Observation
import QuickLook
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

            let itemCollision = collision(for: item, normalizedPath: normalizedPath, inSection: section)
            if itemCollision.isConflict {
                conflicts += 1
            }

            return DriveArchiveTreeNode(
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
            subtreeEndByID: subtreeEndByID,
            parentMap: parentMap,
            childrenMap: childrenIDMap
        )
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
        flattenedRows(section: section, expanded: expanded, filter: filter, conflictsOnly: false)
    }

    func flattenedRows(
        section: DriveArchiveTreeNode.Section,
        expanded: Set<UUID>,
        filter: String,
        conflictsOnly: Bool
    ) -> [DriveArchiveTreeRow] {
        let roots = section == .files ? filesRoots : trashRoots
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)

        if query.isEmpty && !conflictsOnly {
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
            let matchesConflict = !conflictsOnly || node.collision.isConflict
            let selfMatches = matchesQuery && matchesConflict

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
    var conflictsOnly = false {
        didSet {
            if !suppressFlatten && oldValue != conflictsOnly {
                recomputeRows()
            }
        }
    }
    var search = "" {
        didSet {
            if !suppressFlatten && oldValue != search {
                recomputeRows()
            }
        }
    }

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
        focusedItemID = initialFocusedID
        loadingPreviewID = nil
        conflictsOnly = false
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
        guard conflictsOnly || !search.isEmpty else { return }
        suppressFlatten = true
        conflictsOnly = false
        search = ""
        suppressFlatten = false
        recomputeRows()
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
            conflictsOnly: conflictsOnly
        )
        let nextTrashRows = conflictsOnly
            ? []
            : tree.flattenedRows(
                section: .trash,
                expanded: expandedFolders,
                filter: search,
                conflictsOnly: false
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

struct DriveArchiveSheet: View {
    private enum OperationPipeline: Equatable {
        case exportLocal
        case exportFinder
        case exportCloud
        case verify
        case extract
        case restore

        var phases: [DriveArchive.Phase] {
            switch self {
            case .exportLocal: [.encrypting, .verifying]
            case .exportFinder: [.scanning, .encrypting, .verifying]
            case .exportCloud: [.encrypting, .verifying, .uploading]
            case .verify: [.verifying]
            case .extract: [.verifying, .extracting]
            case .restore: [.verifying, .restoring]
            }
        }

        func shortLabel(for phase: DriveArchive.Phase) -> String {
            switch phase {
            case .scanning: "Scan"
            case .encrypting: "Encrypt"
            case .verifying: "Verify"
            case .uploading: "Upload"
            case .restoring: "Restore"
            case .extracting: "Extract"
            }
        }
    }

    let source: DriveArchive.Source?
    let library: DriveLibrary
    let store: BackupStore
    let queue: TransferQueue
    var accounts: Set<String> = []
    var isSelection = false
    var attachment: DriveArchive.Attachment?
    var initialURL: URL?
    var onRestoredFiles: ((BrowserSource) -> Void)?

    @Environment(AccountStore.self) private var accountStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scratch: URL?
    @State private var code = ""
    @State private var backupName = DriveArchive.Name()
    @State private var phase: DriveArchive.Phase?
    @State private var activePipeline: OperationPipeline?
    @State private var savedCode = false
    @State private var showCode = false
    @State private var showEnteredCode = false
    @State private var copyFeedback = DriveCodeCopyFeedback()
    @State private var copyTickNow = Date()
    @State private var copiedFilename = false
    @State private var filenameCopyTask: Task<Void, Never>?
    @State private var input: URL?
    @State private var hovering = false
    @State private var summary: DriveArchive.Summary?
    @State private var explorer = DriveArchiveExplorerState()
    @FocusState private var searchFocused: Bool
    @FocusState private var codeFieldFocused: Bool
    @State private var previewURL: URL?
    @State private var previewDirectory: URL?
    @State private var previewTask: Task<Void, Never>?
    @State private var success: String?
    @State private var output: URL?
    @State private var restoredSource: BrowserSource?
    @State private var selectedRestoreDestination: DriveArchiveRestoreDestination = .local
    @State private var userSelectedRestoreDestination = false
    @State private var availableTeamDrives: [TeamDrivesModel.AccountTeamDrive] = []
    @State private var restoreReadiness: [DriveArchiveRestoreDestination: DriveArchiveRestoreReadiness] = [.local: .ready]
    @State private var targetCatalogs: [DriveArchiveRestoreDestination: DriveCatalog] = [:]
    @State private var destinationProbeTask: Task<Void, Never>?
    @State private var problem: String?
    @State private var job: UUID?
    @State private var task: Task<Void, Never>?

    init(
        source: DriveArchive.Source?,
        library: DriveLibrary,
        store: BackupStore,
        queue: TransferQueue,
        accounts: Set<String> = [],
        isSelection: Bool = false,
        attachment: DriveArchive.Attachment? = nil,
        initialURL: URL? = nil,
        onRestoredFiles: ((BrowserSource) -> Void)? = nil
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
        _input = State(initialValue: previewInputURL)
        _summary = State(initialValue: previewVerifiedSummary)
        let previewExplorer = DriveArchiveExplorerState()
        previewExplorer.load(
            tree: previewTree,
            initialExpanded: previewTree.expandableFolderIDs,
            initialSelection: previewSelection,
            initialFocusedID: previewTree.filesRoots.first?.children.first?.id ?? previewTree.filesRoots.first?.id
        )
        _explorer = State(initialValue: previewExplorer)
    }
    #endif

    private var creating: Bool { source != nil }
    private var isVerifiedDriveTree: Bool { summary?.catalog != nil && success == nil }
    private var isSelective: Bool { explorer.isSelective }
    private var practiceCode: String? { DriveRecoveryResources.practiceCode(for: input) }
    private var recoveryCode: String { practiceCode ?? code }
    private var busy: Bool { task != nil || job != nil }

    private var selectedRestoreReadiness: DriveArchiveRestoreReadiness {
        if selectedRestoreDestination == .local { return .ready }
        return restoreReadiness[selectedRestoreDestination] ?? .checking
    }

    private var restoreActionTitle: String {
        if summary?.kind == .repository {
            return "Restore to This Mac"
        }
        if isSelective {
            return "Restore Selected to \(selectedRestoreDestination.selectiveButtonTargetName)"
        }
        return "Restore to \(selectedRestoreDestination.buttonTargetName)"
    }

    private var canCommitRestore: Bool {
        if summary?.kind == .repository {
            return !busy
        }
        return !busy && selectedRestoreReadiness.isReady
    }

    private var reportPhase: DriveArchive.PhaseHandler {
        { @MainActor step in
            phase = step
            if let jobID = job {
                queue.updatePhase(step.rawValue, for: jobID)
            }
        }
    }

    private var title: String {
        if success != nil { return "Complete" }
        if isSelection { return "Back Up Selection" }
        if practiceCode != nil { return "Practice Restore" }
        return creating ? "Create Encrypted Backup" : "Verify or Restore"
    }

    private var currentStepIndex: Int {
        if success != nil { return 2 }
        if creating {
            return busy ? 1 : 0
        } else {
            return summary == nil ? 0 : 1
        }
    }

    private var stepTitles: [String] {
        if creating {
            return ["1. Save Code", "2. Encrypt", "3. Done"]
        }
        return ["1. Verify", "2. Restore", "3. Done"]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            sheetHeader

            if let success {
                completionView(message: success)
            } else if isVerifiedDriveTree {
                recovery
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if let source { creation(source) } else { recovery }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 2)
                    .padding(.vertical, 2)
                }
                .scrollBounceBehavior(.basedOnSize)
            }

            if let problem {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(DriveTheme.destructiveRed)
                        .padding(.top, 1)
                    Text(problem)
                        .font(.callout)
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(DriveTheme.destructiveRed.opacity(0.09), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        .strokeBorder(DriveTheme.destructiveRed.opacity(0.32), lineWidth: 1)
                )
            }

            if busy {
                multiPhaseProgressPanel
            }

            Divider()
            footerBar
        }
        .padding(22)
        .background(DriveTheme.workspaceCanvas)
        .frame(
            minWidth: isVerifiedDriveTree ? 690 : 540,
            idealWidth: isVerifiedDriveTree ? 740 : 560,
            minHeight: isVerifiedDriveTree ? 620 : (creating ? 500 : 560),
            idealHeight: isVerifiedDriveTree ? 680 : (creating ? 516 : 568)
        )
        .interactiveDismissDisabled(busy)
        .quickLookPreview($previewURL)
        .onChange(of: previewURL) { old, new in
            if old != nil && new == nil {
                cleanUpPreview()
            }
        }
        .onAppear {
            if let initialURL, !creating, input == nil { input = initialURL }
            if creating, code.isEmpty {
                do { code = try LabyrinthFrames.generateCode() }
                catch { problem = DriveBrowser.describe(error) }
            }
            if !creating && input != nil && practiceCode == nil && summary == nil {
                codeFieldFocused = true
            }
        }
        .onDisappear {
            filenameCopyTask?.cancel()
            filenameCopyTask = nil
            destinationProbeTask?.cancel()
            destinationProbeTask = nil
            previewTask?.cancel()
            cleanUpPreview()
            task?.cancel()
            code = ""
            if let scratch { try? FileManager.default.removeItem(at: scratch) }
        }
        .task {
            if let attachment, input == nil {
                do {
                    let folder = try DriveArchive.scratchDirectory()
                    scratch = folder
                    input = try await queue.driveOperation(
                        "Opening encrypted backup",
                        accounts: accounts,
                        kind: .blobDownload,
                        onStart: { job = $0 },
                        perform: { report in
                            try await attachment.materialize(in: folder, progress: report)
                        }
                    )
                    if practiceCode == nil {
                        codeFieldFocused = true
                    }
                } catch { problem = DriveBrowser.describe(error) }
                job = nil
            }
        }
    }

    // MARK: - Header & Stepper

    private var sheetHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill((success == nil ? Color.indigo : DriveTheme.encryptedGreen).opacity(0.14))
                    .frame(width: 44, height: 44)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder((success == nil ? Color.indigo : DriveTheme.encryptedGreen).opacity(0.32), lineWidth: 1)
                    )
                Image(systemName: success == nil ? "lock.shield.fill" : "checkmark.seal.fill")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(success == nil ? AnyShapeStyle(DriveTheme.vaultIndigoGradient) : AnyShapeStyle(DriveTheme.encryptedGreen))
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.title2.bold())
                Text("Labyrinth · Offline verified recovery")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            stepPillTrail
        }
    }

    private var stepPillTrail: some View {
        HStack(spacing: 6) {
            ForEach(Array(stepTitles.enumerated()), id: \.offset) { index, label in
                let isComplete = index < currentStepIndex
                let isCurrent = index == currentStepIndex
                HStack(spacing: 4) {
                    if isComplete {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(DriveTheme.encryptedGreen)
                    }
                    Text(label)
                        .font(.caption2.weight(isCurrent ? .semibold : .regular))
                        .foregroundStyle(
                            isCurrent ? Color.primary : (isComplete ? DriveTheme.encryptedGreen : Color.secondary)
                        )
                        .lineLimit(1)
                }
                .fixedSize()
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    isCurrent ? DriveTheme.selectionFill : DriveTheme.subtleSurfaceFill,
                    in: Capsule()
                )
                .overlay(
                    Capsule()
                        .strokeBorder(isCurrent ? DriveTheme.systemAccent.opacity(0.45) : DriveTheme.hairlineDivider, lineWidth: 1)
                )
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Step \(currentStepIndex + 1) of \(stepTitles.count): \(stepTitles[currentStepIndex])")
    }

    // MARK: - Multi-Phase Progress Panel

    private var multiPhaseProgressPanel: some View {
        let record = job.flatMap { queue.job(id: $0) }
        let phaseTitle: String = {
            if phase == .restoring && summary?.kind == .drive {
                return "Restoring to \(selectedRestoreDestination.shortName)"
            }
            return phase?.rawValue ?? record?.title ?? "Working…"
        }()
        let total = record?.totalBytes ?? 0
        let completed = record?.bytesCompleted ?? 0

        return VStack(alignment: .leading, spacing: 8) {
            if let pipeline = activePipeline, pipeline.phases.count > 1 {
                let currentIdx = phase.flatMap { pipeline.phases.firstIndex(of: $0) } ?? 0
                HStack(spacing: 12) {
                    ForEach(Array(pipeline.phases.enumerated()), id: \.offset) { idx, step in
                        let done = idx < currentIdx
                        let active = idx == currentIdx
                        HStack(spacing: 5) {
                            if done {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(DriveTheme.encryptedGreen)
                            } else if active {
                                ProgressView()
                                    .controlSize(.mini)
                                    .scaleEffect(0.75)
                                    .frame(width: 11, height: 11)
                            } else {
                                Circle()
                                    .strokeBorder(Color.secondary.opacity(0.4), lineWidth: 1)
                                    .frame(width: 9, height: 9)
                            }
                            Text(pipeline.shortLabel(for: step))
                                .font(.caption.weight(active ? .semibold : .regular))
                                .foregroundStyle(active ? .primary : (done ? DriveTheme.encryptedGreen : .secondary))
                        }
                        if idx < pipeline.phases.count - 1 {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    Spacer()
                }
            }

            HStack(spacing: 10) {
                Text(phaseTitle)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Spacer()
                if total > 0 {
                    let fraction = min(1.0, max(0.0, Double(completed) / Double(total)))
                    Text("\(ByteCountFormatter.string(fromByteCount: completed, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    Text(fraction, format: .percent.precision(.fractionLength(0)))
                        .font(.system(.caption, design: .monospaced).weight(.medium))
                        .foregroundStyle(DriveTheme.systemAccent)
                        .monospacedDigit()
                        .frame(width: 36, alignment: .trailing)
                }
            }

            if total > 0 {
                ProgressView(value: min(Double(completed), Double(total)), total: Double(total))
                    .progressViewStyle(.linear)
                    .tint(DriveTheme.systemAccent)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                    .tint(DriveTheme.systemAccent)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
        )
    }

    // MARK: - Footer

    private var footerBar: some View {
        let selectionSummary: DriveArchiveTree.SelectionSummary? = {
            guard isVerifiedDriveTree, let catalog = summary?.catalog, let tree = explorer.archiveTree else { return nil }
            return tree.selectionSummary(for: explorer.selection, in: catalog)
        }()

        return HStack(spacing: 10) {
            if let sel = selectionSummary {
                let bytesText = ByteCountFormatter.string(fromByteCount: sel.totalBytes, countStyle: .file)
                VStack(alignment: .leading, spacing: 2) {
                    if sel.isFullArchive {
                        Text("All \(sel.effectiveItemCount) \(sel.effectiveItemCount == 1 ? "item" : "items") · \(bytesText)")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                            .monospacedDigit()
                    } else {
                        Text("\(sel.effectiveItemCount) selected (\(sel.fileCount) \(sel.fileCount == 1 ? "file" : "files"), \(sel.folderCount) \(sel.folderCount == 1 ? "folder" : "folders")) · \(bytesText)")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                            .monospacedDigit()
                    }
                    if !sel.canExtractToFinder && sel.trashedCount > 0 {
                        Text("Deselect Trash items to enable Save to Finder, or use \(restoreActionTitle).")
                            .font(.caption2)
                            .foregroundStyle(DriveTheme.conflictAmber)
                    }
                }
            }

            Spacer()

            if success != nil {
                if let restoredSource, let onRestoredFiles {
                    Button("View Files") { dismiss(); onRestoredFiles(restoredSource) }
                        .buttonStyle(.bordered)
                }
                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            } else {
                Button(busy ? "Cancel Operation" : "Cancel") {
                    if busy {
                        task?.cancel()
                        if let job { queue.cancel(jobID: job) }
                    } else { dismiss() }
                }
                .keyboardShortcut(.cancelAction)

                if let source {
                    Menu("Other Locations") {
                        Button("Save to Custom Folder…", systemImage: "folder") {
                            export(source, local: false)
                        }
                        if accounts.isEmpty && !accountStore.accounts.isEmpty {
                            Divider()
                            Section("My Drive") {
                                ForEach(accountStore.accounts) { account in
                                    Button(account.handle) { exportToDrive(source, account: account) }
                                }
                            }
                        }
                    }
                    .fixedSize()
                    .disabled(!savedCode || code.isEmpty || busy)

                    Button(library.isSample ? "Save to Temporary Library" : "Save to Backups on This Mac") {
                        export(source, local: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!savedCode || code.isEmpty || busy)
                } else if let summary {
                    if let catalog = summary.catalog {
                        let extractEnabled = !busy && canExtract(catalog)
                        Button("Save to Finder…") { extract() }
                            .buttonStyle(.bordered)
                            .disabled(!extractEnabled)
                            .help(
                                extractEnabled
                                    ? "Extract current active files directly to a Finder folder (skips Trash and version history)"
                                    : "Save to Finder extracts active files only — deselect Trash items to enable"
                            )
                    }
                    Button(restoreActionTitle) { restore() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canCommitRestore)
                        .help(
                            summary.kind == .repository
                                ? "Restore verified repository package into Backups on this Mac"
                                : "Import files, version history, and Trash into \(selectedRestoreDestination.shortName) without overwriting existing items"
                        )
                } else {
                    Button("Verify Backup") { verify() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(input == nil || recoveryCode.isEmpty || busy)
                }
            }
        }
    }

    // MARK: - Step 3: Completion

    private func completionView(message: String) -> some View {
        VStack(spacing: 16) {
            Spacer(minLength: 8)
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 52))
                .foregroundStyle(DriveTheme.encryptedGreen)
                .accessibilityHidden(true)

            Text(message)
                .font(.body)
                .textSelection(.enabled)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)

            if let output {
                VStack(spacing: 10) {
                    Text(output.lastPathComponent)
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control))

                    Button("Reveal in Finder", systemImage: "folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([output])
                    }
                    .buttonStyle(.bordered)
                }
            }
            Spacer(minLength: 8)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Step 1 (Creation Ceremony)

    @ViewBuilder private func creation(_ source: DriveArchive.Source) -> some View {
        switch source {
        case .drive(let catalog, _):
            let count = catalog.items.count
            let quantity = "\(count) \(count == 1 ? "item" : "items")"
            let bytes = ByteCountFormatter.string(fromByteCount: catalog.byteCount, countStyle: .file)
            if isSelection {
                Text("Encrypt \(quantity) (\(bytes)) in your selection, including previous versions and folder contents. Trash and unselected items are excluded.")
                    .font(.callout)
                    .monospacedDigit()
            } else {
                Text("Include \(quantity) (\(bytes)) with file contents, previous versions, and Trash. Existing files stay unchanged.")
                    .font(.callout)
                    .monospacedDigit()
            }
        case .finder(let urls):
            let label = urls.count == 1 ? "“\(urls[0].lastPathComponent)”" : "\(urls.count) selected items"
            Text("Encrypt \(label) directly from Finder, including hidden files inside folders. Originals stay in place and no copy is added to On My Mac.")
                .font(.callout)
                .lineLimit(5)
                .truncationMode(.middle)
        case .repository:
            Text("Create an encrypted .atdlock copy of these repository records. The original local package remains unencrypted and referenced blobs are not downloaded.")
                .font(.callout)
        }

        HStack(spacing: 10) {
            Text("Filename")
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
            Text(backupName.filename)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            Button {
                copyFilename()
            } label: {
                Label(copiedFilename ? "Copied" : "Copy Name", systemImage: copiedFilename ? "checkmark" : "doc.on.doc")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(copiedFilename ? DriveTheme.encryptedGreen : DriveTheme.systemAccent)
            }
            .buttonStyle(.borderless)
            .help("Copy the archive filename to pair with the recovery code in your password manager")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
        )

        let isCopiedOnClipboard = copyFeedback.generation != nil
        let remainingSecs = copyFeedback.remainingSeconds(at: copyTickNow)

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Recovery Code")
                    .font(.headline)
                Text("40 chars")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.quaternary.opacity(0.6), in: Capsule())

                Spacer()

                Button {
                    showCode.toggle()
                } label: {
                    Label(showCode ? "Hide" : "Reveal", systemImage: showCode ? "eye.slash" : "eye")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    copyCode()
                } label: {
                    Label(
                        isCopiedOnClipboard ? "Copied" : "Copy Code",
                        systemImage: isCopiedOnClipboard ? "checkmark" : "doc.on.doc"
                    )
                    .foregroundStyle(isCopiedOnClipboard ? DriveTheme.encryptedGreen : .primary)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .task(id: copyFeedback.generation) {
                    guard let generation = copyFeedback.generation else { return }
                    copyTickNow = Date()
                    // Observe ownership only while the feedback is visible. Expiry
                    // remains independent of the sheet’s lifetime.
                    while copyFeedback.generation == generation {
                        do { try await Task.sleep(for: .seconds(1)) } catch { return }
                        copyTickNow = Date()
                        copyFeedback.refresh(observing: generation, current: NSPasteboard.general.changeCount)
                    }
                }
            }

            Group {
                if showCode {
                    Text(code)
                } else {
                    Text(String(repeating: "•••• ", count: 10).trimmingCharacters(in: .whitespaces))
                        .textSelection(.disabled)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Recovery code hidden")
                }
            }
            .font(.system(.body, design: .monospaced))
            .lineSpacing(5)
            .fixedSize(horizontal: false, vertical: true)
            .privacySensitive()
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DriveTheme.inputSurface.opacity(0.65), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control))
            .overlay(
                RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
                    .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
            )

            HStack(spacing: 6) {
                if isCopiedOnClipboard, let remainingSecs {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(DriveTheme.encryptedGreen)
                    Text("Copied to clipboard · auto-clears in \(remainingSecs)s")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(DriveTheme.encryptedGreen)
                        .monospacedDigit()
                } else {
                    Image(systemName: "timer")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Drive automatically clears copied recovery codes from the clipboard after \(DriveCodeCopyFeedback.lifetime) seconds.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
        .background(DriveTheme.elevatedControlFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                .strokeBorder(isCopiedOnClipboard ? DriveTheme.encryptedGreen.opacity(0.45) : DriveTheme.hairlineDivider, lineWidth: 1)
        )

        Text("Save the recovery code under this filename in your password manager. Anyone with both the file and the code can open it, and Drive cannot replace a lost code.")
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

        let canConfirmSaved = showCode || copyFeedback.hasCopied || savedCode
        VStack(alignment: .leading, spacing: 4) {
            Toggle("I saved the recovery code separately", isOn: $savedCode)
                .toggleStyle(.checkbox)
                .font(.body.weight(.medium))
                .disabled(busy || !canConfirmSaved)

            if !canConfirmSaved {
                Text("Copy or reveal the recovery code above before confirming.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 20)
            }
        }
    }

    // MARK: - Step 1 & 2 (Verify & Selective Restore)

    private var recovery: some View {
        VStack(alignment: .leading, spacing: 12) {
            if summary == nil {
                VStack(alignment: .center, spacing: 10) {
                    Image(systemName: attachment == nil ? (input == nil ? "doc.badge.arrow.up" : "lock.doc.fill") : "lock.doc.fill")
                        .font(.system(size: 36))
                        .foregroundStyle(DriveTheme.vaultIndigoGradient)
                    if let attachment {
                        Text(attachment.name)
                            .font(.body.weight(.medium))
                            .lineLimit(2)
                            .truncationMode(.middle)
                    } else {
                        Text(input?.lastPathComponent ?? "Drop an .atdlock backup here")
                            .font(.body.weight(input == nil ? .regular : .medium))
                            .lineLimit(2)
                            .truncationMode(.middle)
                        Button(input == nil ? "Choose Backup…" : "Choose Different Backup…", systemImage: "folder") {
                            chooseBackup()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 146)
                .background(hovering ? Color.indigo.opacity(0.14) : DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.tile))
                .overlay {
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.tile)
                        .strokeBorder(
                            hovering ? Color.indigo : Color.indigo.opacity(0.36),
                            style: StrokeStyle(lineWidth: hovering ? 2 : 1, dash: [6])
                        )
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: hovering)
                .dropDestination(for: URL.self) { urls, _ in
                    guard !busy, attachment == nil, urls.count == 1, let url = urls.first, DriveArchive.OpenFile(url) != nil else {
                        return false
                    }
                    input = url
                    code = ""
                    problem = nil
                    clearVerification()
                    if DriveRecoveryResources.practiceCode(for: url) == nil {
                        codeFieldFocused = true
                    }
                    return true
                } isTargeted: { hovering = $0 && attachment == nil }

                if practiceCode == nil {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Recovery Code")
                                .font(.headline)
                            Spacer()
                            if code.isEmpty {
                                Button("Paste", systemImage: "doc.on.clipboard") {
                                    if let pasted = NSPasteboard.general.string(forType: .string) {
                                        code = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                                    }
                                }
                                .buttonStyle(.borderless)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(DriveTheme.systemAccent)
                            }
                            Button(showEnteredCode ? "Hide" : "Show", systemImage: showEnteredCode ? "eye.slash" : "eye") {
                                showEnteredCode.toggle()
                            }
                            .buttonStyle(.borderless)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        }

                        Group {
                            if showEnteredCode {
                                TextField("40-character recovery code", text: $code)
                            } else {
                                SecureField("40-character recovery code", text: $code)
                            }
                        }
                        .font(.system(.body, design: .monospaced))
                        .textFieldStyle(.roundedBorder)
                        .focused($codeFieldFocused)
                        .privacySensitive()
                        .onChange(of: code) { clearVerification(); problem = nil }
                        .onSubmit {
                            if input != nil && !recoveryCode.isEmpty && !busy {
                                verify()
                            }
                        }
                    }
                }
            } else {
                verifiedArchiveHeader
            }

            if let summary {
                verifiedStatusStrip(summary: summary)

                if let catalog = summary.catalog, let tree = explorer.archiveTree {
                    archiveTreeExplorer(catalog: catalog, tree: tree)
                    restoreDestinationBar
                    destinationExplanationBar
                } else {
                    HStack(spacing: 10) {
                        Image(systemName: "archivebox")
                            .foregroundStyle(.secondary)
                        Text("Restoring will create a verified unencrypted repository package under Backups on this Mac.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                }
            } else if practiceCode != nil {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Built-in Practice Drill · Public Code Pre-filled", systemImage: "checkmark.shield.fill")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(DriveTheme.systemAccent)
                    Text("This synthetic eight-item sample checks verification without modifying your personal library. Try Save to Finder to extract four current files in two folders, or Restore to This Mac to inspect version history and Trash items.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(DriveTheme.selectionFill.opacity(0.65), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        .strokeBorder(DriveTheme.systemAccent.opacity(0.32), lineWidth: 1)
                )
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Enter the recovery code you saved when creating this backup. Drive cryptographically checks every block before you choose what to restore.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Label("Verification runs locally on this Mac. No sign-in is required.", systemImage: "checkmark.shield")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .disabled(busy)
    }

    private var verifiedArchiveHeader: some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.doc.fill")
                .foregroundStyle(DriveTheme.vaultIndigoGradient)
            Text(attachment?.name ?? input?.lastPathComponent ?? "Verified .atdlock archive")
                .font(.body.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            if attachment == nil {
                Button("Choose Another…", systemImage: "folder") { chooseBackup() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
        )
    }

    private func verifiedStatusStrip(summary: DriveArchive.Summary) -> some View {
        let unit = summary.kind == .drive ? "item" : "record"
        return HStack(spacing: 10) {
            Label(
                "Verified · \(summary.count) \(unit)\(summary.count == 1 ? "" : "s") · \(ByteCountFormatter.string(fromByteCount: summary.bytes, countStyle: .file))",
                systemImage: "checkmark.circle.fill"
            )
            .font(.callout.weight(.medium))
            .foregroundStyle(DriveTheme.encryptedGreen)
            .monospacedDigit()

            if let tree = explorer.archiveTree, tree.conflictCount > 0 {
                Button {
                    explorer.conflictsOnly.toggle()
                } label: {
                    Label(
                        "\(tree.conflictCount) \(tree.conflictCount == 1 ? "collision" : "collisions") with \(selectedRestoreDestination.shortName)",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(DriveTheme.conflictAmber)
                    .monospacedDigit()
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        explorer.conflictsOnly ? DriveTheme.conflictAmber.opacity(0.22) : DriveTheme.conflictAmber.opacity(0.10),
                        in: Capsule()
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(explorer.conflictsOnly ? DriveTheme.conflictAmber : DriveTheme.conflictAmber.opacity(0.35), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .help(explorer.conflictsOnly ? "Show all archived items" : "Filter to items that differ from \(selectedRestoreDestination.shortName)")
            }

            Spacer()
        }
    }

    private var restoreDestinationBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text("Restore to:")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)

                Menu {
                    Button {
                        selectRestoreDestination(.local)
                    } label: {
                        Label("On My Mac (Local Drive)", systemImage: "internaldrive")
                    }

                    if !accountStore.accounts.isEmpty {
                        Divider()
                        Section("Cloud Drives") {
                            ForEach(accountStore.accounts) { account in
                                let dest = DriveArchiveRestoreDestination.cloudDrive(
                                    accountDID: account.id,
                                    handle: account.handle
                                )
                                let status = restoreReadiness[dest] ?? .checking
                                Button {
                                    selectRestoreDestination(dest)
                                } label: {
                                    Label(
                                        "\(dest.shortName) (\(status.statusSuffix))",
                                        systemImage: status == .locked ? "lock.fill" : "icloud"
                                    )
                                }
                            }
                        }
                    }

                    if !availableTeamDrives.isEmpty {
                        Divider()
                        Section("Team Shared Drives") {
                            ForEach(availableTeamDrives) { entry in
                                let dest = DriveArchiveRestoreDestination.teamDrive(
                                    accountDID: entry.accountDID,
                                    accountHandle: entry.accountHandle,
                                    metadata: entry.drive.metadata
                                )
                                let status = restoreReadiness[dest] ?? (entry.drive.canWrite ? .checking : .readOnly)
                                Button {
                                    selectRestoreDestination(dest)
                                } label: {
                                    Label(
                                        teamDriveDestinationLabel(entry, status: status),
                                        systemImage: status == .locked ? "lock.fill" : "folder.badge.person.crop"
                                    )
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: selectedRestoreDestinationIcon)
                            .font(.caption)
                            .foregroundStyle(selectedRestoreDestinationIconColor)
                        Text(selectedRestoreDestinationLabel)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .menuStyle(.button)
                .buttonStyle(.bordered)
                .fixedSize(horizontal: false, vertical: true)
                .help("Choose whether to restore this archive to On My Mac, an unlocked My Drive, or a writable Team Shared Drive")

                Spacer(minLength: 4)
            }

            if let blockingMessage = selectedRestoreReadiness.blockingMessage {
                HStack(spacing: 6) {
                    Image(systemName: selectedRestoreReadiness == .checking ? "hourglass" : "lock.fill")
                        .font(.caption)
                        .foregroundStyle(selectedRestoreReadiness == .checking ? Color.secondary : DriveTheme.conflictAmber)
                    Text(blockingMessage)
                        .font(.caption)
                        .foregroundStyle(selectedRestoreReadiness == .checking ? Color.secondary : DriveTheme.conflictAmber)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                .strokeBorder(
                    selectedRestoreReadiness.isReady || selectedRestoreReadiness == .checking
                        ? DriveTheme.hairlineDivider
                        : DriveTheme.conflictAmber.opacity(0.45),
                    lineWidth: 1
                )
        )
    }

    private var selectedRestoreDestinationLabel: String {
        if !selectedRestoreDestination.isCloud {
            return selectedRestoreDestination.shortName
        }
        return "\(selectedRestoreDestination.shortName) (\(selectedRestoreReadiness.statusSuffix))"
    }

    private var selectedRestoreDestinationIcon: String {
        if !selectedRestoreDestination.isCloud {
            return "internaldrive"
        }
        switch selectedRestoreReadiness {
        case .ready: return "lock.open"
        case .checking: return selectedRestoreDestination.symbolName
        case .locked: return "lock.fill"
        case .readOnly: return "eye"
        case .unavailable: return "exclamationmark.triangle.fill"
        }
    }

    private var selectedRestoreDestinationIconColor: Color {
        if !selectedRestoreDestination.isCloud {
            return .secondary
        }
        switch selectedRestoreReadiness {
        case .ready: return .indigo
        case .checking: return .secondary
        case .locked, .readOnly, .unavailable: return DriveTheme.conflictAmber
        }
    }

    private func teamDriveDestinationLabel(
        _ entry: TeamDrivesModel.AccountTeamDrive,
        status: DriveArchiveRestoreReadiness
    ) -> String {
        let base: String
        if accountStore.accounts.count > 1 {
            let handle = entry.accountHandle.isEmpty ? entry.accountDID : "@\(entry.accountHandle)"
            base = "\(entry.drive.metadata.displayTitle) — \(handle)"
        } else {
            base = entry.drive.metadata.displayTitle
        }
        return "\(base) (\(status.statusSuffix))"
    }

    private func selectRestoreDestination(_ destination: DriveArchiveRestoreDestination) {
        userSelectedRestoreDestination = true
        selectedRestoreDestination = destination
        problem = nil
        if let catalog = summary?.catalog {
            rebuildExplorerTree(archive: catalog, target: targetCatalogs[destination])
        }
    }

    private func rebuildExplorerTree(archive: DriveCatalog, target: DriveCatalog?) {
        let currentSelection = explorer.selection
        let currentExpanded = explorer.expandedFolders
        let currentFocused = explorer.focusedItemID
        let currentSearch = explorer.search
        let currentConflictsOnly = explorer.conflictsOnly
        Task {
            let tree = await Task.detached(priority: .userInitiated) {
                DriveArchiveTree.build(archive: archive, local: target)
            }.value
            guard !Task.isCancelled else { return }
            explorer.load(
                tree: tree,
                initialExpanded: currentExpanded,
                initialSelection: currentSelection,
                initialFocusedID: currentFocused
            )
            explorer.search = currentSearch
            explorer.conflictsOnly = currentConflictsOnly
        }
    }

    private var destinationExplanationBar: some View {
        HStack(spacing: 12) {
            Label(
                "\(restoreActionTitle): imports files, versions & Trash (never overwrites)",
                systemImage: selectedRestoreDestination.symbolName
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Label("Save to Finder: extracts current files only", systemImage: "folder")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control))
    }

    private func archiveTreeExplorer(catalog: DriveCatalog, tree: DriveArchiveTree) -> some View {
        @Bindable var bindableExplorer = explorer
        let filesRows = explorer.filesRows
        let trashRows = explorer.trashRows
        let allVisibleRows = explorer.allVisibleRows
        let hasMatches = explorer.hasMatches

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .font(.caption)
                        .accessibilityHidden(true)
                    TextField("Filter files and folders…", text: $bindableExplorer.search)
                        .textFieldStyle(.plain)
                        .focused($searchFocused)
                        .onExitCommand {
                            explorer.search = ""
                            searchFocused = false
                        }
                    if !explorer.search.isEmpty {
                        Button("Clear Search", systemImage: "xmark.circle.fill") {
                            explorer.search = ""
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(DriveTheme.elevatedControlFill, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(searchFocused ? DriveTheme.systemAccent : .clear, lineWidth: 2)
                )

                if !tree.expandableFolderIDs.isEmpty {
                    let allExpanded = tree.expandableFolderIDs.isSubset(of: explorer.expandedFolders)
                    Button(allExpanded ? "Collapse" : "Expand") {
                        explorer.setExpanded(allExpanded ? [] : tree.expandableFolderIDs)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(allExpanded ? "Collapse all folders" : "Expand all folders")
                }

                Button(explorer.selection.isEmpty ? "Select All" : "Clear Selection") {
                    if explorer.selection.isEmpty {
                        explorer.selectAll()
                    } else {
                        explorer.clearSelection()
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if let focusedID = explorer.focusedItemID,
                   let focused = catalog.items[focusedID],
                   !focused.isFolder,
                   focused.current != nil {
                    Button {
                        previewFile(focused)
                    } label: {
                        if explorer.loadingPreviewID == focused.id {
                            ProgressView().controlSize(.mini)
                        } else {
                            Label("Quick Look", systemImage: "eye")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(explorer.loadingPreviewID != nil)
                    .help("Quick Look selected file (Space)")
                }
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !filesRows.isEmpty {
                        treeSectionHeader("Files", count: filesRows.count, symbol: "folder")
                        ForEach(filesRows) { row in
                            archiveTreeRow(row)
                            Divider().opacity(0.55)
                        }
                    }
                    if !trashRows.isEmpty {
                        treeSectionHeader("Trash", count: trashRows.count, symbol: "trash")
                        ForEach(trashRows) { row in
                            archiveTreeRow(row)
                            Divider().opacity(0.55)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
            .overlay {
                RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                    .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
            }
            .clipShape(RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
            .overlay {
                if !hasMatches {
                    VStack(spacing: 8) {
                        Text(explorer.conflictsOnly ? "No matching collisions." : (explorer.search.isEmpty ? "This archive is empty." : "No matching files or folders."))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        if explorer.conflictsOnly || !explorer.search.isEmpty {
                            Button("Reset Filters") {
                                explorer.resetFilters()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
            }
            .focusable()
            .onKeyPress(.upArrow) {
                moveFocus(in: allVisibleRows, delta: -1)
            }
            .onKeyPress(.downArrow) {
                moveFocus(in: allVisibleRows, delta: 1)
            }
            .onKeyPress(.space) {
                guard !searchFocused,
                      let focusedID = explorer.focusedItemID,
                      let item = catalog.items[focusedID],
                      !item.isFolder,
                      item.current != nil else {
                    return .ignored
                }
                previewFile(item)
                return .handled
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func moveFocus(in rows: [DriveArchiveTreeRow], delta: Int) -> KeyPress.Result {
        guard !searchFocused, !rows.isEmpty else { return .ignored }
        if let currentID = explorer.focusedItemID,
           let idx = rows.firstIndex(where: { $0.id == currentID }) {
            let next = max(0, min(rows.count - 1, idx + delta))
            explorer.focusedItemID = rows[next].id
        } else {
            explorer.focusedItemID = delta > 0 ? rows.first?.id : rows.last?.id
        }
        return .handled
    }

    private func treeSectionHeader(_ title: String, count: Int, symbol: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Spacer()
            Text("\(count)")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .monospacedDigit()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.45))
    }

    private func archiveTreeRow(_ row: DriveArchiveTreeRow) -> some View {
        let node = row.node
        let item = node.item
        return DriveArchiveTreeRowView(
            row: row,
            selectionState: explorer.selectionState(for: node.id),
            isFocused: explorer.focusedItemID == node.id,
            isLoadingPreview: explorer.loadingPreviewID == node.id,
            isAnyPreviewLoading: explorer.loadingPreviewID != nil,
            onToggleSelection: {
                explorer.toggleSelection(of: node.id)
            },
            onToggleExpanded: {
                explorer.toggleExpanded(node.id)
            },
            onFocus: {
                explorer.focusedItemID = node.id
            },
            onPreview: {
                explorer.focusedItemID = node.id
                previewFile(item)
            }
        )
    }

    // MARK: - Actions

    private func previewFile(_ item: DriveItem) {
        guard !item.isFolder, item.current != nil, let input, let summary, explorer.loadingPreviewID == nil else { return }
        let secret = recoveryCode
        problem = nil
        explorer.loadingPreviewID = item.id
        previewTask?.cancel()
        previewTask = Task {
            defer { explorer.loadingPreviewID = nil }
            do {
                cleanUpPreview()
                let prepared = try await DriveArchive.extractPreviewFile(
                    input,
                    code: secret,
                    verified: summary,
                    itemID: item.id
                )
                try Task.checkCancellation()
                previewDirectory = prepared.directory
                previewURL = prepared.file
            } catch is CancellationError {
                cleanUpPreview()
            } catch {
                cleanUpPreview()
                problem = DriveBrowser.describe(error)
            }
        }
    }

    private func cleanUpPreview() {
        previewURL = nil
        if let dir = previewDirectory {
            try? FileManager.default.removeItem(at: dir)
            previewDirectory = nil
        }
    }

    private func chooseBackup() {
        if let chosen = DrivePanels.archive() {
            input = chosen
            code = ""
            problem = nil
            clearVerification()
            if DriveRecoveryResources.practiceCode(for: chosen) == nil {
                codeFieldFocused = true
            }
        }
    }

    private func clearVerification() {
        destinationProbeTask?.cancel()
        destinationProbeTask = nil
        previewTask?.cancel()
        cleanUpPreview()
        summary = nil
        selectedRestoreDestination = .local
        userSelectedRestoreDestination = false
        availableTeamDrives = []
        restoreReadiness = [.local: .ready]
        targetCatalogs = [:]
        explorer.reset()
    }

    @discardableResult
    nonisolated static func copyRecoveryCode(
        _ code: String,
        clearAfter: TimeInterval = TimeInterval(DriveCodeCopyFeedback.lifetime),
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

    private func copyCode() {
        let generation = Self.copyRecoveryCode(code)
        copyTickNow = Date()
        copyFeedback.record(generation, at: copyTickNow)
    }

    private func copyFilename() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(backupName.filename, forType: .string)
        copiedFilename = true
        filenameCopyTask?.cancel()
        filenameCopyTask = Task {
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled else { return }
            copiedFilename = false
        }
    }

    private func run(pipeline: OperationPipeline, _ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        problem = nil
        showCode = false
        showEnteredCode = false
        activePipeline = pipeline
        task = Task {
            defer {
                task = nil
                job = nil
                phase = nil
                activePipeline = nil
            }
            do { try await action() }
            catch is CancellationError { problem = "Cancelled. You can try again." }
            catch { problem = DriveBrowser.describe(error) }
        }
    }

    private func export(_ source: DriveArchive.Source, local: Bool = false) {
        let chosen = local ? nil : DrivePanels.directory("Save Encrypted Backup")
        guard local || chosen != nil else { return }
        let secret = code, shelf = library.backups, name = backupName, step = reportPhase
        let pipeline: OperationPipeline = {
            if case .finder = source { return .exportFinder }
            return .exportLocal
        }()
        run(pipeline: pipeline) {
            let url = try await queue.driveOperation(
                "Creating and verifying backup",
                accounts: accounts,
                kind: .backupExport,
                recordDestination: true,
                onStart: { job = $0 },
                perform: { report in
                    let directory: URL
                    if let chosen { directory = chosen }
                    else { directory = try await shelf.directory() }
                    let exported = try await DriveArchive.exportVerified(
                        source,
                        code: secret,
                        to: directory,
                        name: name,
                        phase: step,
                        progress: report
                    )
                    if local {
                        try? await shelf.recordVerification(for: exported.url, summary: exported.summary)
                    }
                    return exported.url
                }
            )
            code = ""
            output = url
            library.backupsChanged()
            let reminder = local
                ? "Copy it to another device to protect against loss of this Mac."
                : "Keep the recovery code separate from this file."
            success = "Saved and verified \(url.lastPathComponent). \(reminder)"
        }
    }

    private func exportToDrive(_ source: DriveArchive.Source, account: AccountStore.Account) {
        let library = library, secret = code, planned = backupName, step = reportPhase
        run(pipeline: .exportCloud) {
            let name = try await queue.driveOperation(
                "Saving encrypted backup to My Drive",
                accounts: [account.id],
                kind: .backupExport,
                onStart: { job = $0 },
                perform: { report in
                    let target = try await library.cloudDrive(for: account)
                    return try await DriveArchive.exportToDrive(source, code: secret, target: target, name: planned, phase: step, progress: report)
                }
            )
            code = ""
            library.changed(account.id)
            success = "Saved and verified \(name) in My Drive for \(account.handle). Open it with your recovery code to restore."
        }
    }

    private func verify() {
        guard let input else { return }
        let secret = recoveryCode, service = store.service, disk = library.disk, shelf = library.backups
        run(pipeline: .verify) {
            phase = .verifying
            let verified = try await queue.driveOperation(
                "Verifying backup",
                accounts: accounts,
                kind: .backupExport,
                onStart: {
                    job = $0
                    queue.updatePhase(DriveArchive.Phase.verifying.rawValue, for: $0)
                },
                perform: { report in
                    try await DriveArchive.inspect(input, code: secret, service: service, progress: report)
                }
            )
            try? await shelf.recordVerification(for: input, summary: verified)
            library.backupsChanged()
            let tree: DriveArchiveTree?
            let localCatalog: DriveCatalog?
            if let catalog = verified.catalog {
                localCatalog = try? await disk.load()
                tree = await Task.detached(priority: .userInitiated) {
                    DriveArchiveTree.build(archive: catalog, local: localCatalog)
                }.value
            } else {
                localCatalog = nil
                tree = nil
            }
            try Task.checkCancellation()
            summary = verified
            selectedRestoreDestination = .local
            userSelectedRestoreDestination = false
            restoreReadiness = [.local: .ready]
            if let localCatalog {
                targetCatalogs = [.local: localCatalog]
            } else {
                targetCatalogs = [:]
            }
            explorer.load(tree: tree)
            if let catalog = verified.catalog {
                startProbingRestoreDestinations(for: catalog)
            }
        }
    }

    private func startProbingRestoreDestinations(for archiveCatalog: DriveCatalog) {
        destinationProbeTask?.cancel()
        let connected = accountStore.accounts
        guard !connected.isEmpty else { return }

        let preferredSourceDID = accounts.count == 1 ? accounts.first : nil
        for account in connected {
            let dest = DriveArchiveRestoreDestination.cloudDrive(accountDID: account.id, handle: account.handle)
            restoreReadiness[dest] = .checking
        }

        destinationProbeTask = Task {
            let keyStore = KeychainDriveVaultKeyStore()
            for account in connected {
                guard !Task.isCancelled else { return }
                let dest = DriveArchiveRestoreDestination.cloudDrive(accountDID: account.id, handle: account.handle)
                do {
                    let storage = try await library.cloudDrive(for: account)
                    if try await storage.isEncrypted() {
                        try keyStore.requireNotLocked(for: storage.spaceURI)
                        guard try await storage.storedRecoveryCode() != nil else {
                            throw DriveError.vaultLocked
                        }
                    }
                    let catalog = try await storage.load()
                    guard !Task.isCancelled else { return }
                    targetCatalogs[dest] = catalog
                    restoreReadiness[dest] = .ready
                    if !userSelectedRestoreDestination, preferredSourceDID == account.id {
                        selectedRestoreDestination = dest
                        rebuildExplorerTree(archive: archiveCatalog, target: catalog)
                    } else if selectedRestoreDestination == dest {
                        rebuildExplorerTree(archive: archiveCatalog, target: catalog)
                    }
                } catch is CancellationError {
                    return
                } catch DriveError.vaultLocked {
                    restoreReadiness[dest] = .locked
                } catch {
                    restoreReadiness[dest] = .unavailable(DriveBrowser.describe(error))
                }
            }

            let discovered = await TeamDrivesModel.discoverDrives(for: connected)
            guard !Task.isCancelled else { return }
            availableTeamDrives = discovered

            let teamModel = TeamDrivesModel()
            for entry in discovered {
                guard !Task.isCancelled else { return }
                let dest = DriveArchiveRestoreDestination.teamDrive(
                    accountDID: entry.accountDID,
                    accountHandle: entry.accountHandle,
                    metadata: entry.drive.metadata
                )
                guard entry.drive.canWrite else {
                    restoreReadiness[dest] = .readOnly
                    continue
                }
                guard let account = connected.first(where: { $0.id == entry.accountDID }) else {
                    restoreReadiness[dest] = .unavailable("Sign in to the account that owns this Team Shared Drive.")
                    continue
                }
                restoreReadiness[dest] = .checking
                do {
                    let storage = try teamModel.makeStorage(for: entry.drive.metadata, account: account)
                    try keyStore.requireNotLocked(for: storage.spaceURI)
                    guard try await storage.storedRecoveryCode() != nil else {
                        throw DriveError.vaultLocked
                    }
                    let catalog = try await storage.load()
                    guard !Task.isCancelled else { return }
                    targetCatalogs[dest] = catalog
                    restoreReadiness[dest] = .ready
                    if selectedRestoreDestination == dest {
                        rebuildExplorerTree(archive: archiveCatalog, target: catalog)
                    }
                } catch is CancellationError {
                    return
                } catch DriveError.vaultLocked {
                    restoreReadiness[dest] = .locked
                } catch DriveError.wrongPolicy {
                    restoreReadiness[dest] = .readOnly
                } catch {
                    restoreReadiness[dest] = .unavailable(DriveBrowser.describe(error))
                }
            }
        }
    }

    private func resolveRestoreStorage(for destination: DriveArchiveRestoreDestination) async throws -> any DriveStorage {
        let keyStore = KeychainDriveVaultKeyStore()
        switch destination {
        case .local:
            return library.disk
        case .cloudDrive(let accountDID, _):
            guard let account = accountStore.accounts.first(where: { $0.id == accountDID }) else {
                throw DriveError.missing
            }
            let storage = try await library.cloudDrive(for: account)
            if try await storage.isEncrypted() {
                try keyStore.requireNotLocked(for: storage.spaceURI)
                guard try await storage.storedRecoveryCode() != nil else {
                    throw DriveError.vaultLocked
                }
            }
            return storage
        case .teamDrive(let accountDID, _, let metadata):
            guard metadata.canWrite else {
                throw DriveError.wrongPolicy
            }
            guard let account = accountStore.accounts.first(where: { $0.id == accountDID }) else {
                throw DriveError.missing
            }
            let storage = try TeamDrivesModel().makeStorage(for: metadata, account: account)
            try keyStore.requireNotLocked(for: storage.spaceURI)
            guard try await storage.storedRecoveryCode() != nil else {
                throw DriveError.vaultLocked
            }
            return storage
        }
    }

    private func canExtract(_ catalog: DriveCatalog) -> Bool {
        if !isSelective { return catalog.items.values.contains { $0.parent == nil && $0.trashedAt == nil } }
        return !explorer.selection.isEmpty && explorer.selection.allSatisfy {
            guard let item = catalog.items[$0] else { return false }
            return !catalog.isTrashed(item)
        }
    }

    private func extract() {
        guard let input, let summary, let directory = DrivePanels.directory("Save Current Files") else { return }
        let chosen = isSelective ? explorer.selection : nil
        let secret = recoveryCode, step = reportPhase
        run(pipeline: .extract) {
            let url = try await queue.driveOperation(
                "Recovering current files",
                accounts: accounts,
                kind: .backupExport,
                recordDestination: true,
                onStart: { job = $0 },
                perform: { report in
                    try await DriveArchive.extract(input, code: secret, verified: summary, selection: chosen, to: directory, phase: step, progress: report)
                }
            )
            output = url
            success = "Saved current files to \(directory.lastPathComponent). Your library is unchanged."
            code = ""
        }
    }

    private func restore() {
        guard let input, let summary else { return }
        if summary.kind == .drive && !selectedRestoreReadiness.isReady {
            problem = selectedRestoreReadiness.blockingMessage
            return
        }
        let chosen = isSelective ? explorer.selection : nil
        let destination = summary.kind == .drive ? selectedRestoreDestination : .local
        let secret = recoveryCode, root = store.rootDirectory, service = store.service, step = reportPhase
        let jobAccounts: Set<String> = destination.accountDID.map { accounts.union([$0]) } ?? accounts
        let jobTitle = summary.kind == .drive ? "Restoring to \(destination.shortName)" : "Restoring backup"
        run(pipeline: .restore) {
            let targetStorage = try await resolveRestoreStorage(for: destination)
            let result = try await queue.driveOperation(
                jobTitle,
                accounts: jobAccounts,
                kind: .backupExport,
                onStart: { job = $0 },
                perform: { report in
                    try await DriveArchive.restore(
                        input,
                        code: secret,
                        to: targetStorage,
                        repositories: root,
                        service: service,
                        verified: summary,
                        selection: chosen,
                        phase: step,
                        progress: report
                    )
                }
            )
            switch result {
            case .drive:
                switch destination {
                case .local:
                    library.changed()
                case .cloudDrive(let did, _):
                    library.changed(did)
                case .teamDrive(let did, _, let metadata):
                    library.changed(TeamDriveMetadata.replicaKey(for: metadata.spaceURI))
                    library.changed(did)
                }
                restoredSource = destination.browserSource
                success = "Your files and version history are now in \(destination.shortName). Deleted items are in Trash."
            case .repository(let package):
                await store.reload()
                output = package.packageURL
                success = "The verified repository is available in Backups on this Mac."
            }
            code = ""
        }
    }
}

/// Isolated archive tree row that keeps hover state local so moving the pointer never
/// re-evaluates `DriveArchiveSheet.body`.
private struct DriveArchiveTreeRowView: View {
    let row: DriveArchiveTreeRow
    let selectionState: DriveArchiveTree.SelectionState
    let isFocused: Bool
    let isLoadingPreview: Bool
    let isAnyPreviewLoading: Bool
    let onToggleSelection: () -> Void
    let onToggleExpanded: () -> Void
    let onFocus: () -> Void
    let onPreview: () -> Void

    @State private var isHovered = false

    private var node: DriveArchiveTreeNode { row.node }
    private var item: DriveItem { row.node.item }

    var body: some View {
        HStack(spacing: 8) {
            Color.clear
                .frame(width: CGFloat(node.depth) * 16, height: 1)

            Button(action: onToggleSelection) {
                Image(systemName: selectionSymbol(for: selectionState))
                    .foregroundStyle(selectionState == .none ? Color.secondary : DriveTheme.systemAccent)
                    .font(.body)
            }
            .buttonStyle(.plain)
            .help(selectionState == .all ? "Deselect" : "Select")
            .accessibilityLabel("\(selectionState == .all ? "Deselect" : "Select") \(item.name)")
            .accessibilityValue(selectionState == .all ? "Selected" : (selectionState == .partial ? "Partially selected" : "Not selected"))

            if row.hasChildren {
                Button(action: onToggleExpanded) {
                    Image(systemName: row.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(row.isExpanded ? "Collapse" : "Expand") \(item.name)")
                .accessibilityValue(row.isExpanded ? "Expanded" : "Collapsed")
            } else {
                Color.clear.frame(width: 12, height: 1)
            }

            DriveIcon(item: item, size: 18)

            VStack(alignment: .leading, spacing: 1) {
                Text(item.name)
                    .font(.body)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !item.isFolder && item.versions.count > 1 {
                    Text("\(item.versions.count) versions")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .monospacedDigit()
                }
            }

            Spacer(minLength: 8)

            collisionIndicator

            if !item.isFolder {
                Text(item.displaySize)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .frame(minWidth: 64, alignment: .trailing)

                Button(action: onPreview) {
                    if isLoadingPreview {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "eye")
                            .font(.caption)
                            .foregroundStyle(isFocused ? DriveTheme.systemAccent : Color.secondary)
                    }
                }
                .buttonStyle(.borderless)
                .disabled(item.current == nil || isAnyPreviewLoading)
                .help("Quick Look preview (Space)")
                .accessibilityLabel("Quick Look \(item.name)")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(minHeight: 34)
        .background(isFocused ? DriveTheme.selectionFill : (isHovered ? DriveTheme.hoverFill : Color.clear))
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
        }
        .onTapGesture(count: 2) {
            onFocus()
            if row.hasChildren {
                onToggleExpanded()
            } else if !item.isFolder && item.current != nil {
                onPreview()
            }
        }
        .onTapGesture(perform: onFocus)
    }

    private func selectionSymbol(for state: DriveArchiveTree.SelectionState) -> String {
        switch state {
        case .none: "square"
        case .partial: "minus.square.fill"
        case .all: "checkmark.square.fill"
        }
    }

    @ViewBuilder
    private var collisionIndicator: some View {
        switch node.collision {
        case .newerOnMac(let date):
            Label("Newer on Mac", systemImage: "exclamationmark.triangle.fill")
                .font(.caption2.weight(.medium))
                .foregroundStyle(DriveTheme.conflictAmber)
                .help("On My Mac copy modified \(date.formatted(date: .abbreviated, time: .shortened))")
        case .olderOnMac(let date):
            Label("Older on Mac", systemImage: "clock.arrow.circlepath")
                .font(.caption2.weight(.medium))
                .foregroundStyle(DriveTheme.conflictAmber)
                .help("On My Mac copy modified \(date.formatted(date: .abbreviated, time: .shortened))")
        case .identical:
            Label("Identical", systemImage: "checkmark.circle")
                .font(.caption2)
                .foregroundStyle(.secondary)
        case .new where node.section == .files && !node.item.isFolder:
            Text("New")
                .font(.caption2)
                .foregroundStyle(.secondary)
        case .folderExists where node.hasDescendantConflict:
            Label("Contains conflicts", systemImage: "exclamationmark.triangle.fill")
                .font(.caption2.weight(.medium))
                .foregroundStyle(DriveTheme.conflictAmber)
        default:
            EmptyView()
        }
    }
}
