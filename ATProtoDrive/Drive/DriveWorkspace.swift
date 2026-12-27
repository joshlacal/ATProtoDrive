import AppKit
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// Measure the detail pane, since the sidebar can be resized or hidden independently.
struct DriveInspectorLayout {
    static let fileMinimum: CGFloat = 380
    static let inspectorWidth: CGFloat = 264
    let stacked: Bool
    let height: CGFloat?

    init(available: CGSize) {
        stacked = available.width < Self.fileMinimum + 1 + Self.inspectorWidth
        height = stacked ? min(320, available.height * 0.45) : nil
    }
}

struct DriveWorkspace: View {
    @Bindable var session: BrowserSession
    let refreshToken: Int
    @State var model: DriveBrowser
    @Environment(AccountStore.self) var accounts
    @Environment(DriveFinderController.self) private var finderController: DriveFinderController?
    @AppStorage("ATProtoDrive.showGrid") var grid = false
    @FocusState var searching: Bool
    @FocusState var filesFocused: Bool
    @State var dropTarget = false
    @State var compactControls = false
    @State var lastSelection: UUID?
    @State var selectionAnchor: UUID?
    @State private var encryptOnSetup = true
    @State private var setupRecoveryCode: String?
    @State private var setupConfirmedSaved = false
    @State private var unlockCode = ""
    @State private var stageRailWidth: CGFloat = 256
    @State private var stageExpanded = false
    @State private var pendingStageAction: PendingStageAction?

    private enum PendingStageAction {
        case close
        case select(DriveItem)
        case open(DriveItem)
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

    init(session: BrowserSession, refreshToken: Int, storage: any DriveStorage,
         library: DriveLibrary, queue: TransferQueue, account: AccountStore.Account? = nil, readOnly: Bool = false) {
        self.init(session: session, refreshToken: refreshToken,
                  model: DriveBrowser(storage: storage, library: library, account: account, queue: queue, readOnly: readOnly))
    }

    init(session: BrowserSession, refreshToken: Int, model: DriveBrowser) {
        self.session = session
        self.refreshToken = refreshToken
        _model = State(initialValue: model)
    }

    private var location: String {
        if model.readOnly { return "Shared with Me" }
        if model.account != nil { return "My Drive" }
        return model.library.isSample ? "On My Mac · Sample" : "On My Mac"
    }

    private var rootSection: DriveSection {
        DriveSection.allCases.first { $0.localSource == session.selectedSource } ?? .files
    }

    private var currentSection: DriveSection {
        if let raw = session.path?.driveSection, let section = DriveSection(rawValue: raw) { return section }
        return rootSection
    }

