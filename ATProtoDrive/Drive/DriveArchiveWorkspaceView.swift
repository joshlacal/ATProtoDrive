import AppKit
import Observation
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// Shared inline route payload stored on `BrowserSession.activeArchiveSession` so all four
/// archive entry points (`DriveRecoveryView`, `BackupsView`, `DriveWorkspace`, and
/// `BrowserSceneRoot.onOpenURL`) open the same three-pane inline archive canvas.
struct ActiveArchiveSession: Identifiable {
    let id = UUID()
    let source: DriveArchive.Source?
    let accounts: Set<String>
    let isSelection: Bool
    let attachment: DriveArchive.Attachment?
    let initialURL: URL?
    let originLabel: String
    let onRestoredFiles: (@MainActor (BrowserSource) -> Void)?

    init(
        source: DriveArchive.Source?,
        accounts: Set<String> = [],
        isSelection: Bool = false,
        attachment: DriveArchive.Attachment? = nil,
        initialURL: URL? = nil,
        originLabel: String = "Backups",
        onRestoredFiles: (@MainActor (BrowserSource) -> Void)? = nil
    ) {
        self.source = source
        self.accounts = accounts
        self.isSelection = isSelection
        self.attachment = attachment
        self.initialURL = initialURL
        self.originLabel = originLabel
        self.onRestoredFiles = onRestoredFiles
    }

    var isCreating: Bool { source != nil }
}

/// Inline three-pane encrypted archive creation and selective recovery workspace.
///
/// Renders inside `MainWindowView`'s detail column while keeping the 230pt left sidebar
/// visible and interactive, pairing a full-height inset outline table (`Name`, `Status`,
/// `Modified`, `Size`) in the center pane with a 1px-divided `320pt` `DriveArchiveInspector`
/// right pane and a pinned bottom action bar.
struct DriveArchiveWorkspaceView: View {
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

    let archiveSession: ActiveArchiveSession
    let session: BrowserSession?
    let library: DriveLibrary
    let store: BackupStore
    let queue: TransferQueue
    let onClose: (() -> Void)?

    @Environment(AccountStore.self) private var accountStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @State private var guardOwnerID = UUID()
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
    @State private var previewSession: DriveArchive.PreviewSession?
    @State private var explorer = DriveArchiveExplorerState()
    @FocusState private var searchFocused: Bool
    @FocusState private var codeFieldFocused: Bool
    @State private var previewURL: URL?
    @State private var previewDirectory: URL?
    @State private var previewTask: Task<Void, Never>?
    @State private var inlinePreview: DriveArchiveInlinePreview = .idle
    @State private var inlinePreviewDirectory: URL?
    @State private var inlinePreviewTask: Task<Void, Never>?
    @State private var success: String?
    @State private var output: URL?
    @State private var restoredFiles = false
    @State private var problem: String?
    @State private var job: UUID?
    @State private var task: Task<Void, Never>?

    private static let maxInlinePreviewBytes: Int64 = 256 * 1024
    private static let maxInlineTextPreviewChars = 4_000

    init(
        archiveSession: ActiveArchiveSession,
        session: BrowserSession? = nil,
        library: DriveLibrary,
        store: BackupStore,
        queue: TransferQueue,
        onClose: (() -> Void)? = nil
    ) {
        self.archiveSession = archiveSession
        self.session = session
        self.library = library
        self.store = store
        self.queue = queue
        self.onClose = onClose
    }

