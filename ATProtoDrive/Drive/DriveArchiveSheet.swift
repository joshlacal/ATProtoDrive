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

    mutating func record(_ changeCount: Int?) {
        generation = changeCount
        hasCopied = changeCount != nil
    }

    mutating func refresh(observing expected: Int, current: Int) {
        if generation == expected, current != expected { generation = nil }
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

    let filesRoots: [DriveArchiveTreeNode]
    let trashRoots: [DriveArchiveTreeNode]
    let allItemIDs: Set<UUID>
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
        let roots = section == .files ? filesRoots : trashRoots
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)

        if query.isEmpty {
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
            let selfMatches = node.item.name.localizedStandardContains(query)
                || node.relativePath.localizedStandardContains(query)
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
    var search: String = "" {
        didSet {
            if !suppressFlatten && oldValue != search {
                recomputeRows()
            }
        }
    }

    private(set) var filesRows: [DriveArchiveTreeRow] = []
    private(set) var trashRows: [DriveArchiveTreeRow] = []

    private var selectedDescendantCounts: [UUID: Int] = [:]

    @ObservationIgnored
    private var suppressFlatten = false

    @ObservationIgnored
    private(set) var flattenCount: Int = 0

    var hasMatches: Bool { !filesRows.isEmpty || !trashRows.isEmpty }
    var isSelective: Bool { !selection.isEmpty }

    func load(tree: DriveArchiveTree?) {
        suppressFlatten = true
        archiveTree = tree
        selection = []
        selectedDescendantCounts = [:]
        focusedItemID = nil
        loadingPreviewID = nil
        search = ""
        if let tree {
            expandedFolders = Set(tree.filesRoots.filter { !$0.children.isEmpty }.map(\.id))
        } else {
            expandedFolders = []
        }
        suppressFlatten = false
        recomputeRows()
    }

    func reset() {
        load(tree: nil)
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
            return
        }
        flattenCount += 1
        filesRows = tree.flattenedRows(section: .files, expanded: expandedFolders, filter: search)
        trashRows = tree.flattenedRows(section: .trash, expanded: expandedFolders, filter: search)
    }
}

struct DriveArchiveSheet: View {
    let source: DriveArchive.Source?
    let library: DriveLibrary
    let store: BackupStore
    let queue: TransferQueue
    var accounts: Set<String> = []
    var isSelection = false
    var attachment: DriveArchive.Attachment?
    var initialURL: URL?
    var onRestoredFiles: (() -> Void)?

    @Environment(AccountStore.self) private var accountStore
    @State private var scratch: URL?

    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var backupName = DriveArchive.Name()
    @State private var phase: DriveArchive.Phase?
    @State private var savedCode = false
    @State private var showCode = false
    @State private var copyFeedback = DriveCodeCopyFeedback()
    @State private var input: URL?
    @State private var hovering = false
    @State private var summary: DriveArchive.Summary?
    @State private var previewSession: DriveArchive.PreviewSession?
    @State private var explorer = DriveArchiveExplorerState()
    @FocusState private var searchFocused: Bool
    @State private var previewURL: URL?
    @State private var previewDirectory: URL?
    @State private var previewTask: Task<Void, Never>?
    @State private var success: String?
    @State private var output: URL?
    @State private var restoredFiles = false
    @State private var problem: String?
    @State private var job: UUID?
    @State private var task: Task<Void, Never>?