    var body: some View {
        @Bindable var model = model
        GeometryReader { proxy in
            let layout = DriveInspectorLayout(available: proxy.size)
            // Keep the same table, focus and inspector state as the split changes direction.
            let split = layout.stacked ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
            split {
                VStack(spacing: 0) {
                    if model.loaded {
                        fileToolbar
                        Divider()
                        if let problem = model.problem { banner(problem, failed: true) }
                        if let result = model.hiddenResult {
                            banner(result.title(in: model.catalog, root: location), failed: false, result: result.target)
                        } else if let notice = model.notice {
                            banner(notice, failed: false)
                        }
                        workspaceContent
                        Divider()
                        statusBar
                    } else if model.vaultLocked {
                        unlockView
                    } else if model.setupRequired {
                        setup
                    } else if let error = model.problem {
                        ContentUnavailableView {
                            Label("Drive unavailable", systemImage: "icloud.slash")
                        } description: {
                            Text(error)
                        } actions: {
                            Button("Try Again") { Task { await model.load() } }
                        }
                    } else {
                        ProgressView("Opening \(location)…").frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(minWidth: DriveInspectorLayout.fileMinimum, maxWidth: .infinity, maxHeight: .infinity)
                .onGeometryChange(for: Bool.self) { $0.size.width < 640 } action: { compactControls = $0 }
                if session.isInspectorPresented, model.loaded {
                    Rectangle()
                        .fill(.separator)
                        .frame(width: layout.stacked ? nil : 1, height: layout.stacked ? 1 : nil)
                        .accessibilityHidden(true)
                    DriveInspector(model: model, title: location, layout: layout, openFolder: open) { item in
                        navigate(item.parent, selecting: item.id)
                    }
                    .frame(width: layout.stacked ? nil : DriveInspectorLayout.inspectorWidth, height: layout.height)
                }
            }
        }
        .navigationTitle(location)
        .navigationSubtitle(model.account?.handle ?? (model.library.isSample ? "Temporary library" : "Local files"))
        .focusedSceneValue(\.browserFocusSearchAction, session.driveFindAction)
        .focusedSceneValue(\.folderBrowser, model.loaded && model.busy == nil && model.dialog == nil && model.preview == nil ? model : nil)
        .onChange(of: session.driveFindToken) { searching = true }
        .focusedSceneValue(\.enclosingFolderSession, canGoUp ? session : nil)
        .onChange(of: session.enclosingFolderToken) {
            guard canGoUp, let child = model.enclosingFolderChild else { return }
            navigate(child.parent, selecting: child.id)
        }
        .quickLookPreview($model.popOutPreview)
        .onChange(of: model.selection) { _, _ in
            guard case .quickPreview(let current) = model.stage,
                  let selected = model.selected,
                  selected.id != current.id else { return }
            model.openInlinePreview(for: selected)
        }
        .onChange(of: model.hasActiveEditorStage) { _, active in
            if !active { Task { await model.refreshIfNeeded() } }
        }
        .alert("Discard unsaved changes?", isPresented: Binding(
            get: { pendingStageAction != nil },
            set: { if !$0 { pendingStageAction = nil } }
        )) {
            Button("Keep Editing", role: .cancel) { pendingStageAction = nil }
                .keyboardShortcut(.defaultAction)
            Button("Discard Changes", role: .destructive) {
                let action = pendingStageAction
                pendingStageAction = nil
                performStageAction(action)
            }
        } message: {
            Text(model.stage?.draft?.item == nil
                 ? "This new document hasn’t been saved."
                 : "The last saved version will stay unchanged.")
        }
        .task(id: refreshToken) {
            if let finderController {
                model.onLocalChange = { [weak finderController] accountID in
                    finderController?.notifyLocalChange(accountID: accountID)
                }
                model.onVaultUnlocked = { [weak finderController] accountID in
                    guard let accountID else { return }
                    Task { await finderController?.handleVaultUnlocked(did: accountID) }
                }
                model.onVaultLocked = { [weak finderController] accountID in
                    guard let accountID else { return }
                    await finderController?.handleVaultLocked(did: accountID)
                }
            }
            await model.load()
            #if DEBUG
            if !Task.isCancelled, model.loaded, model.library.isSample, model.account == nil,
               let destination = model.library.sampleDocument,
               let brief = model.visible.first(where: { $0.name == "Project brief.txt" }) {
                model.library.sampleDocument = nil
                model.selection = [brief.id]
                switch destination {
                case .editor:
                    model.edit(brief)
                case .move:
                    model.movePopoverPresented = true
                case .inspector, .comparison:
                    session.isInspectorPresented = true
                    if destination == .comparison { model.dialog = .compare(brief) }
                }
            }
            #endif
        }
        .onChange(of: model.loaded ? model.catalog : nil, initial: true) { _, catalog in
            if let catalog { session.reconcileDriveFolders(in: catalog) }
        }
        .onChange(of: session.path, initial: true) { previous, path in
            guard let path, path.source.isDrive, path.source == session.selectedSource else { return }
            // A catalog repair already updated the query. Navigating again would
            // discard the search, filters and sort that led to the deletion.
            if model.loaded, let previous, let folder = previous.driveFolder,
               previous.driveRootAfterRemoval == path, (try? model.catalog.folder(folder)) == nil,
               model.query.folder == nil { return }
            model.navigate(to: path.driveFolder, section: currentSection, selecting: path.driveSelection)
            if model.loaded, path.driveFolder != model.query.folder {
                session.reconcileDriveFolders(in: model.catalog)
            }
        }
        .onChange(of: model.library.token(model.account?.id)) {
            Task { await model.refreshIfNeeded() }
        }
        .onChange(of: model.dialog?.id) { _, dialog in
            if dialog == nil { Task { await model.refreshIfNeeded() } }
        }
        .onDisappear {
            model.clearPreview()
            if model.busy == "Preparing preview" { model.cancel() }
        }
        .sheet(item: $model.dialog) { dialog in
            if case .goToFolder = dialog {
                DriveFolderPrompt(model: model, location: location) { folder in
                    model.dialog = nil
                    navigate(folder)
                }
            } else if case .usage(let usage) = dialog {
                DriveUsageSheet(catalog: model.catalog, location: model.readOnly ? "Shared copy" : location, usage: usage) { item in
                    navigate(item.parent, selecting: item.id)
                }
            } else {
                DriveDialogView(dialog: dialog, model: model)
            }
        }
    }

    private var unlockView: some View {
        ContentUnavailableView {
            Label("Unlock My Drive", systemImage: "lock.shield")
        } description: {
            VStack(spacing: 12) {
                Text("This personal Space is end-to-end encrypted with Labyrinth. Enter your 40-character recovery code to unlock it on this Mac.")
                TextField("XXXXX-XXXXX-XXXXX-XXXXX-XXXXX-XXXXX-XXXXX-XXXXX", text: $unlockCode)
                    .textFieldStyle(.roundedBorder)
                    .font(.body.monospaced())
                    .frame(maxWidth: 420)
                    .onSubmit {
                        let code = unlockCode
                        model.unlockVault(recoveryCode: code)
                    }
                if let error = model.problem {
                    Text(error).foregroundStyle(.red).textSelection(.enabled)
                }
            }
            .frame(maxWidth: 460)
        } actions: {
            if let label = model.busy {
                ProgressView(label).controlSize(.small)
            } else {
                Button("Unlock My Drive") {
                    let code = unlockCode
                    model.unlockVault(recoveryCode: code)
                }
                .buttonStyle(.borderedProminent)
                .disabled(unlockCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Refresh") { Task { await model.load() } }
            }
        }
        .onDisappear { unlockCode = "" }
    }

    private var setup: some View {
        ContentUnavailableView {
            Label("Set up My Drive", systemImage: encryptOnSetup ? "lock.icloud" : "icloud")
        } description: {
            VStack(spacing: 12) {
                Text("Create a personal Space for \(model.account?.handle ?? "your account"). Only this account can open it through Drive.")
                Toggle(isOn: $encryptOnSetup) {
                    Text("End-to-end encrypt with Labyrinth")
                        .fontWeight(.medium)
                }
                .onChange(of: encryptOnSetup) { _, on in
                    if !on {
                        setupRecoveryCode = nil
                        setupConfirmedSaved = false
                    }
                }
                Text(encryptOnSetup
                     ? "Every file, folder name, version, and index revision is encrypted before upload. Save the generated recovery code separately — losing it can make your drive unrecoverable."
                     : "Ordinary Space files are readable by your hosting server.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if let setupRecoveryCode, encryptOnSetup {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(setupRecoveryCode)
                            .font(.body.monospaced())
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
                            .textSelection(.enabled)
                        HStack {
                            Button("Copy Code", systemImage: "doc.on.doc") {
                                _ = Self.copyRecoveryCode(setupRecoveryCode)
                            }
                            Spacer()
                        }
                        Toggle("I saved this 40-character recovery code", isOn: $setupConfirmedSaved)
                    }
                    .frame(maxWidth: 440)
                }
                Text("Local files stay on this Mac until you choose to copy them.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if let error = model.problem { Text(error).foregroundStyle(.red) }
            }.frame(maxWidth: 460)
        } actions: {
            if let label = model.busy {
                ProgressView(label).controlSize(.small)
            } else if encryptOnSetup {
                if let setupRecoveryCode {
                    Button("Create Encrypted My Drive") {
                        model.createPersonal(encrypted: true, recoveryCode: setupRecoveryCode)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!setupConfirmedSaved)
                } else {
                    Button("Create Encrypted My Drive…") {
                        do {
                            setupRecoveryCode = try DriveSpaceCipher.generateRecoveryCode()
                            setupConfirmedSaved = false
                        } catch {
                            model.problem = DriveBrowser.describe(error)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
                Button("Refresh") { Task { await model.load() } }
            } else {
                Button("Create Personal Space") { model.createPersonal(encrypted: false) }.buttonStyle(.borderedProminent)
                Button("Refresh") { Task { await model.load() } }
            }
        }
        .onDisappear { setupRecoveryCode = nil }
    }

    private func banner(_ message: String, failed: Bool, result: DriveItem? = nil) -> some View {
        HStack {
            Image(systemName: failed ? "exclamationmark.circle" : "checkmark.circle.fill")
                .foregroundStyle(failed ? Color.orange : Color.green)
            if let result {
                VStack(alignment: .leading, spacing: 2) {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(2).truncationMode(.middle).help(message)
                    Text(result.name).lineLimit(1).truncationMode(.middle).help(result.name)
                }
                Spacer(minLength: 0)
                Button("Show in Folder") {
                    guard let item = model.hiddenResult?.target, item.id == result.id else { return }
                    searching = false
                    model.dismissResult()
                    navigate(item.parent, selecting: item.id)
                }
                .fixedSize()
                .help("Show \(result.name) in its folder")
            } else {
                Text(message).textSelection(.enabled).lineLimit(3)
                Spacer()
            }
            Button("Dismiss", systemImage: "xmark") {
                if failed { model.problem = nil }
                else if result != nil { model.dismissResult() }
                else { model.notice = nil }
            }
            .labelStyle(.iconOnly).buttonStyle(.plain)
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(.quaternary.opacity(0.5))
    }

    private var fileToolbar: some View {
        @Bindable var model = model
        return VStack(spacing: 12) {
            HStack(spacing: compactControls ? 6 : 10) {
                if !model.readOnly {
                    Menu {
                        Button("New Folder…", systemImage: "folder.badge.plus") { model.dialog = .newFolder }
                            .keyboardShortcut("n", modifiers: [.command, .shift])
                        if !model.selection.isEmpty {
                            Button("New Folder with Selection…", systemImage: "folder.badge.plus") {
                                model.prepareGroup(model.selection)
                            }
                            .keyboardShortcut("n", modifiers: [.command, .control])
                        }
                        Button("Text Document…", systemImage: "doc.badge.plus") { model.newTextDocument() }
                    } label: {
                        toolbarLabel("New", symbol: "plus")
                    }
                    .menuStyle(.button).buttonStyle(.borderedProminent).help("Create a folder or text document")
                    .fixedSize().disabled(!model.canAdd)
                    Menu {
                        Button(model.account == nil ? "Import Copies…" : "Upload Copies…", systemImage: "arrow.up.doc") { chooseFiles() }
                            .keyboardShortcut("u", modifiers: .command)
                        Button("Update from Finder…", systemImage: "arrow.triangle.2.circlepath") { chooseFiles(compare: true) }
                            .keyboardShortcut("u", modifiers: [.command, .option])
                    } label: {
                        toolbarLabel(model.account == nil ? "Import" : "Upload", symbol: "arrow.up.doc")
                    } primaryAction: {
                        chooseFiles()
                    }
                    // AppKit caches the split button's initial icon-only width during window restoration.
                    .menuStyle(.button)
                    .id(compactControls)
                    .frame(width: compactControls ? 50 : 114)
                    .disabled(!model.canAdd)
                    .help("Choose files or folders (⌘U). Use the arrow to compare changes with Finder (⌥⌘U).")
                }
                Menu {
                    Button("Back Up Selection…", systemImage: "lock.doc") { model.backUpSelection(model.selection) }
                        .disabled(model.selection.isEmpty || model.query.section == .trash)
                    Button("Create Encrypted Backup…", systemImage: "lock.shield") { model.dialog = .backup }
                    Button("Verify or Restore…", systemImage: "arrow.counterclockwise") { model.dialog = .recover }
                } label: {
                    toolbarLabel("Backups", symbol: "lock.shield")
                }
                .menuStyle(.button).fixedSize().help("Create, verify or restore an encrypted backup")
                .disabled(model.busy != nil)
                Spacer(minLength: 0)
                if model.account != nil, !model.readOnly {
                    Picker("Show", selection: Binding(get: { model.query.section }, set: { navigate(nil, section: $0) })) {
                        ForEach(DriveSection.allCases) { section in
                            Label(section.rawValue, systemImage: section.icon).tag(section)
                        }
                    }
                    .labelsHidden().frame(width: compactControls ? 82 : 108)
                }
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(searchPrompt, text: $model.query.search)
                        .textFieldStyle(.plain).focused($searching)
                        .accessibilityHint("Press Down Arrow to select the first result.")
                        .onKeyPress(.downArrow, phases: .down) { press in
                            guard press.modifiers.intersection([.command, .control, .option, .shift]).isEmpty,
                                  !session.isLocationPickerPresented,
                                  (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true,
                                  let id = model.selectFirstSearchResult() else { return .ignored }
                            lastSelection = id
                            selectionAnchor = id
                            searching = false
                            filesFocused = true
                            return .handled
                        }
                        .onExitCommand { model.query.search = ""; searching = false }
                    if !model.query.search.isEmpty {
                        Button("Clear", systemImage: "xmark.circle.fill") { model.query.search = "" }
                            .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 6).padding(.horizontal, 9)
                .frame(minWidth: 100, idealWidth: 212, maxWidth: 260)
                .background(.quaternary.opacity(0.65), in: .capsule)
                .overlay(Capsule().strokeBorder(searching ? Color.accentColor : .clear, lineWidth: 2))
            }
            .controlSize(compactControls ? .small : .regular)
            HStack(spacing: 8) {
                if !model.query.term.isEmpty, model.query.section == .files,
                   let id = model.query.folder, let folder = model.catalog.items[id] {
                    Picker("Search scope", selection: $model.query.searchInFolder) {
                        Text("All files").tag(false)
                        Text(compactControls ? "This folder" : folder.name).lineLimit(1).truncationMode(.middle).tag(true)
                    }
                    .labelsHidden().pickerStyle(.segmented).frame(maxWidth: 240)
                    .help("Search all files or just “\(folder.name)” and its subfolders")
                } else {
                    breadcrumbs
                }
                Spacer(minLength: 4)
                if !model.selection.isEmpty {
                    if !compactControls && model.query.section != .trash {
                        if !model.readOnly {
                            Button("Move to…", systemImage: "folder") { model.movePopoverPresented = true }
                                .labelStyle(.iconOnly)
                                .help("Move selected items to another folder")
                        }
                        Button("Save to Finder", systemImage: "square.and.arrow.down") { saveToFinder() }
                            .labelStyle(.iconOnly)
                            .help("Save selected items to Finder")
                    }
                    Menu { actions(model.selection) } label: { Image(systemName: "ellipsis.circle") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .accessibilityLabel("Selection actions")
                        .popover(isPresented: $model.movePopoverPresented, arrowEdge: .bottom) {
                            DriveMoveTreePopover(model: model, selection: model.selection) {
                                model.movePopoverPresented = false
                            }
                        }
                }
                Menu {
                    Picker("Type", selection: $model.query.filter) {
                        ForEach(DriveFilter.allCases) { Text($0.rawValue).tag($0) }
                    }
                    Picker("Filter", selection: $model.query.criterion) {
                        ForEach(DriveCriterion.allCases) { Text($0.rawValue).tag($0) }
                    }
                    if model.query.hasFilters {
                        Button("Clear Filters", systemImage: "xmark.circle") { model.query.clearFilters() }
                    }
                    Divider()
                    Picker("Sort by", selection: $model.query.sort) {
                        ForEach(DriveSort.allCases) { Text($0.rawValue).tag($0) }
                    }
                    Button(model.query.ascending ? "Sort Descending" : "Sort Ascending",
                           systemImage: model.query.ascending ? "arrow.down" : "arrow.up") {
                        model.query.ascending.toggle()
                    }
                } label: {
                    toolbarLabel("Sort & Filter", symbol: model.query.hasFilters
                          ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                }
                .menuStyle(.borderlessButton).fixedSize()
                .help("Sort and filter files")
                Picker("Layout", selection: $grid) {
                    Image(systemName: "list.bullet").tag(false).accessibilityLabel("List")
                    Image(systemName: "square.grid.2x2").tag(true).accessibilityLabel("Grid")
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 68)
            }
            .buttonStyle(.borderless)
            if model.query.hasFilters {
                HStack(spacing: 8) {
                    Text("Filters").font(.callout).foregroundStyle(.secondary)
                    if model.query.filter != .all {
                        filterChip(model.query.filter.rawValue) { model.query.filter = .all }
                    }
                    if model.query.criterion != .any {
                        filterChip(model.query.criterion.rawValue) { model.query.criterion = .any }
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
    }

    @ViewBuilder
    private func toolbarLabel(_ title: String, symbol: String) -> some View {
        if compactControls {
            Label(title, systemImage: symbol).labelStyle(.iconOnly)
        } else {
            Label(title, systemImage: symbol)
        }
    }

    private var searchPrompt: String {
        if model.query.section != .files { return "Search \(model.query.section.rawValue)" }
        return model.query.searchInFolder && model.query.folder != nil ? "Search this folder" : "Search all files"
    }

    private func filterChip(_ title: String, remove: @escaping () -> Void) -> some View {
        Button(action: remove) {
            HStack(spacing: 5) {
                Text(title).lineLimit(1)
                Image(systemName: "xmark.circle.fill")
            }
            .font(.callout).padding(.horizontal, 8).padding(.vertical, 3)
            .background(.tint.opacity(0.12), in: .capsule)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Remove \(title) filter")
        .help("Remove \(title) filter")
    }

    private var canGoUp: Bool {
        !searching && !session.isLocationPickerPresented && model.enclosingFolderChild != nil
    }

    private func followBreadcrumb(_ folder: UUID?) {
        navigate(folder, selecting: model.breadcrumbChild(of: folder))
    }

    private var breadcrumbs: some View {
        HStack(spacing: 6) {
            Button(model.readOnly ? "Shared copy" : location) { followBreadcrumb(nil) }
                .lineLimit(1).font(.headline)
            if !model.query.term.isEmpty {
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                Text(model.query.section == .files ? "Search results" : "Search in \(model.query.section.rawValue)").lineLimit(1)
            } else if model.query.section != .files {
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                Text(model.query.section.rawValue).fontWeight(.medium)
            } else if let folder = model.query.folder.flatMap({ model.catalog.items[$0] }) {
                let chain = model.catalog.ancestors(of: folder)
                if chain.count > 2 {
                    Menu("…") {
                        ForEach(chain.dropLast(2)) { parent in Button(parent.name) { followBreadcrumb(parent.id) } }
                    }.fixedSize()
                }
                ForEach(chain.suffix(2)) { parent in
                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                    Button(parent.name) { followBreadcrumb(parent.id) }.lineLimit(1)
                }
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                Text(folder.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
            }
        }
    }

    @ViewBuilder
    private var workspaceContent: some View {
        if let stage = model.stage {
            GeometryReader { geo in
                let minRail: CGFloat = 240
                let minStage: CGFloat = 420
                let canSplit = geo.size.width >= minRail + 1 + minStage
                let showRail = canSplit && !stageExpanded
                let maxRail = max(minRail, geo.size.width - 1 - minStage)
                let clampedRail = min(max(stageRailWidth, minRail), maxRail)

                HStack(spacing: 0) {
                    if showRail {
                        DriveCompactFileRail(
                            model: model,
                            items: model.visible,
                            onSelect: handleRailSelect,
                            onOpen: handleRailOpen,
                            onSpace: handleRailSpace,
                            contextActions: actions
                        )
                        .frame(width: clampedRail)
                        .frame(maxHeight: .infinity)

                        DriveSplitDivider(
                            railWidth: $stageRailWidth,
                            minRailWidth: minRail,
                            maxRailWidth: maxRail
                        )
                    }

                    stageView(stage)
                        .frame(minWidth: showRail ? minStage : 0, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            itemsArea
        }
    }

    @ViewBuilder
    private func stageView(_ stage: DriveWorkspaceStage) -> some View {
        switch stage {
        case .document(let draft):
            DriveDocumentStudio(
                model: model,
                draft: draft,
                isExpanded: $stageExpanded,
                onClose: requestCloseStage
            )
            .id(ObjectIdentifier(draft))
        case .quickPreview(let item):
            DriveQuickPreviewStage(
                model: model,
                item: item,
                isExpanded: $stageExpanded,
                onOpenFolder: { folder in
                    model.closeStage()
                    navigate(folder.id)
                },
                onClose: {
                    model.closeStage()
                }
            )
        }
    }

    private func requestCloseStage() {
        if model.stage?.isDirty == true {
            pendingStageAction = .close
        } else {
            model.closeStage()
        }
    }

    private func handleRailSelect(_ item: DriveItem) {
        if model.stage?.isDirty == true && model.stage?.itemID != item.id {
            pendingStageAction = .select(item)
            return
        }
        applyRailSelect(item)
    }

    private func handleRailOpen(_ item: DriveItem) {
        if model.stage?.isDirty == true && model.stage?.itemID != item.id {
            pendingStageAction = .open(item)
            return
        }
        applyRailOpen(item)
    }

    private func handleRailSpace(_ item: DriveItem) {
        if model.stage?.isDirty == true && model.stage?.itemID != item.id {
            pendingStageAction = .select(item)
            return
        }
        model.selection = [item.id]
        model.quickLook(item)
    }

    private func performStageAction(_ action: PendingStageAction?) {
        guard let action else { return }
        switch action {
        case .close:
            model.closeStage()
        case .select(let item):
            applyRailSelect(item)
        case .open(let item):
            applyRailOpen(item)
        }
    }

    private func applyRailSelect(_ item: DriveItem) {
        model.selection = [item.id]
        if case .quickPreview = model.stage {
            model.openInlinePreview(for: item)
        } else if case .document = model.stage {
            guard !item.isFolder else { return }
            if item.fileExtension == DriveArchive.fileExtension { return }
            if item.canEditText {
                model.edit(item)
            } else {
                model.openInlinePreview(for: item)
            }
        }
    }

    private func applyRailOpen(_ item: DriveItem) {
        if item.isFolder {
            model.closeStage()
            navigate(item.id)
        } else {
            open(item)
        }
    }

    func navigate(_ folder: UUID?, section: DriveSection = .files, selecting id: UUID? = nil) {
        guard var source = session.selectedSource else { return }
        // Both Enclosing Folder and Show in Folder replace the search table.
        // Release focus so the new row can receive subsequent arrow keys.
        if id != nil && section == .files && !grid && model.query.showsLocation { filesFocused = false }
        if model.account == nil { source = section.localSource }
        var path = BrowserPath(source: source)
        if model.readOnly { path.driveShareURI = session.path?.driveShareURI }
        path.driveFolder = folder
        path.driveSelection = id
        path.driveSection = section.rawValue
        if session.path == path {
            // An existing destination can still have a search or filter to clear.
            model.navigate(to: folder, section: section, selecting: id)
        } else {
            session.navigate(to: path)
        }
    }
}

struct DriveFolderPrompt: View {
    let model: DriveBrowser
    let location: String
    let open: (UUID?) -> Void
    @State private var path = ""
    @State private var missing = false
    @State private var submitted: String?
    @FocusState private var editing: Bool

    private var currentPath: String {
        guard let folder = model.query.folder.flatMap({ model.catalog.items[$0] }) else { return "/" }
        return "/" + (model.catalog.ancestors(of: folder) + [folder]).map(\.name).joined(separator: "/")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "folder.fill").font(.title).foregroundStyle(.cyan.gradient)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Go to Folder").font(.headline)
                    Text("\(location)  \(currentPath)")
                        .font(.callout).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(currentPath)
                }
            }
            TextField("Folder path", text: $path, prompt: Text("Folder/Subfolder"))
                .labelsHidden().focused($editing).controlSize(.large)
                .accessibilityLabel("Folder path")
                .disabled(submitted != nil)
                .onChange(of: path) { missing = false }
            if missing {
                Label("Folder not found. Check the path in this drive.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
            } else {
                Text("Start with / for the drive root, or use .. to go up one folder.")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { model.dialog = nil }.keyboardShortcut(.cancelAction)
                Button("Go") { submitted = path }
                    .keyboardShortcut(.defaultAction)
                    .disabled(path.isEmpty || submitted != nil)
            }
        }
        .padding(22)
        .frame(width: 460)
        .onAppear { editing = true }
        .task(id: submitted) {
            guard let submitted else { return }
            // A large catalog can contain 100,000 items. Resolve its snapshot
            // off the main actor, and ignore results after the sheet closes.
            let catalog = model.catalog
            let current = model.query.folder
            let result = await Task.detached(priority: .userInitiated) {
                Result { try catalog.resolveFolder(submitted, from: current) }
            }.value
            guard !Task.isCancelled, case .goToFolder = model.dialog else { return }
            if case .success(let folder) = result {
                open(folder)
            } else {
                self.submitted = nil
                missing = true
                editing = true
            }
        }
    }
}
