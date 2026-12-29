import AppKit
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
    let descendantIDs: Set<UUID>
    let hasDescendantConflict: Bool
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
    private let parentMap: [UUID: UUID?]
    private let childrenMap: [UUID: [UUID]]
    private let descendantMap: [UUID: Set<UUID>]

    static func normalizedPath(of item: DriveItem, in catalog: DriveCatalog) -> String {
        let components = catalog.ancestors(of: item).map(\.name) + [item.name]
        return components.map { DriveFormat.nameKey($0) }.joined(separator: "/")
    }

    static func build(archive: DriveCatalog, local: DriveCatalog?) -> DriveArchiveTree {
        var localByPath: [String: DriveItem] = [:]
        if let local {
            for item in local.items.values where !local.isTrashed(item) {
                localByPath[normalizedPath(of: item, in: local)] = item
            }
        }

        var childrenByParent: [UUID?: [DriveItem]] = [:]
        var parentMap: [UUID: UUID?] = [:]
        for item in archive.items.values {
            parentMap[item.id] = item.parent
            childrenByParent[item.parent, default: []].append(item)
        }

        for key in childrenByParent.keys {
            childrenByParent[key]?.sort { lhs, rhs in
                if lhs.isFolder != rhs.isFolder { return lhs.isFolder }
                let order = lhs.name.localizedStandardCompare(rhs.name)
                return order == .orderedSame ? lhs.id.uuidString < rhs.id.uuidString : order == .orderedAscending
            }
        }

        var childrenIDMap: [UUID: [UUID]] = [:]
        var descendantMap: [UUID: Set<UUID>] = [:]
        var expandableIDs = Set<UUID>()
        var conflicts = 0

        func collision(for item: DriveItem, inSection section: DriveArchiveTreeNode.Section) -> DriveArchiveCollision {
            guard section == .files else { return .new }
            let key = normalizedPath(of: item, in: archive)
            guard let existing = localByPath[key] else { return .new }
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
            depth: Int
        ) -> DriveArchiveTreeNode {
            let directChildren: [DriveItem]
            if section == .files {
                directChildren = (childrenByParent[item.id] ?? []).filter { $0.trashedAt == nil }
            } else {
                directChildren = childrenByParent[item.id] ?? []
            }
            let childNodes = directChildren.map { makeNode($0, section: section, depth: depth + 1) }
            childrenIDMap[item.id] = childNodes.map(\.id)
            if !childNodes.isEmpty {
                expandableIDs.insert(item.id)
            }

            var descendants = Set<UUID>()
            var anyChildConflict = false
            for child in childNodes {
                descendants.insert(child.id)
                descendants.formUnion(child.descendantIDs)
                if child.collision.isConflict || child.hasDescendantConflict {
                    anyChildConflict = true
                }
            }
            descendantMap[item.id] = descendants

            let itemCollision = collision(for: item, inSection: section)
            if itemCollision.isConflict {
                conflicts += 1
            }

            return DriveArchiveTreeNode(
                id: item.id,
                item: item,
                section: section,
                relativePath: archive.relativePath(of: item),
                depth: depth,
                children: childNodes,
                collision: itemCollision,
                descendantIDs: descendants,
                hasDescendantConflict: anyChildConflict
            )
        }

        let filesRoots = (childrenByParent[nil] ?? [])
            .filter { $0.trashedAt == nil }
            .map { makeNode($0, section: .files, depth: 0) }

        let trashRootItems = archive.items.values
            .filter { item in
                item.trashedAt != nil && !archive.ancestors(of: item).contains(where: { $0.trashedAt != nil })
            }
            .sorted { lhs, rhs in
                if lhs.isFolder != rhs.isFolder { return lhs.isFolder }
                let order = lhs.name.localizedStandardCompare(rhs.name)
                return order == .orderedSame ? lhs.id.uuidString < rhs.id.uuidString : order == .orderedAscending
            }
        let trashRoots = trashRootItems.map { makeNode($0, section: .trash, depth: 0) }

        return DriveArchiveTree(
            filesRoots: filesRoots,
            trashRoots: trashRoots,
            allItemIDs: Set(archive.items.keys),
            expandableFolderIDs: expandableIDs,
            conflictCount: conflicts,
            parentMap: parentMap,
            childrenMap: childrenIDMap,
            descendantMap: descendantMap
        )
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

            var childRows: [DriveArchiveTreeRow] = []
            var anyChildMatches = false
            for child in node.children {
                let before = rows.count
                if visitFiltered(child) {
                    anyChildMatches = true
                    childRows.append(contentsOf: rows[before...])
                }
                rows.removeSubrange(before...)
            }
            guard selfMatches || anyChildMatches else { return false }
            rows.append(DriveArchiveTreeRow(node: node, hasChildren: !node.children.isEmpty, isExpanded: anyChildMatches))
            rows.append(contentsOf: childRows)
            return true
        }
        for root in roots { visitFiltered(root) }
        return rows
    }

    func selectionState(for id: UUID, in selection: Set<UUID>) -> SelectionState {
        if selection.contains(id) {
            return .all
        }
        guard let descendants = descendantMap[id], !descendants.isEmpty else {
            return .none
        }
        let selectedDescendants = descendants.intersection(selection)
        if selectedDescendants.isEmpty {
            return .none
        }
        return selectedDescendants.count == descendants.count ? .all : .partial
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
                if let descendants = descendantMap[id] {
                    expanded.formUnion(descendants)
                }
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
        let descendants = descendantMap[id] ?? []
        let currentlySelected = selectionState(for: id, in: selection) == .all

        if currentlySelected {
            // If an ancestor folder was selected as a whole, expand it into its remaining children first.
            var chain: [UUID] = []
            var cursor = parentMap[id] ?? nil
            while let parentID = cursor {
                chain.append(parentID)
                cursor = parentMap[parentID] ?? nil
            }
            for ancestorID in chain.reversed() where selection.contains(ancestorID) {
                selection.remove(ancestorID)
                for childID in childrenMap[ancestorID] ?? [] {
                    selection.insert(childID)
                }
            }
            selection.remove(id)
            selection.subtract(descendants)
        } else {
            selection.insert(id)
            selection.formUnion(descendants)
            // Promote parent folders whose children are now all selected.
            var cursor = parentMap[id] ?? nil
            while let parentID = cursor {
                let children = childrenMap[parentID] ?? []
                if !children.isEmpty && children.allSatisfy({ selection.contains($0) }) {
                    selection.insert(parentID)
                }
                cursor = parentMap[parentID] ?? nil
            }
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
    var onRestoredFiles: (() -> Void)?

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
    @State private var archiveTree: DriveArchiveTree?
    @State private var expandedFolders = Set<UUID>()
    @State private var selection = Set<UUID>()
    @State private var conflictsOnly = false
    @State private var focusedItemID: UUID?
    @State private var hoveredRowID: UUID?
    @State private var search = ""
    @FocusState private var searchFocused: Bool
    @FocusState private var codeFieldFocused: Bool
    @State private var previewURL: URL?
    @State private var previewDirectory: URL?
    @State private var loadingPreviewID: UUID?
    @State private var previewTask: Task<Void, Never>?
    @State private var blockedPreviewNotice: DrivePreviewTrustPolicy.PreviewBlockedNotice?
    @State private var blockedPreviewItem: DriveItem?
    @State private var success: String?
    @State private var output: URL?
    @State private var restoredFiles = false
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
        onRestoredFiles: (() -> Void)? = nil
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
        _archiveTree = State(initialValue: previewTree)
        _expandedFolders = State(initialValue: previewTree.expandableFolderIDs)
        _selection = State(initialValue: previewSelection)
        _focusedItemID = State(initialValue: previewTree.filesRoots.first?.children.first?.id ?? previewTree.filesRoots.first?.id)
    }
    #endif

    private var creating: Bool { source != nil }
    private var isVerifiedDriveTree: Bool { summary?.catalog != nil && success == nil }
    private var isSelective: Bool { !selection.isEmpty }
    private var practiceCode: String? { DriveRecoveryResources.practiceCode(for: input) }
    private var recoveryCode: String { practiceCode ?? code }
    private var busy: Bool { task != nil || job != nil }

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

            if let blocked = blockedPreviewNotice {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "shield.lefthalf.filled")
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(blocked.title)
                            .font(.callout.weight(.medium))
                        Text(blocked.message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    if let blockedItem = blockedPreviewItem,
                       let catalog = summary?.catalog,
                       !catalog.isTrashed(blockedItem) {
                        Button("Save to Finder…") {
                            extract(selectionOverride: [blockedItem.id])
                        }
                        .controlSize(.small)
                        .disabled(busy)
                    }
                }
                .padding(10)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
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
                        onStart: { job = $0 }
                    ) { report in
                        try await attachment.materialize(in: folder, progress: report)
                    }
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
        let phaseTitle = phase?.rawValue ?? record?.title ?? "Working…"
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
            guard isVerifiedDriveTree, let catalog = summary?.catalog, let tree = archiveTree else { return nil }
            return tree.selectionSummary(for: selection, in: catalog)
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
                        Text("Deselect Trash items to enable Save to Finder, or use Restore to This Mac.")
                            .font(.caption2)
                            .foregroundStyle(DriveTheme.conflictAmber)
                    }
                }
            }

            Spacer()

            if success != nil {
                if restoredFiles, let onRestoredFiles {
                    Button("View Files") { dismiss(); onRestoredFiles() }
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
                        Button(
                            library.isSample ? "Backups in Temporary Library" : "Backups on This Mac",
                            systemImage: "internaldrive"
                        ) { export(source, local: true) }
                        if accounts.isEmpty && !accountStore.accounts.isEmpty {
                            Section("My Drive") {
                                ForEach(accountStore.accounts) { account in
                                    Button(account.handle) { exportToDrive(source, account: account) }
                                }
                            }
                        }
                    }
                    .fixedSize()
                    .disabled(!savedCode || code.isEmpty || busy)

                    Button("Save to Folder…") { export(source) }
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
                    Button(isSelective ? "Restore Selected to Mac" : "Restore to This Mac") { restore() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(busy)
                        .help("Import files, version history, and Trash into On My Mac without overwriting existing items")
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
                        .textSelection(.enabled)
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

                if let catalog = summary.catalog, let tree = archiveTree {
                    archiveTreeExplorer(catalog: catalog, tree: tree)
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

            if let tree = archiveTree, tree.conflictCount > 0 {
                Button {
                    conflictsOnly.toggle()
                } label: {
                    Label(
                        "\(tree.conflictCount) \(tree.conflictCount == 1 ? "collision" : "collisions") with On My Mac",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(DriveTheme.conflictAmber)
                    .monospacedDigit()
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        conflictsOnly ? DriveTheme.conflictAmber.opacity(0.22) : DriveTheme.conflictAmber.opacity(0.10),
                        in: Capsule()
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(conflictsOnly ? DriveTheme.conflictAmber : DriveTheme.conflictAmber.opacity(0.35), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .help(conflictsOnly ? "Show all archived items" : "Filter to items that differ from On My Mac")
            }

            Spacer()
        }
    }

    private var destinationExplanationBar: some View {
        HStack(spacing: 12) {
            Label("Restore to This Mac: imports files, versions & Trash (never overwrites)", systemImage: "internaldrive")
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
        let filesRows = tree.flattenedRows(section: .files, expanded: expandedFolders, filter: search, conflictsOnly: conflictsOnly)
        let trashRows = conflictsOnly ? [] : tree.flattenedRows(section: .trash, expanded: expandedFolders, filter: search, conflictsOnly: false)
        let allVisibleRows = filesRows + trashRows
        let hasMatches = !allVisibleRows.isEmpty

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .font(.caption)
                        .accessibilityHidden(true)
                    TextField("Filter files and folders…", text: $search)
                        .textFieldStyle(.plain)
                        .focused($searchFocused)
                        .onExitCommand {
                            search = ""
                            searchFocused = false
                        }
                    if !search.isEmpty {
                        Button("Clear Search", systemImage: "xmark.circle.fill") {
                            search = ""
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
                    let allExpanded = tree.expandableFolderIDs.isSubset(of: expandedFolders)
                    Button(allExpanded ? "Collapse" : "Expand") {
                        expandedFolders = allExpanded ? [] : tree.expandableFolderIDs
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(allExpanded ? "Collapse all folders" : "Expand all folders")
                }

                Button(selection.isEmpty ? "Select All" : "Clear Selection") {
                    if selection.isEmpty {
                        selection = tree.allItemIDs
                    } else {
                        selection = []
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if let focusedID = focusedItemID,
                   let focused = catalog.items[focusedID],
                   !focused.isFolder,
                   focused.current != nil {
                    Button {
                        previewFile(focused)
                    } label: {
                        if loadingPreviewID == focused.id {
                            ProgressView().controlSize(.mini)
                        } else {
                            Label("Quick Look", systemImage: "eye")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(loadingPreviewID != nil)
                    .help("Quick Look selected file (Space)")
                }
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !filesRows.isEmpty {
                        treeSectionHeader("Files", count: filesRows.count, symbol: "folder")
                        ForEach(filesRows) { row in
                            archiveTreeRow(row, tree: tree)
                            Divider().opacity(0.55)
                        }
                    }
                    if !trashRows.isEmpty {
                        treeSectionHeader("Trash", count: trashRows.count, symbol: "trash")
                        ForEach(trashRows) { row in
                            archiveTreeRow(row, tree: tree)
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
                        Text(conflictsOnly ? "No matching collisions." : (search.isEmpty ? "This archive is empty." : "No matching files or folders."))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        if conflictsOnly || !search.isEmpty {
                            Button("Reset Filters") {
                                conflictsOnly = false
                                search = ""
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
                      let focusedID = focusedItemID,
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
        if let currentID = focusedItemID,
           let idx = rows.firstIndex(where: { $0.id == currentID }) {
            let next = max(0, min(rows.count - 1, idx + delta))
            focusedItemID = rows[next].id
        } else {
            focusedItemID = delta > 0 ? rows.first?.id : rows.last?.id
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

    private func archiveTreeRow(_ row: DriveArchiveTreeRow, tree: DriveArchiveTree) -> some View {
        let node = row.node
        let item = node.item
        let state = tree.selectionState(for: node.id, in: selection)
        let isFocused = focusedItemID == node.id
        let isHovered = hoveredRowID == node.id

        return HStack(spacing: 8) {
            Color.clear
                .frame(width: CGFloat(node.depth) * 16, height: 1)

            Button {
                tree.toggleSelection(of: node.id, in: &selection)
            } label: {
                Image(systemName: selectionSymbol(for: state))
                    .foregroundStyle(state == .none ? Color.secondary : DriveTheme.systemAccent)
                    .font(.body)
            }
            .buttonStyle(.plain)
            .help(state == .all ? "Deselect" : "Select")
            .accessibilityLabel("\(state == .all ? "Deselect" : "Select") \(item.name)")

            if row.hasChildren {
                Button {
                    if expandedFolders.contains(node.id) {
                        expandedFolders.remove(node.id)
                    } else {
                        expandedFolders.insert(node.id)
                    }
                } label: {
                    Image(systemName: row.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(row.isExpanded ? "Collapse" : "Expand") \(item.name)")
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

            collisionIndicator(for: node)

            if !item.isFolder {
                Text(item.displaySize)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .frame(minWidth: 64, alignment: .trailing)

                Button {
                    focusedItemID = node.id
                    previewFile(item)
                } label: {
                    if loadingPreviewID == node.id {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "eye")
                            .font(.caption)
                            .foregroundStyle(isFocused ? DriveTheme.systemAccent : Color.secondary)
                    }
                }
                .buttonStyle(.borderless)
                .disabled(item.current == nil || loadingPreviewID != nil)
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
            if hovering {
                hoveredRowID = node.id
            } else if hoveredRowID == node.id {
                hoveredRowID = nil
            }
        }
        .onTapGesture(count: 2) {
            focusedItemID = node.id
            if row.hasChildren {
                if expandedFolders.contains(node.id) {
                    expandedFolders.remove(node.id)
                } else {
                    expandedFolders.insert(node.id)
                }
            } else if !item.isFolder && item.current != nil {
                previewFile(item)
            }
        }
        .onTapGesture {
            focusedItemID = node.id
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

    // MARK: - Actions

    private func previewFile(_ item: DriveItem) {
        guard !item.isFolder, item.current != nil, let input, let summary, loadingPreviewID == nil else { return }
        problem = nil
        blockedPreviewNotice = nil
        blockedPreviewItem = nil
        if !DrivePreviewTrustPolicy.isSafePreviewFileName(item.name, contentType: item.contentType) {
            cleanUpPreview()
            blockedPreviewItem = item
            blockedPreviewNotice = DrivePreviewTrustPolicy.blockedNotice(
                for: item.name,
                contentType: item.contentType,
                origin: .archive
            )
            return
        }
        let secret = recoveryCode
        loadingPreviewID = item.id
        previewTask?.cancel()
        previewTask = Task {
            defer { loadingPreviewID = nil }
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
            } catch DriveError.previewFormatNotAllowed {
                cleanUpPreview()
                blockedPreviewItem = item
                blockedPreviewNotice = DrivePreviewTrustPolicy.blockedNotice(
                    for: item.name,
                    contentType: item.contentType,
                    origin: .archive
                )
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
        previewTask?.cancel()
        cleanUpPreview()
        blockedPreviewNotice = nil
        blockedPreviewItem = nil
        summary = nil
        archiveTree = nil
        expandedFolders = []
        selection = []
        conflictsOnly = false
        focusedItemID = nil
        search = ""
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
                onStart: { job = $0 }
            ) { report in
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
        run(pipeline: .exportCloud) {
            let name = try await queue.driveOperation(
                "Saving encrypted backup to My Drive",
                accounts: [account.id],
                kind: .backupExport,
                onStart: { job = $0 }
            ) { report in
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
        run(pipeline: .verify) {
            phase = .verifying
            let verified = try await queue.driveOperation(
                "Verifying backup",
                accounts: accounts,
                kind: .backupExport,
                onStart: {
                    job = $0
                    queue.updatePhase(DriveArchive.Phase.verifying.rawValue, for: $0)
                }
            ) { report in
                try await DriveArchive.inspect(input, code: secret, service: service, progress: report)
            }
            summary = verified
            try? await shelf.recordVerification(for: input, summary: verified)
            library.backupsChanged()
            if let catalog = verified.catalog {
                let localCatalog = try? await disk.load()
                let tree = DriveArchiveTree.build(archive: catalog, local: localCatalog)
                archiveTree = tree
                expandedFolders = Set(tree.filesRoots.filter { !$0.children.isEmpty }.map(\.id))
            } else {
                archiveTree = nil
                expandedFolders = []
            }
        }
    }

    private func canExtract(_ catalog: DriveCatalog) -> Bool {
        if !isSelective { return catalog.items.values.contains { $0.parent == nil && $0.trashedAt == nil } }
        return !selection.isEmpty && selection.allSatisfy {
            guard let item = catalog.items[$0] else { return false }
            return !catalog.isTrashed(item)
        }
    }

    private func extract(selectionOverride: Set<UUID>? = nil) {
        guard let input, let summary, let directory = DrivePanels.directory("Save Current Files") else { return }
        let chosen = selectionOverride ?? (isSelective ? selection : nil)
        let secret = recoveryCode, step = reportPhase
        run(pipeline: .extract) {
            let url = try await queue.driveOperation(
                "Recovering current files",
                accounts: accounts,
                kind: .backupExport,
                recordDestination: true,
                onStart: { job = $0 }
            ) { report in
                try await DriveArchive.extract(input, code: secret, verified: summary, selection: chosen, to: directory, phase: step, progress: report)
            }
            output = url
            success = "Saved current files to \(directory.lastPathComponent). Your library is unchanged."
            code = ""
        }
    }

    private func restore() {
        guard let input, let summary else { return }
        let chosen = isSelective ? selection : nil
        let secret = recoveryCode, disk = library.disk, root = store.rootDirectory, service = store.service, step = reportPhase
        run(pipeline: .restore) {
            let result = try await queue.driveOperation(
                "Restoring backup",
                accounts: accounts,
                kind: .backupExport,
                onStart: { job = $0 }
            ) { report in
                try await DriveArchive.restore(
                    input,
                    code: secret,
                    to: disk,
                    repositories: root,
                    service: service,
                    verified: summary,
                    selection: chosen,
                    phase: step,
                    progress: report
                )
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
            code = ""
        }
    }
}