    private var creating: Bool { source != nil }
    private var isVerifiedDriveTree: Bool { summary?.catalog != nil && success == nil }
    private var isSelective: Bool { explorer.isSelective }
    private var practiceCode: String? { DriveRecoveryResources.practiceCode(for: input) }
    private var recoveryCode: String { practiceCode ?? code }
    private var reportPhase: DriveArchive.PhaseHandler {
        { @MainActor step in phase = step }
    }
    private var busy: Bool { task != nil || job != nil }
    private var title: String {
        if success != nil { return "Complete" }
        if isSelection { return "Back Up Selection" }
        if practiceCode != nil { return "Practice Restore" }
        return creating ? "Create Encrypted Backup" : "Verify or Restore"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: success == nil ? "lock.shield.fill" : "checkmark.seal.fill")
                    .font(.largeTitle)
                    .foregroundStyle(success == nil ? AnyShapeStyle(.indigo.gradient) : AnyShapeStyle(Color.green))
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.title2.bold())
                    Text("Labyrinth · Offline recovery")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            if let success {
                Spacer()
                VStack(spacing: 16) {
                    Image(systemName: "checkmark.seal").font(.system(size: 52)).foregroundStyle(.green)
                    Text(success).textSelection(.enabled).multilineTextAlignment(.center)
                    if let output {
                        Button("Reveal in Finder", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([output]) }
                    }
                }.frame(maxWidth: .infinity)
                Spacer()
            } else if isVerifiedDriveTree {
                recovery
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if let source { creation(source) } else { recovery }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4).padding(.vertical, 3)
                }
                .scrollBounceBehavior(.basedOnSize)
            }

            if let problem {
                Text(problem)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .lineLimit(4)
            }

            if busy {
                if let id = job, let record = queue.job(id: id) {
                    if let total = record.totalBytes, total > 0 {
                        ProgressView(phase?.rawValue ?? record.title, value: Double(record.bytesCompleted), total: Double(total))
                    } else { ProgressView(phase?.rawValue ?? record.title).controlSize(.small) }
                } else { ProgressView().controlSize(.small) }
            }

            Divider()

            HStack {
                if isVerifiedDriveTree, let catalog = summary?.catalog {
                    Text(
                        explorer.selection.isEmpty
                            ? "All \(catalog.items.count) items will be restored"
                            : "\(explorer.selection.count) selected · Folders include nested items"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                }
                Spacer()
                if success != nil {
                    if restoredFiles, let onRestoredFiles {
                        Button("View Files") { dismiss(); onRestoredFiles() }
                    }
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel") {
                        if busy {
                            task?.cancel()
                            if let job { queue.cancel(jobID: job) }
                        } else { dismiss() }
                    }.keyboardShortcut(.cancelAction)
                    if let source {
                        Menu("Other Locations") {
                            Button(library.isSample ? "Backups in Temporary Library" : "Backups on This Mac",
                                   systemImage: "internaldrive") { export(source, local: true) }
                            if accounts.isEmpty && !accountStore.accounts.isEmpty {
                                Section("My Drive") {
                                    ForEach(accountStore.accounts) { account in
                                        Button(account.handle) { exportToDrive(source, account: account) }
                                    }
                                }
                            }
                        }
                        .fixedSize().disabled(!savedCode || code.isEmpty || busy)
                        Button("Save to Folder…") { export(source) }
                            .keyboardShortcut(.defaultAction)
                            .disabled(!savedCode || code.isEmpty || busy)
                    } else if let summary {
                        if let catalog = summary.catalog {
                            Button("Save to Finder…") { extract() }
                                .disabled(busy || !canExtract(catalog))
                        }
                        Button(isSelective ? "Restore Selected" : "Restore to This Mac") { restore() }
                            .keyboardShortcut(.defaultAction)
                            .disabled(busy)
                    } else {
                        Button("Verify Backup") { verify() }
                            .keyboardShortcut(.defaultAction)
                            .disabled(input == nil || recoveryCode.isEmpty || busy)
                    }
                }
            }
        }
        .padding(22)
        .frame(
            minWidth: isVerifiedDriveTree ? 660 : 520,
            idealWidth: isVerifiedDriveTree ? 700 : 520,
            minHeight: isVerifiedDriveTree ? 600 : (creating ? 464 : 548),
            idealHeight: isVerifiedDriveTree ? 660 : (creating ? 464 : 548)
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
        }
        .onDisappear {
            previewTask?.cancel()
            cleanUpPreview()
            previewSession = nil
            task?.cancel()
            code = ""
            if let scratch { try? FileManager.default.removeItem(at: scratch) }
        }
        .task {
            if let attachment, input == nil {
                do {
                    let folder = try DriveArchive.scratchDirectory()
                    scratch = folder
                    input = try await queue.driveOperation("Opening encrypted backup", accounts: accounts, kind: .blobDownload,
                                                           onStart: { job = $0 }) { report in
                        try await attachment.materialize(in: folder, progress: report)
                    }
                } catch { problem = DriveBrowser.describe(error) }
                job = nil
            }
        }
    }

    @ViewBuilder private func creation(_ source: DriveArchive.Source) -> some View {
        switch source {
        case .drive(let catalog, _):
            let count = catalog.items.count
            let quantity = "\(count) \(count == 1 ? "item" : "items")"
            if isSelection {
                Text("Encrypt \(quantity) in your selection, including previous versions and folder contents. Trash and unselected items are excluded.")
            } else {
                Text("Include \(quantity) with file contents, previous versions and Trash. Existing files stay unchanged.")
            }
        case .finder(let urls):
            let label = urls.count == 1 ? "“\(urls[0].lastPathComponent)”" : "\(urls.count) selected items"
            Text("Encrypt \(label) directly from Finder, including hidden files inside folders. The originals stay in place. No copy goes into On My Mac.")
                .lineLimit(5).truncationMode(.middle)
        case .repository:
            Text("Create an encrypted copy of these repository records. This leaves the original package unencrypted and does not download referenced files.")
        }
        LabeledContent("Filename") {
            Text(backupName.filename).textSelection(.enabled).font(.callout.monospaced())
        }
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Recovery code").font(.headline)
                Spacer()
                Button(showCode ? "Hide" : "Reveal", systemImage: showCode ? "eye.slash" : "eye") { showCode.toggle() }
                Button(copyFeedback.generation == nil ? "Copy" : "Copied", systemImage: "doc.on.doc") { copyCode() }
                    .task(id: copyFeedback.generation) {
                        guard let generation = copyFeedback.generation else { return }
                        // Observe ownership only while the feedback is visible. Expiry
                        // below remains independent of the sheet’s lifetime.
                        while copyFeedback.generation == generation {
                            do { try await Task.sleep(for: .seconds(1)) } catch { return }
                            copyFeedback.refresh(observing: generation, current: NSPasteboard.general.changeCount)
                        }
                    }
            }
            Group {
                if showCode {
                    Text(code).textSelection(.enabled)
                } else {
                    Text(String(repeating: "•••• ", count: 10))
                        .textSelection(.disabled)
                        .accessibilityLabel("Recovery code hidden")
                }
            }
            .font(.body.monospaced())
            .lineSpacing(5).fixedSize(horizontal: false, vertical: true)
            .privacySensitive()
            Text("Drive clears the copied code from the clipboard after \(DriveCodeCopyFeedback.lifetime) seconds.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(14).background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 10))
        Text("Save the code under this filename in your password manager. Anyone with the file and the code can open it. Drive cannot replace a lost code.")
            .foregroundStyle(.secondary)
        Toggle("I saved the recovery code separately", isOn: $savedCode)
            .disabled(busy || !(showCode || copyFeedback.hasCopied || savedCode))
    }

    private var recovery: some View {
        VStack(alignment: .leading, spacing: 12) {
            if summary == nil {
                VStack(alignment: .center, spacing: 12) {
                    Image(systemName: attachment == nil ? "doc.badge.arrow.up" : "lock.doc.fill")
                        .font(.system(size: 38))
                        .foregroundStyle(.indigo.gradient)
                    if let attachment {
                        Text(attachment.name).lineLimit(2).truncationMode(.middle)
                    } else {
                        Text(input?.lastPathComponent ?? "Drop an .atdlock backup here").lineLimit(2).truncationMode(.middle)
                        Button("Choose Backup…", systemImage: "folder") { chooseBackup() }
                    }
                }
                .frame(maxWidth: .infinity).frame(height: 158)
                .background(.quaternary.opacity(0.55), in: .rect(cornerRadius: 12))
                .overlay {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(hovering ? Color.indigo : Color.indigo.opacity(0.35),
                                      style: StrokeStyle(lineWidth: hovering ? 2 : 1, dash: [6]))
                }
                .dropDestination(for: URL.self) { urls, _ in
                    guard !busy, attachment == nil, urls.count == 1, let url = urls.first, DriveArchive.OpenFile(url) != nil else {
                        return false
                    }
                    input = url
                    code = ""
                    problem = nil
                    clearVerification()
                    return true
                } isTargeted: { hovering = $0 && attachment == nil }
                if practiceCode == nil { Text("Recovery code").font(.headline) }
            } else if let attachment {
                HStack(spacing: 8) {
                    Image(systemName: "lock.doc.fill")
                        .foregroundStyle(.indigo.gradient)
                    Text(attachment.name)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                }
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "lock.doc.fill")
                        .foregroundStyle(.indigo.gradient)
                    Text(input?.lastPathComponent ?? "No .atdlock file chosen")
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Choose Another…", systemImage: "folder") { chooseBackup() }
                        .controlSize(.small)
                }
            }

            if practiceCode == nil && summary == nil {
                SecureField("40-character recovery code", text: $code)
                    .textFieldStyle(.roundedBorder).privacySensitive()
                    .onChange(of: code) { clearVerification(); problem = nil }
            }

            if let summary {
                HStack(spacing: 12) {
                    let unit = summary.kind == .drive ? "item" : "record"
                    Label(
                        "Verified · \(summary.count) \(unit)\(summary.count == 1 ? "" : "s") · \(ByteCountFormatter.string(fromByteCount: summary.bytes, countStyle: .file))",
                        systemImage: "checkmark.circle.fill"
                    )
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.green)
                    .monospacedDigit()

                    if let tree = explorer.archiveTree, tree.conflictCount > 0 {
                        Label(
                            "\(tree.conflictCount) \(tree.conflictCount == 1 ? "collision" : "collisions") with On My Mac",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.orange)
                        .monospacedDigit()
                    }
                    Spacer()
                }

                if let catalog = summary.catalog, explorer.archiveTree != nil {
                    archiveTreeExplorer(catalog: catalog)
                    Text("Restore adds files, versions and Trash to On My Mac without overwriting existing items. Save to Finder extracts current files only and skips Trash.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("This will create a new unencrypted repository package under Backups on this Mac.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else if practiceCode != nil {
                Text("This sample includes eight items and its own public code. Verify Backup checks the file without changing your library.")
                Text("Try Save to Finder to see four files in two folders. Restore to This Mac also adds a previous version and sample items in Trash.")
                    .foregroundStyle(.secondary)
            } else {
                Text("Enter the code you saved when you made this backup. Drive checks the whole file before you choose what to recover.")
                    .foregroundStyle(.secondary)
                Label("Verification runs on this Mac. No sign-in is needed.", systemImage: "checkmark.shield")
                    .foregroundStyle(.secondary).font(.callout)
            }
        }.disabled(busy)
    }

    private func archiveTreeExplorer(catalog: DriveCatalog) -> some View {
        @Bindable var bindableExplorer = explorer
        let filesRows = explorer.filesRows
        let trashRows = explorer.trashRows
        let hasMatches = explorer.hasMatches

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .font(.caption)
                    TextField("Filter files and folders…", text: $bindableExplorer.search)
                        .textFieldStyle(.plain)
                        .focused($searchFocused)
                    if !explorer.search.isEmpty {
                        Button {
                            explorer.search = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.quaternary.opacity(0.65), in: Capsule())

                Button(explorer.selection.isEmpty ? "Select All" : "Clear Selection") {
                    if explorer.selection.isEmpty {
                        explorer.selectAll()
                    } else {
                        explorer.clearSelection()
                    }
                }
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
                            Divider()
                        }
                    }
                    if !trashRows.isEmpty {
                        treeSectionHeader("Trash", count: trashRows.count, symbol: "trash")
                        ForEach(trashRows) { row in
                            archiveTreeRow(row)
                            Divider()
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.secondary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.secondary.opacity(0.2), lineWidth: 1)
            }
            .overlay {
                if !hasMatches {
                    Text(explorer.search.isEmpty ? "This archive is empty." : "No matching files or folders.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .focusable()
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
        let state = explorer.selectionState(for: node.id)
        let isFocused = explorer.focusedItemID == node.id

        return HStack(spacing: 8) {
            Color.clear
                .frame(width: CGFloat(node.depth) * 16, height: 1)

            Button {
                explorer.toggleSelection(of: node.id)
            } label: {
                Image(systemName: selectionSymbol(for: state))
                    .foregroundStyle(state == .none ? Color.secondary : Color.accentColor)
                    .font(.body)
            }
            .buttonStyle(.plain)
            .help(state == .all ? "Deselect" : "Select")

            if row.hasChildren {
                Button {
                    explorer.toggleExpanded(node.id)
                } label: {
                    Image(systemName: row.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                }
                .buttonStyle(.plain)
            } else {
                Color.clear.frame(width: 12, height: 1)
            }

            DriveIcon(item: item, size: 18)

            Text(item.name)
                .font(.body)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 8)

            collisionIndicator(for: node)

            if !item.isFolder {
                Text(item.displaySize)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .frame(minWidth: 56, alignment: .trailing)

                Button {
                    explorer.focusedItemID = node.id
                    previewFile(item)
                } label: {
                    if explorer.loadingPreviewID == node.id {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "eye")
                            .font(.caption)
                            .foregroundStyle(isFocused ? Color.accentColor : Color.secondary)
                    }
                }
                .buttonStyle(.borderless)
                .disabled(item.current == nil || explorer.loadingPreviewID != nil)
                .help("Quick Look preview (Space)")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(isFocused ? Color.accentColor.opacity(0.14) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            explorer.focusedItemID = node.id
            if row.hasChildren {
                explorer.toggleExpanded(node.id)
            } else if !item.isFolder && item.current != nil {
                previewFile(item)
            }
        }
        .onTapGesture {
            explorer.focusedItemID = node.id
        }
    }

    private func selectionSymbol(for state: DriveArchiveTree.SelectionState) -> String {
        switch state {
        case .none: "square"
        case .partial: "minus.square.fill"
        case .all: "checkmark.square.fill"
        }
    }

    @ViewBuilder
    private func collisionIndicator(for node: DriveArchiveTreeNode) -> some View {
        switch node.collision {
        case .newerOnMac(let date):
            Label("Newer on Mac", systemImage: "exclamationmark.triangle.fill")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.orange)
                .help("On My Mac copy modified \(date.formatted(date: .abbreviated, time: .shortened))")
        case .olderOnMac(let date):
            Label("Older on Mac", systemImage: "clock.arrow.circlepath")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.orange)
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
                .font(.caption2)
                .foregroundStyle(.orange)
        default:
            EmptyView()
        }
    }

    private func previewFile(_ item: DriveItem) {
        guard !item.isFolder, item.current != nil, let input, let summary, explorer.loadingPreviewID == nil else { return }
        let secret = recoveryCode
        let activeSession = previewSession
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
                    itemID: item.id,
                    previewSession: activeSession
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
        }
    }

    private func clearVerification() {
        previewTask?.cancel()
        cleanUpPreview()
        previewSession = nil
        summary = nil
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
        copyFeedback.record(generation)
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        problem = nil
        showCode = false
        task = Task {
            defer { task = nil; job = nil; phase = nil }
            do { try await action() }
            catch is CancellationError { problem = "Cancelled. You can try again." }
            catch { problem = DriveBrowser.describe(error) }
        }
    }

    private func export(_ source: DriveArchive.Source, local: Bool = false) {
        let chosen = local ? nil : DrivePanels.directory("Save Encrypted Backup")
        guard local || chosen != nil else { return }
        let secret = code, shelf = library.backups, name = backupName, step = reportPhase
        run {
            let url = try await queue.driveOperation("Creating and verifying backup", accounts: accounts, kind: .backupExport,
                                                     recordDestination: true, onStart: { job = $0 }) { report in
                let directory: URL
                if let chosen { directory = chosen }
                else { directory = try await shelf.directory() }
                return try await DriveArchive.export(source, code: secret, to: directory, name: name, phase: step, progress: report)
            }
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
        run {
            let name = try await queue.driveOperation("Saving encrypted backup to My Drive", accounts: [account.id],
                                                      kind: .backupExport, onStart: { job = $0 }) { report in
                let target = try await library.cloudDrive(for: account)
                return try await DriveArchive.exportToDrive(source, code: secret, target: target, name: planned, phase: step, progress: report)
            }
            code = ""
            library.changed(account.id)
            success = "Saved and verified \(name) in My Drive for \(account.handle). Open it with your recovery code to restore."
        }
    }

    private func verify() {
        guard let input else { return }
        let secret = recoveryCode, service = store.service, disk = library.disk, shelf = library.backups
        run {
            let inspected = try await queue.driveOperation(
                "Verifying backup",
                accounts: accounts,
                kind: .backupExport,
                onStart: { job = $0 },
                perform: { report in
                    try await DriveArchive.inspectWithSession(input, code: secret, service: service, progress: report)
                }
            )
            let verified = inspected.summary
            try? await shelf.recordVerification(for: input, summary: verified)
            library.backupsChanged()
            let tree: DriveArchiveTree?
            if let catalog = verified.catalog {
                let localCatalog = try? await disk.load()
                tree = await Task.detached(priority: .userInitiated) {
                    DriveArchiveTree.build(archive: catalog, local: localCatalog)
                }.value
            } else {
                tree = nil
            }
            try Task.checkCancellation()
            summary = verified
            previewSession = inspected.previewSession
            explorer.load(tree: tree)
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
        run {
            let url = try await queue.driveOperation("Recovering current files", accounts: accounts, kind: .backupExport,
                                                     recordDestination: true, onStart: { job = $0 }) { report in
                try await DriveArchive.extract(input, code: secret, verified: summary, selection: chosen, to: directory, phase: step, progress: report)
            }
            output = url
            success = "Saved current files to \(directory.lastPathComponent). Your library is unchanged."
            previewSession = nil
            code = ""
        }
    }

    private func restore() {
        guard let input, let summary else { return }
        let chosen = isSelective ? explorer.selection : nil
        let secret = recoveryCode, disk = library.disk, root = store.rootDirectory, service = store.service, step = reportPhase
        run {
            let result = try await queue.driveOperation("Restoring backup", accounts: accounts, kind: .backupExport, onStart: { job = $0 }) { report in
                try await DriveArchive.restore(input, code: secret, to: disk, repositories: root, service: service,
                                               verified: summary, selection: chosen, phase: step, progress: report)
            }
            switch result {
            case .drive:
                library.changed()
                restoredFiles = true
                success = "Your files and version history are now in On My Mac. Deleted items are in Trash."
            case .repository(let package):
                await store.reload()
                output = package.packageURL
                success = "The verified repository is available in Backups on this Mac."
            }
            previewSession = nil
            code = ""
        }
    }
}
