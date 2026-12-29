import AppKit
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

    let filesRoots: [DriveArchiveTreeNode]
    let trashRoots: [DriveArchiveTreeNode]
    let allItemIDs: Set<UUID>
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
    @State private var archiveTree: DriveArchiveTree?
    @State private var expandedFolders = Set<UUID>()
    @State private var selection = Set<UUID>()
    @State private var focusedItemID: UUID?
    @State private var search = ""
    @FocusState private var searchFocused: Bool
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

    private var creating: Bool { source != nil }
    private var isVerifiedDriveTree: Bool { summary?.catalog != nil && success == nil }
    private var isSelective: Bool { !selection.isEmpty }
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
                        selection.isEmpty
                            ? "All \(catalog.items.count) items will be restored"
                            : "\(selection.count) selected · Folders include nested items"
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

                    if let tree = archiveTree, tree.conflictCount > 0 {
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

                if let catalog = summary.catalog, let tree = archiveTree {
                    archiveTreeExplorer(catalog: catalog, tree: tree)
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

    private func archiveTreeExplorer(catalog: DriveCatalog, tree: DriveArchiveTree) -> some View {
        let filesRows = tree.flattenedRows(section: .files, expanded: expandedFolders, filter: search)
        let trashRows = tree.flattenedRows(section: .trash, expanded: expandedFolders, filter: search)
        let hasMatches = !filesRows.isEmpty || !trashRows.isEmpty

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .font(.caption)
                    TextField("Filter files and folders…", text: $search)
                        .textFieldStyle(.plain)
                        .focused($searchFocused)
                    if !search.isEmpty {
                        Button {
                            search = ""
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

                Button(selection.isEmpty ? "Select All" : "Clear Selection") {
                    if selection.isEmpty {
                        selection = tree.allItemIDs
                    } else {
                        selection = []
                    }
                }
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
                            Divider()
                        }
                    }
                    if !trashRows.isEmpty {
                        treeSectionHeader("Trash", count: trashRows.count, symbol: "trash")
                        ForEach(trashRows) { row in
                            archiveTreeRow(row, tree: tree)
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
                    Text(search.isEmpty ? "This archive is empty." : "No matching files or folders.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .focusable()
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

        return HStack(spacing: 8) {
            Color.clear
                .frame(width: CGFloat(node.depth) * 16, height: 1)

            Button {
                tree.toggleSelection(of: node.id, in: &selection)
            } label: {
                Image(systemName: selectionSymbol(for: state))
                    .foregroundStyle(state == .none ? Color.secondary : Color.accentColor)
                    .font(.body)
            }
            .buttonStyle(.plain)
            .help(state == .all ? "Deselect" : "Select")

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
                    focusedItemID = node.id
                    previewFile(item)
                } label: {
                    if loadingPreviewID == node.id {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "eye")
                            .font(.caption)
                            .foregroundStyle(isFocused ? Color.accentColor : Color.secondary)
                    }
                }
                .buttonStyle(.borderless)
                .disabled(item.current == nil || loadingPreviewID != nil)
                .help("Quick Look preview (Space)")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(isFocused ? Color.accentColor.opacity(0.14) : Color.clear)
        .contentShape(Rectangle())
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
            let verified = try await queue.driveOperation("Verifying backup", accounts: accounts, kind: .backupExport, onStart: { job = $0 }) { report in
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
        run {
            let url = try await queue.driveOperation("Recovering current files", accounts: accounts, kind: .backupExport,
                                                     recordDestination: true, onStart: { job = $0 }) { report in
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
            code = ""
        }
    }
}