    #if DEBUG
    init(
        previewVerifiedSummary: DriveArchive.Summary,
        previewTree: DriveArchiveTree,
        previewInputURL: URL,
        previewSelection: Set<UUID> = [],
        session: BrowserSession? = nil,
        library: DriveLibrary,
        store: BackupStore,
        queue: TransferQueue
    ) {
        self.archiveSession = ActiveArchiveSession(
            source: nil,
            initialURL: previewInputURL,
            originLabel: "Backups"
        )
        self.session = session
        self.library = library
        self.store = store
        self.queue = queue
        self.onClose = nil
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

    private var source: DriveArchive.Source? { archiveSession.source }
    private var accounts: Set<String> { archiveSession.accounts }
    private var isSelection: Bool { archiveSession.isSelection }
    private var attachment: DriveArchive.Attachment? { archiveSession.attachment }
    private var initialURL: URL? { archiveSession.initialURL }
    private var creating: Bool { source != nil }
    private var isVerifiedDriveTree: Bool { summary?.catalog != nil && success == nil }
    private var isSelective: Bool { explorer.isSelective }
    private var practiceCode: String? { DriveRecoveryResources.practiceCode(for: input) }
    private var recoveryCode: String { practiceCode ?? code }
    private var busy: Bool { task != nil || job != nil }

    private var showsInspector: Bool {
        session?.isInspectorPresented ?? true
    }

    private var archiveDisplayName: String {
        if creating {
            return backupName.filename
        }
        if let attachment {
            return attachment.name
        }
        if let input {
            return input.lastPathComponent
        }
        return practiceCode != nil ? "Practice.atdlock" : "Verify or Restore"
    }

    private var reportPhase: DriveArchive.PhaseHandler {
        { @MainActor step in
            phase = step
            if let jobID = job {
                queue.updatePhase(step.rawValue, for: jobID)
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                centerPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if showsInspector {
                    Rectangle()
                        .fill(DriveTheme.hairlineColor(contrast: contrast))
                        .frame(width: 1)
                        .accessibilityHidden(true)

                    DriveArchiveInspector(mode: inspectorMode)
                        .transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Rectangle()
                .fill(DriveTheme.hairlineColor(contrast: contrast))
                .frame(height: 1)
                .accessibilityHidden(true)

            bottomActionBar
        }
        .background(DriveTheme.workspaceCanvas)
        .navigationTitle(creating ? (isSelection ? "Back Up Selection" : "Create Encrypted Backup") : archiveDisplayName)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: showsInspector)
        .quickLookPreview($previewURL)
        .onChange(of: previewURL) { old, new in
            if old != nil && new == nil {
                cleanUpPreview()
            }
        }
        .onChange(of: busy) { _, _ in
            syncNavigationGuard()
        }
        .onChange(of: explorer.focusedItemID) { _, newID in
            loadInlinePreviewIfAppropriate(for: newID)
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
            syncNavigationGuard()
        }
        .onDisappear {
            clearNavigationGuard()
            filenameCopyTask?.cancel()
            filenameCopyTask = nil
            previewTask?.cancel()
            previewTask = nil
            inlinePreviewTask?.cancel()
            inlinePreviewTask = nil
            cleanUpPreview()
            cleanUpInlinePreview()
            task?.cancel()
            task = nil
            code = ""
            previewSession = nil
            if let scratch {
                try? FileManager.default.removeItem(at: scratch)
                self.scratch = nil
            }
        }
        .task(id: copyFeedback.generation) {
            guard let generation = copyFeedback.generation else { return }
            copyTickNow = Date()
            while copyFeedback.generation == generation {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                copyTickNow = Date()
                copyFeedback.refresh(observing: generation, current: PasteboardHelper.changeCount())
            }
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

    // MARK: - Inspector Mode

    private var inspectorMode: DriveArchiveInspector.Mode {
        if let success {
            return .completed(message: success, outputURL: output)
        }
        if creating {
            return .creation(
                code: code,
                showCode: $showCode,
                savedCode: $savedCode,
                copyFeedback: copyFeedback,
                copyTickNow: copyTickNow,
                busy: busy,
                onCopyCode: { copyCode() }
            )
        }
        if let summary {
            let focusedNode = explorer.focusedItemID.flatMap { explorer.node(for: $0) }
            let localMatch = explorer.focusedItemID.flatMap { explorer.localMatch(for: $0) }
            let currentResolution = explorer.focusedItemID.map { explorer.resolution(for: $0) } ?? .restoreCopy
            return .verified(
                archiveName: archiveDisplayName,
                summary: summary,
                tree: explorer.archiveTree,
                focusedNode: focusedNode,
                localMatch: localMatch,
                resolution: currentResolution,
                inlinePreview: inlinePreview,
                isLoadingQuickLook: explorer.loadingPreviewID != nil && explorer.loadingPreviewID == focusedNode?.id,
                onSelectResolution: { resolution in
                    guard let focusedID = focusedNode?.id else { return }
                    explorer.setResolution(resolution, for: focusedID)
                },
                onQuickLook: {
                    guard let item = focusedNode?.item else { return }
                    previewFile(item)
                }
            )
        }
        return .unlock(archiveName: input?.lastPathComponent ?? attachment?.name, isPractice: practiceCode != nil)
    }

    // MARK: - Center Pane

    private var centerPane: some View {
        VStack(spacing: 0) {
            workspaceToolbar

            Rectangle()
                .fill(DriveTheme.hairlineColor(contrast: contrast))
                .frame(height: 1)
                .accessibilityHidden(true)

            Group {
                if let success {
                    completionView(message: success)
                } else if let source {
                    creationCenterView(source)
                } else if isVerifiedDriveTree, let catalog = summary?.catalog, let tree = explorer.archiveTree {
                    archiveTreeTable(catalog: catalog, tree: tree)
                } else if let summary {
                    verifiedRepositoryCenterView(summary: summary)
                } else {
                    unlockCenterView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let problem {
                problemBanner(problem)
            }
        }
    }

    // MARK: - Two-Row Workspace Toolbar

    private var workspaceToolbar: some View {
        @Bindable var bindableExplorer = explorer

        return VStack(spacing: 0) {
            // Row 1: Breadcrumb + Status Strip + Search + Segmented Filter
            HStack(spacing: 10) {
                Button {
                    closeWorkspace()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(busy ? .tertiary : .secondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .disabled(busy)
                .help(busy ? "Cancel the running transfer before leaving" : "Back to \(archiveSession.originLabel)")
                .accessibilityLabel("Back to \(archiveSession.originLabel)")

                HStack(spacing: 6) {
                    Button(archiveSession.originLabel) {
                        closeWorkspace()
                    }
                    .buttonStyle(.plain)
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .disabled(busy)

                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)

                    Image(systemName: creating ? "lock.shield.fill" : "lock.doc.fill")
                        .font(.callout)
                        .foregroundStyle(DriveTheme.vaultIndigoGradient)
                        .accessibilityHidden(true)

                    Text(archiveDisplayName)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(archiveDisplayName)
                }
                .layoutPriority(1)

                Rectangle()
                    .fill(DriveTheme.hairlineColor(contrast: contrast))
                    .frame(width: 1, height: 14)
                    .accessibilityHidden(true)

                toolbarStatusSummary

                Spacer(minLength: 8)

                if isVerifiedDriveTree {
                    HStack(spacing: 6) {
                        Image(systemName: "line.3.horizontal.decrease")
                            .foregroundStyle(.secondary)
                            .font(.caption)
                            .accessibilityHidden(true)
                        TextField("Filter files and folders…", text: $bindableExplorer.search)
                            .textFieldStyle(.plain)
                            .font(.callout)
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
                            .accessibilityLabel("Clear search")
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .frame(minWidth: 160, idealWidth: 212, maxWidth: 260)
                    .background(DriveTheme.elevatedControlFill, in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(searchFocused ? DriveTheme.focusRingColor(contrast: contrast) : .clear, lineWidth: 2)
                    )

                    Picker("Filter archive items", selection: $bindableExplorer.statusFilter) {
                        ForEach(DriveArchiveFilter.allCases) { filter in
                            Text(filter.rawValue).tag(filter)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 184)
                    .accessibilityLabel("Filter archive items")
                } else if !creating && summary != nil && attachment == nil && success == nil {
                    Button("Choose Another…", systemImage: "folder") {
                        chooseBackup()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(busy)
                }
            }
            .padding(.horizontal, DriveTheme.Spacing.toolbarHorizontal)
            .padding(.vertical, 10)

            // Row 2: Selection Controls & Quick Look Hint (Verified Drive Tree)
            if isVerifiedDriveTree, let tree = explorer.archiveTree {
                Rectangle()
                    .fill(DriveTheme.hairlineColor(contrast: contrast).opacity(0.6))
                    .frame(height: 1)
                    .accessibilityHidden(true)

                HStack(spacing: 12) {
                    Button(explorer.selection.isEmpty ? "Select All" : "Clear Selection") {
                        if explorer.selection.isEmpty {
                            explorer.selectAll()
                        } else {
                            explorer.clearSelection()
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(DriveTheme.systemAccent)

                    if !tree.expandableFolderIDs.isEmpty {
                        let allExpanded = tree.expandableFolderIDs.isSubset(of: explorer.expandedFolders)
                        Button(allExpanded ? "Collapse All" : "Expand All") {
                            explorer.setExpanded(allExpanded ? [] : tree.expandableFolderIDs)
                        }
                        .buttonStyle(.plain)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    }

                    if attachment == nil {
                        Button("Choose Another…") {
                            chooseBackup()
                        }
                        .buttonStyle(.plain)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .disabled(busy)
                    }

                    Spacer(minLength: 8)

                    HStack(spacing: 5) {
                        Text("Space")
                            .font(.system(.caption2, design: .monospaced).weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                DriveTheme.recessedFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency),
                                in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
                            )
                        Text("for Quick Look")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, DriveTheme.Spacing.toolbarHorizontal)
                .padding(.vertical, 7)
            }
        }
        .background(DriveTheme.chromeFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))
    }

    @ViewBuilder
    private var toolbarStatusSummary: some View {
        if let summary {
            let unit = summary.kind == .drive ? "item" : "record"
            HStack(spacing: 5) {
                Image(systemName: "checkmark.shield.fill")
                    .font(.caption)
                    .foregroundStyle(DriveTheme.encryptedGreen)
                Text(
                    "Verified · \(summary.count) \(unit)\(summary.count == 1 ? "" : "s") · \(ByteCountFormatter.string(fromByteCount: summary.bytes, countStyle: .file))"
                )
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
            }
        } else if let source {
            HStack(spacing: 5) {
                Image(systemName: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(DriveTheme.vaultIndigoGradient)
                Text(creationScopeSubtitle(source))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
        } else {
            HStack(spacing: 5) {
                Image(systemName: practiceCode != nil ? "checkmark.shield" : "lock.fill")
                    .font(.caption)
                    .foregroundStyle(practiceCode != nil ? DriveTheme.systemAccent : .secondary)
                Text(practiceCode != nil ? "Practice Archive · Code Pre-filled" : "Locked · Enter recovery code")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private func creationScopeSubtitle(_ source: DriveArchive.Source) -> String {
        switch source {
        case .drive(let catalog, _):
            let count = catalog.items.count
            let bytes = ByteCountFormatter.string(fromByteCount: catalog.byteCount, countStyle: .file)
            return "\(count) \(count == 1 ? "item" : "items") · \(bytes)"
        case .finder(let urls):
            return "\(urls.count) Finder \(urls.count == 1 ? "item" : "items")"
        case .repository(let package, _):
            let count = package.manifest.recordCount
            let bytes = ByteCountFormatter.string(fromByteCount: package.manifest.carByteCount, countStyle: .file)
            return "\(count) \(count == 1 ? "record" : "records") · \(bytes)"
        }
    }

    // MARK: - Full-Height Inset Outline Table (Verified Drive Archive)

    private func archiveTreeTable(catalog: DriveCatalog, tree: DriveArchiveTree) -> some View {
        let filesRows = explorer.filesRows
        let trashRows = explorer.trashRows
        let allVisibleRows = explorer.allVisibleRows
        let hasMatches = explorer.hasMatches

        return VStack(spacing: 0) {
            // Sticky table column header
            HStack(spacing: 0) {
                Text("Name")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 18)
                    .padding(.trailing, 8)
                Text("Status")
                    .frame(width: 132, alignment: .leading)
                    .padding(.horizontal, 8)
                Text("Modified")
                    .frame(width: 148, alignment: .leading)
                    .padding(.horizontal, 8)
                Text("Size")
                    .frame(width: 84, alignment: .trailing)
                    .padding(.leading, 8)
                    .padding(.trailing, 18)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .frame(height: 28)
            .background(DriveTheme.chromeFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))

            Rectangle()
                .fill(DriveTheme.hairlineColor(contrast: contrast))
                .frame(height: 1)
                .accessibilityHidden(true)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !filesRows.isEmpty {
                        tableSectionRow("Files", count: filesRows.count, symbol: "folder.fill", tint: AnyShapeStyle(DriveTheme.folderCyanGradient))
                        ForEach(filesRows) { row in
                            archiveTableRow(row)
                            Divider().opacity(0.4)
                        }
                    }
                    if !trashRows.isEmpty {
                        tableSectionRow("Trash", count: trashRows.count, symbol: "trash", tint: AnyShapeStyle(Color.secondary))
                        ForEach(trashRows) { row in
                            archiveTableRow(row)
                            Divider().opacity(0.4)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                if !hasMatches {
                    VStack(spacing: 10) {
                        Text(emptyTreeMessage)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        if explorer.statusFilter != .all || !explorer.search.isEmpty {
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
            .onKeyPress(.rightArrow) {
                guard !searchFocused,
                      let focusedID = explorer.focusedItemID,
                      let row = allVisibleRows.first(where: { $0.id == focusedID }),
                      row.hasChildren,
                      !row.isExpanded else { return .ignored }
                explorer.toggleExpanded(focusedID)
                return .handled
            }
            .onKeyPress(.leftArrow) {
                guard !searchFocused,
                      let focusedID = explorer.focusedItemID,
                      let row = allVisibleRows.first(where: { $0.id == focusedID }),
                      row.hasChildren,
                      row.isExpanded else { return .ignored }
                explorer.toggleExpanded(focusedID)
                return .handled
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
        .disabled(busy)
    }

    private var emptyTreeMessage: String {
        switch explorer.statusFilter {
        case .conflicts:
            return "No matching conflicts with On My Mac."
        case .new:
            return "No new files matching the current filter."
        case .all:
            return explorer.search.isEmpty ? "This archive is empty." : "No matching files or folders."
        }
    }

    private func tableSectionRow(_ title: String, count: Int, symbol: String, tint: AnyShapeStyle) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.caption)
                .foregroundStyle(tint)
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Spacer()
            Text("\(count)")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .monospacedDigit()
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 6)
        .background(DriveTheme.subtleSurfaceFill)
    }

    private func archiveTableRow(_ row: DriveArchiveTreeRow) -> some View {
        let node = row.node
        let item = node.item
        return DriveArchiveOutlineRowView(
            row: row,
            selectionState: explorer.selectionState(for: node.id),
            isFocused: explorer.focusedItemID == node.id,
            resolution: node.collision.isConflict ? explorer.resolution(for: node.id) : nil,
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

    // MARK: - Inline Creation Center View

    private func creationCenterView(_ source: DriveArchive.Source) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(isSelection ? "Back Up Selection" : "Create Encrypted Backup")
                        .font(.title2.bold())
                    Text(creationDescription(source))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                }

                // Archive Filename Row
                HStack(spacing: 10) {
                    Text("Archive Filename")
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
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
                )

                Divider()

                creationSourceListing(source)
            }
            .padding(24)
            .frame(maxWidth: 780, alignment: .leading)
        }
        .disabled(busy)
    }

    private func creationDescription(_ source: DriveArchive.Source) -> String {
        switch source {
        case .drive(let catalog, _):
            let count = catalog.items.count
            let quantity = "\(count) \(count == 1 ? "item" : "items")"
            let bytes = ByteCountFormatter.string(fromByteCount: catalog.byteCount, countStyle: .file)
            if isSelection {
                return "Encrypt \(quantity) (\(bytes)) in your selection, including previous versions and folder contents. Trash and unselected items are excluded."
            }
            return "Include \(quantity) (\(bytes)) with file contents, previous versions, and Trash. Existing files stay unchanged."
        case .finder(let urls):
            let label = urls.count == 1 ? "“\(urls[0].lastPathComponent)”" : "\(urls.count) selected items"
            return "Encrypt \(label) directly from Finder, including hidden files inside folders. Originals stay in place and no copy is added to On My Mac."
        case .repository:
            return "Create an encrypted .atdlock copy of these repository records. The original local package remains unencrypted and referenced blobs are not downloaded."
        }
    }

    @ViewBuilder
    private func creationSourceListing(_ source: DriveArchive.Source) -> some View {
        switch source {
        case .drive(let catalog, _):
            let topItems = catalog.items.values
                .filter { $0.parent == nil && $0.trashedAt == nil }
                .sorted { lhs, rhs in
                    if lhs.isFolder != rhs.isFolder { return lhs.isFolder }
                    return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                }
            let trashedCount = catalog.items.values.filter { $0.trashedAt != nil }.count
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Included Items")
                        .font(.headline)
                    Spacer()
                    if trashedCount > 0 {
                        Text("Includes \(trashedCount) in Trash")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
                if topItems.isEmpty {
                    Text("No top-level files or folders in this library.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(12)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(topItems.prefix(40).enumerated()), id: \.element.id) { idx, item in
                            HStack(spacing: 10) {
                                DriveIcon(item: item, size: 18)
                                Text(item.name)
                                    .font(.body)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Text(item.isFolder ? "Folder" : item.displaySize)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            if idx < min(topItems.count, 40) - 1 {
                                Divider().opacity(0.45)
                            }
                        }
                        if topItems.count > 40 {
                            Divider().opacity(0.45)
                            Text("And \(topItems.count - 40) more top-level items…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                    .overlay(
                        RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                            .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                }
            }

        case .finder(let urls):
            VStack(alignment: .leading, spacing: 8) {
                Text("Selected Finder Items")
                    .font(.headline)
                VStack(spacing: 0) {
                    ForEach(Array(urls.enumerated()), id: \.offset) { idx, url in
                        HStack(spacing: 10) {
                            Image(systemName: url.hasDirectoryPath ? "folder.fill" : "doc.fill")
                                .foregroundStyle(url.hasDirectoryPath ? AnyShapeStyle(DriveTheme.folderCyanGradient) : AnyShapeStyle(Color.secondary))
                            Text(url.lastPathComponent)
                                .font(.body)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Text(url.deletingLastPathComponent().path)
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                                .truncationMode(.head)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        if idx < urls.count - 1 {
                            Divider().opacity(0.45)
                        }
                    }
                }
                .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
            }

        case .repository(let package, _):
            VStack(alignment: .leading, spacing: 8) {
                Text("Repository Snapshot")
                    .font(.headline)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Target")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(package.manifest.displayTarget)
                            .fontWeight(.medium)
                    }
                    HStack {
                        Text("DID")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(package.manifest.did)
                            .font(.system(.caption, design: .monospaced))
                    }
                    HStack {
                        Text("Records")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(package.manifest.recordCount)")
                            .monospacedDigit()
                    }
                    HStack {
                        Text("Archive Size")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(ByteCountFormatter.string(fromByteCount: package.manifest.carByteCount, countStyle: .file))
                            .monospacedDigit()
                    }
                }
                .font(.callout)
                .padding(14)
                .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
                )
            }
        }
    }

    // MARK: - Inline Unlock & Verified Repository Views

    private var unlockCenterView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .center, spacing: 10) {
                    Image(systemName: attachment == nil ? (input == nil ? "doc.badge.arrow.up" : "lock.doc.fill") : "lock.doc.fill")
                        .font(.system(size: 38))
                        .foregroundStyle(DriveTheme.vaultIndigoGradient)

                    if let attachment {
                        Text(attachment.name)
                            .font(.headline)
                            .lineLimit(2)
                            .truncationMode(.middle)
                    } else {
                        Text(input?.lastPathComponent ?? "Drop an .atdlock backup here")
                            .font(.body.weight(input == nil ? .regular : .semibold))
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
                .frame(height: 154)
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
                                    if let pasted = PasteboardHelper.readString() {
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
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("Built-in Practice Drill · Public Code Pre-filled", systemImage: "checkmark.shield.fill")
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(DriveTheme.systemAccent)
                        Text("Click Verify Backup below to inspect this synthetic eight-item archive in the three-pane workspace without modifying your personal library.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DriveTheme.selectionFill.opacity(0.65), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                    .overlay(
                        RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                            .strokeBorder(DriveTheme.systemAccent.opacity(0.32), lineWidth: 1)
                    )
                }
            }
            .padding(28)
            .frame(maxWidth: 540, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .disabled(busy)
    }

    private func verifiedRepositoryCenterView(summary: DriveArchive.Summary) -> some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "archivebox.fill")
                .font(.system(size: 44))
                .foregroundStyle(DriveTheme.vaultIndigoGradient)
            Text("Verified Repository Archive")
                .font(.title2.bold())
            Text(
                "\(summary.count) \(summary.count == 1 ? "record" : "records") · \(ByteCountFormatter.string(fromByteCount: summary.bytes, countStyle: .file)). Restoring creates a verified unencrypted repository snapshot under Backups on this Mac."
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 460)
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func completionView(message: String) -> some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 52))
                .foregroundStyle(DriveTheme.encryptedGreen)
                .accessibilityHidden(true)

            Text("Complete")
                .font(.title2.bold())

            Text(message)
                .font(.body)
                .textSelection(.enabled)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)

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
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func problemBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(DriveTheme.destructiveRed)
                .padding(.top, 1)
            Text(message)
                .font(.callout)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button("Dismiss") {
                problem = nil
            }
            .buttonStyle(.borderless)
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(
            DriveTheme.bannerFill(
                for: DriveTheme.destructiveRed,
                colorScheme: colorScheme,
                contrast: contrast,
                reduceTransparency: reduceTransparency
            )
        )
    }

    // MARK: - Pinned Bottom Action Bar

    private var bottomActionBar: some View {
        let selectionSummary: DriveArchiveTree.SelectionSummary? = {
            guard isVerifiedDriveTree, let catalog = summary?.catalog, let tree = explorer.archiveTree else { return nil }
            return tree.selectionSummary(for: explorer.selection, in: catalog)
        }()

        return HStack(spacing: 12) {
            if busy {
                busyProgressStrip
            } else if let sel = selectionSummary, let tree = explorer.archiveTree {
                let bytesText = ByteCountFormatter.string(fromByteCount: sel.totalBytes, countStyle: .file)
                let totalCount = tree.allItemIDs.count
                let conflictText = tree.conflictCount == 1 ? "1 conflict" : "\(tree.conflictCount) conflicts"
                VStack(alignment: .leading, spacing: 2) {
                    if sel.isFullArchive {
                        Text("\(totalCount) of \(totalCount) selected · \(conflictText) · \(bytesText)")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    } else {
                        Text("\(sel.effectiveItemCount) of \(totalCount) selected · \(conflictText) · \(bytesText)")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    if !sel.canExtractToFinder && sel.trashedCount > 0 {
                        Text("Deselect Trash items to enable Save to Finder, or use Restore Selected.")
                            .font(.caption2)
                            .foregroundStyle(DriveTheme.conflictAmber)
                    }
                }
            } else if creating {
                Text(savedCode ? "Recovery code confirmed · Ready to save encrypted archive" : "Reveal or copy and confirm your recovery code in the inspector to continue")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if success == nil {
                Text("Verification runs locally on this Mac · No sign-in required")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            if success != nil {
                if restoredFiles, let onRestoredFiles = archiveSession.onRestoredFiles {
                    Button("View Files") {
                        onRestoredFiles(.global(.localDrive))
                    }
                    .buttonStyle(.bordered)
                }
                Button("Done") {
                    closeWorkspace()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            } else if busy {
                Button("Cancel Operation") {
                    task?.cancel()
                    if let job { queue.cancel(jobID: job) }
                }
                .buttonStyle(.bordered)
                .keyboardShortcut(.cancelAction)
            } else {
                if let source {
                    Button("Cancel") {
                        closeWorkspace()
                    }
                    .keyboardShortcut(.cancelAction)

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
                    .disabled(!savedCode || code.isEmpty)

                    Button("Save to Folder…") { export(source) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!savedCode || code.isEmpty)
                } else if let summary {
                    if let catalog = summary.catalog {
                        let extractEnabled = canExtract(catalog)
                        Button("Save to Finder…") { extract() }
                            .buttonStyle(.bordered)
                            .disabled(!extractEnabled)
                            .help(
                                extractEnabled
                                    ? "Extract current active files directly to a Finder folder (skips Trash and version history)"
                                    : "Save to Finder extracts active files only — deselect Trash items to enable"
                            )
                    }
                    Button(isSelective ? "Restore Selected" : "Restore All") { restore() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .help("Import selected items, version history, and Trash into On My Mac")
                } else {
                    Button("Cancel") {
                        closeWorkspace()
                    }
                    .keyboardShortcut(.cancelAction)

                    Button("Verify Backup") { verify() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(input == nil || recoveryCode.isEmpty)
                }
            }
        }
        .padding(.horizontal, DriveTheme.Spacing.toolbarHorizontal)
        .padding(.vertical, 10)
        .frame(minHeight: 46)
        .background(DriveTheme.footerFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))
    }

    private var busyProgressStrip: some View {
        let record = job.flatMap { queue.job(id: $0) }
        let phaseTitle = phase?.rawValue ?? record?.title ?? "Working…"
        let total = record?.totalBytes ?? 0
        let completed = record?.bytesCompleted ?? 0

        return HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)

            Text(phaseTitle)
                .font(.callout.weight(.medium))
                .lineLimit(1)

            if total > 0 {
                ProgressView(value: min(Double(completed), Double(total)), total: Double(total))
                    .progressViewStyle(.linear)
                    .tint(DriveTheme.systemAccent)
                    .frame(width: 140)

                let fraction = min(1.0, max(0.0, Double(completed) / Double(total)))
                Text(fraction, format: .percent.precision(.fractionLength(0)))
                    .font(.system(.caption, design: .monospaced).weight(.medium))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                    .tint(DriveTheme.systemAccent)
                    .frame(width: 120)
            }
        }
    }

    // MARK: - Navigation Safety Guard

    private func syncNavigationGuard() {
        guard let session else { return }
        if busy {
            let owner = guardOwnerID
            session.navigationGuard = BrowserSession.NavigationGuard(ownerID: owner) { _ in
                problem = "A backup or restore transfer is running. Cancel the operation before leaving."
                return false
            }
        } else {
            clearNavigationGuard()
        }
    }

    private func clearNavigationGuard() {
        guard let session, session.navigationGuard?.ownerID == guardOwnerID else { return }
        session.navigationGuard = nil
    }

    private func closeWorkspace() {
        guard !busy else {
            problem = "A backup or restore transfer is running. Cancel the operation before leaving."
            return
        }
        clearNavigationGuard()
        code = ""
        if let onClose {
            onClose()
        } else {
            session?.closeArchiveSession()
        }
    }

    // MARK: - Preview & Quick Look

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

    private func loadInlinePreviewIfAppropriate(for itemID: UUID?) {
        inlinePreviewTask?.cancel()
        inlinePreviewTask = nil
        cleanUpInlinePreview()

        guard let itemID,
              let catalog = summary?.catalog,
              let item = catalog.items[itemID],
              !item.isFolder,
              let version = item.current,
              let input,
              let summary,
              !busy else {
            inlinePreview = .idle
            return
        }

        let contentType = item.contentType
        let isText = contentType.conforms(to: .text)
            || contentType.conforms(to: .sourceCode)
            || contentType.conforms(to: .json)
            || ["md", "markdown", "txt", "json", "csv", "yml", "yaml", "swift", "rs", "py", "js", "ts", "html", "css"].contains(item.fileExtension)
        let isImage = contentType.conforms(to: .image)

        guard (isText || isImage), version.size <= Self.maxInlinePreviewBytes else {
            inlinePreview = .unavailable(item.typeLabel)
            return
        }

        let secret = recoveryCode
        let activeSession = previewSession
        guard !secret.isEmpty else {
            inlinePreview = .idle
            return
        }

        inlinePreview = .loading
        inlinePreviewTask = Task {
            do {
                let prepared = try await DriveArchive.extractPreviewFile(
                    input,
                    code: secret,
                    verified: summary,
                    itemID: item.id,
                    previewSession: activeSession
                )
                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: prepared.directory)
                    return
                }
                inlinePreviewDirectory = prepared.directory

                if isText {
                    let data = try Data(contentsOf: prepared.file, options: [.mappedIfSafe])
                    if let text = String(data: data, encoding: .utf8) {
                        let snippet = text.count > Self.maxInlineTextPreviewChars
                            ? String(text.prefix(Self.maxInlineTextPreviewChars)) + "\n…"
                            : text
                        inlinePreview = .text(snippet)
                    } else {
                        inlinePreview = .unavailable(item.typeLabel)
                    }
                } else if isImage, let image = NSImage(contentsOf: prepared.file) {
                    inlinePreview = .image(image)
                } else {
                    inlinePreview = .unavailable(item.typeLabel)
                }
            } catch is CancellationError {
                cleanUpInlinePreview()
            } catch {
                cleanUpInlinePreview()
                inlinePreview = .unavailable(item.typeLabel)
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

    private func cleanUpInlinePreview() {
        if let dir = inlinePreviewDirectory {
            try? FileManager.default.removeItem(at: dir)
            inlinePreviewDirectory = nil
        }
    }

    // MARK: - Actions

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
        inlinePreviewTask?.cancel()
        cleanUpPreview()
        cleanUpInlinePreview()
        inlinePreview = .idle
        summary = nil
        previewSession = nil
        explorer.reset()
    }

    private func copyCode() {
        let generation = DriveArchiveSheet.copyRecoveryCode(code)
        copyTickNow = Date()
        copyFeedback.record(generation, at: copyTickNow)
    }

    private func copyFilename() {
        _ = PasteboardHelper.copyString(backupName.filename)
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
                    return try await DriveArchive.export(source, code: secret, to: directory, name: name, phase: step, progress: report)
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
            let inspection = try await queue.driveOperation(
                "Verifying backup",
                accounts: accounts,
                kind: .backupExport,
                onStart: {
                    job = $0
                    queue.updatePhase(DriveArchive.Phase.verifying.rawValue, for: $0)
                },
                perform: { report in
                    try await DriveArchive.inspectWithSession(input, code: secret, service: service, progress: report)
                }
            )
            let verified = inspection.summary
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
            previewSession = inspection.previewSession
            let initialFocus = tree?.firstConflictOrFileID()
            explorer.load(tree: tree, initialFocusedID: initialFocus)
            if let initialFocus {
                loadInlinePreviewIfAppropriate(for: initialFocus)
            }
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
            previewSession = nil
        }
    }

    private func restore() {
        guard let input, let summary else { return }
        let resolvedPlan = explorer.resolvedRestorePlan()
        if resolvedPlan.isEmptySelection {
            problem = "All selected items are set to Keep Local. Change a conflict resolution or select additional items to restore."
            return
        }
        let chosen = resolvedPlan.selection
        let replaceLocalIDs = resolvedPlan.localIDsToReplace
        let secret = recoveryCode, disk = library.disk, root = store.rootDirectory, service = store.service, step = reportPhase
        run(pipeline: .restore) {
            let result = try await queue.driveOperation(
                "Restoring backup",
                accounts: accounts,
                kind: .backupExport,
                onStart: { job = $0 },
                perform: { report in
                    if !replaceLocalIDs.isEmpty {
                        let current = try await disk.load()
                        var draft = current
                        var didTrashAny = false
                        let now = Date()
                        for localID in replaceLocalIDs {
                            guard var existing = draft.items[localID], existing.trashedAt == nil else { continue }
                            existing.trashedAt = now
                            try draft.upsert(existing)
                            didTrashAny = true
                        }
                        if didTrashAny {
                            _ = try await disk.save(draft, replacing: current)
                        }
                    }
                    return try await DriveArchive.restore(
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
            )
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
            previewSession = nil
        }
    }
}

/// Full-width outline table row (`Name`, `Status`, `Modified`, `Size`) with local hover state
/// so moving the pointer never re-evaluates `DriveArchiveWorkspaceView.body`.
private struct DriveArchiveOutlineRowView: View {
    let row: DriveArchiveTreeRow
    let selectionState: DriveArchiveTree.SelectionState
    let isFocused: Bool
    let resolution: DriveArchiveConflictResolution?
    let onToggleSelection: () -> Void
    let onToggleExpanded: () -> Void
    let onFocus: () -> Void
    let onPreview: () -> Void

    @State private var isHovered = false

    private var node: DriveArchiveTreeNode { row.node }
    private var item: DriveItem { row.node.item }

    var body: some View {
        HStack(spacing: 0) {
            // Name column (with disclosure, checkbox, icon, title)
            HStack(spacing: 6) {
                Color.clear
                    .frame(width: CGFloat(node.depth) * 16, height: 1)

                if row.hasChildren {
                    Button(action: onToggleExpanded) {
                        Image(systemName: row.isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 14, height: 14)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(row.isExpanded ? "Collapse" : "Expand") \(item.name)")
                    .accessibilityValue(row.isExpanded ? "Expanded" : "Collapsed")
                } else {
                    Color.clear.frame(width: 14, height: 1)
                }

                Button(action: onToggleSelection) {
                    Image(systemName: selectionSymbol(for: selectionState))
                        .foregroundStyle(selectionState == .none ? Color.secondary : DriveTheme.systemAccent)
                        .font(.body)
                }
                .buttonStyle(.plain)
                .help(selectionState == .all ? "Deselect" : "Select")
                .accessibilityLabel("\(selectionState == .all ? "Deselect" : "Select") \(item.name)")
                .accessibilityValue(
                    selectionState == .all ? "Selected" : (selectionState == .partial ? "Partially selected" : "Not selected")
                )

                DriveIcon(item: item, size: 17)

                Text(item.name)
                    .font(.body.weight(isFocused ? .medium : .regular))
                    .foregroundStyle(node.section == .trash ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(item.name)

                Spacer(minLength: 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 14)
            .padding(.trailing, 8)

            // Status column
            statusCell
                .frame(width: 132, alignment: .leading)
                .padding(.horizontal, 8)

            // Modified column
            Text((item.current?.date ?? item.modified).formatted(date: .abbreviated, time: .shortened))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .frame(width: 148, alignment: .leading)
                .padding(.horizontal, 8)

            // Size column
            Text(item.isFolder ? "—" : item.displaySize)
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .frame(width: 84, alignment: .trailing)
                .padding(.leading, 8)
                .padding(.trailing, 18)
        }
        .frame(minHeight: 30)
        .background(
            isFocused
                ? DriveTheme.selectionFill
                : (isHovered ? DriveTheme.hoverFill : Color.clear)
        )
        .overlay(alignment: .leading) {
            if isFocused {
                Rectangle()
                    .fill(DriveTheme.systemAccent)
                    .frame(width: 2)
            }
        }
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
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
    private var statusCell: some View {
        switch node.collision {
        case .newerOnMac(let date):
            Text(resolution == .keepLocal ? "Keep Local" : "Newer on Mac")
                .font(.caption.weight(.medium))
                .foregroundStyle(resolution == .keepLocal ? Color.secondary : DriveTheme.conflictAmber)
                .lineLimit(1)
                .help("On My Mac copy modified \(date.formatted(date: .abbreviated, time: .shortened))")
        case .olderOnMac(let date):
            Text(resolution == .keepLocal ? "Keep Local" : "Older on Mac")
                .font(.caption.weight(.medium))
                .foregroundStyle(resolution == .keepLocal ? Color.secondary : DriveTheme.conflictAmber)
                .lineLimit(1)
                .help("On My Mac copy modified \(date.formatted(date: .abbreviated, time: .shortened))")
        case .identical:
            Text("Identical")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        case .new where !item.isFolder:
            Text("New")
                .font(.caption)
                .foregroundStyle(DriveTheme.systemAccent)
                .lineLimit(1)
        case .folderExists where node.hasDescendantConflict:
            Text("Conflicts")
                .font(.caption.weight(.medium))
                .foregroundStyle(DriveTheme.conflictAmber)
                .lineLimit(1)
        case .folderExists:
            Text("In Library")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        default:
            Text("—")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
    }
}
