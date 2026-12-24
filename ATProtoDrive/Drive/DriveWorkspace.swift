import AppKit
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

struct DriveWorkspace: View {
    @Bindable var session: BrowserSession
    let refreshToken: Int
    @State var model: DriveBrowser
    @Environment(AccountStore.self) var accounts
    @Environment(DriveFinderController.self) private var finderController: DriveFinderController?
    @AppStorage("ATProtoDrive.showGrid") var grid = false
    @FocusState var searching: Bool
    @State var dropTarget = false
    @State var lastSelection: UUID?
    @State private var setupRecoveryCode: String?
    @State private var setupConfirmedSaved = false
    @State private var unlockCode = ""

    init(session: BrowserSession, refreshToken: Int, storage: any DriveStorage,
         library: DriveLibrary, queue: TransferQueue, account: AccountStore.Account? = nil, readOnly: Bool = false) {
        self.session = session
        self.refreshToken = refreshToken
        _model = State(initialValue: DriveBrowser(storage: storage, library: library, account: account,
                                                  queue: queue, readOnly: readOnly))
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
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                if model.loaded {
                    fileToolbar
                    Divider()
                    if let problem = model.problem { banner(problem, failed: true) { model.problem = nil } }
                    if model.rolledBack { repairBanner }
                    if let notice = model.notice { banner(notice, failed: false) { model.notice = nil } }
                    if let note = model.droppedNote { banner(note, failed: true) { Task { await model.dismissDropped() } } }
                    if let note = model.newerItemsNote { banner(note, failed: true, dismiss: nil) }
                    itemsArea
                    Divider()
                    statusBar
                } else if model.vaultLocked {
                    unlockView
                } else if model.setupRequired {
                    setup
                } else if model.rolledBack {
                    DriveRepairView(model: model).frame(maxHeight: .infinity)
                } else if let error = model.problem {
                    ContentUnavailableView {
                        Label("Drive unavailable", systemImage: "icloud.slash")
                    } description: {
                        Text(error)
                    } actions: {
                        Button("Try Again") { Task { await model.load() } }
                    }
                } else {
                    ProgressView(model.waitingLabel ?? "Opening \(location)…").frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
            if session.isInspectorPresented, model.loaded {
                Divider()
                DriveInspector(model: model, title: location)
                    .frame(width: 264)
            }
        }
        .navigationTitle(location)
        .navigationSubtitle(model.account?.handle ?? (model.library.isSample ? "Temporary library" : "Local files"))
        .focusedSceneValue(\.browserFocusSearchAction, session.driveFindAction)
        .onChange(of: session.driveFindToken) { searching = true }
        .quickLookPreview($model.preview)
        .onChange(of: model.preview) { old, new in
            if old != nil && new == nil { model.clearPreview() }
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
            }
            await model.load()
        }
        .onChange(of: session.path, initial: true) { _, path in
            guard let path, path.source.isDrive, path.source == session.selectedSource else { return }
            model.navigate(to: path.driveFolder, section: currentSection, selecting: path.driveSelection)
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
        .confirmsDeletion(model, active: model.dialog == nil)
        .sheet(item: $model.dialog) { dialog in
            if case .usage(let usage) = dialog {
                DriveUsageSheet(catalog: model.catalog, location: model.readOnly ? "Shared copy" : location, usage: usage, model: model) { item in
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
            Label("Set up My Drive", systemImage: "lock.icloud")
        } description: {
            VStack(spacing: 12) {
                Text("Create a personal Space for \(model.account?.handle ?? "your account"). Only this account can open it through Drive.")
                Text("Files, folder names and versions are encrypted on this Mac before they are uploaded. You need a recovery code to open your drive on another device. If you lose the code and this Mac, nobody can recover your files.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if let setupRecoveryCode {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(setupRecoveryCode)
                            .font(.body.monospaced())
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
                            .textSelection(.enabled)
                        HStack {
                            Button("Copy Code", systemImage: "doc.on.doc") {
                                _ = PasteboardHelper.copyString(setupRecoveryCode)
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
            if let label = model.busyLabel {
                ProgressView(label).controlSize(.small)
            } else {
                if let setupRecoveryCode {
                    Button("Create My Drive") { model.createPersonal(recoveryCode: setupRecoveryCode) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!setupConfirmedSaved)
                } else {
                    Button("Create My Drive…") {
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
            }
        }
        .onDisappear { setupRecoveryCode = nil }
    }

    private func banner(_ message: String, failed: Bool, dismiss: (() -> Void)?) -> some View {
        HStack {
            Image(systemName: failed ? "exclamationmark.circle" : "checkmark.circle.fill")
                .foregroundStyle(failed ? Color.orange : Color.green)
            Text(message).textSelection(.enabled).lineLimit(3)
            Spacer()
            if let dismiss {
                Button("Dismiss", systemImage: "xmark", action: dismiss)
                    .labelStyle(.iconOnly).buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(.quaternary.opacity(0.5))
    }

    private var repairBanner: some View {
        HStack {
            Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
            Text("Your server has an older copy of this drive. "
                + (model.offlineStatus == nil ? "Changes can't be saved until it is repaired." : "Syncing is paused. Your offline copy hasn't changed."))
                .lineLimit(3)
            Spacer()
            Button("Repair…") { model.dialog = .repair }.disabled(model.busy != nil)
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(.quaternary.opacity(0.5))
    }

    private var fileToolbar: some View {
        @Bindable var model = model
        return VStack(spacing: 12) {
            HStack(spacing: 10) {
                if !model.readOnly {
                    Menu {
                        Button("New Folder…", systemImage: "folder.badge.plus") { model.dialog = .newFolder }
                            .keyboardShortcut("n", modifiers: [.command, .shift])
                        Button("Text Document…", systemImage: "doc.badge.plus") { model.dialog = .document(nil, "") }
                    } label: {
                        Label("New", systemImage: "plus")
                    }
                    .menuStyle(.button).buttonStyle(.borderedProminent)
                    .fixedSize().disabled(!model.canAdd)
                    Menu {
                        Button(model.account == nil ? "Import Copies…" : "Upload Copies…", systemImage: "arrow.up.doc") { chooseFiles() }
                            .keyboardShortcut("u", modifiers: .command)
                        Button("Update from Finder…", systemImage: "arrow.triangle.2.circlepath") { chooseFiles(compare: true) }
                            .keyboardShortcut("u", modifiers: [.command, .option])
                    } label: {
                        Label(model.account == nil ? "Import" : "Upload", systemImage: "arrow.up.doc")
                    } primaryAction: {
                        chooseFiles()
                    }
                    .menuStyle(.button).fixedSize().disabled(!model.canAdd)
                    .help("Choose files or folders (⌘U). Use the arrow to compare changes with Finder (⌥⌘U).")
                }
                Menu {
                    Button("Back Up Selection…", systemImage: "lock.doc") { model.backUpSelection(model.selection) }
                        .disabled(model.selection.isEmpty || model.query.section == .trash)
                    Button("Create Encrypted Backup…", systemImage: "lock.shield") { model.dialog = .backup }
                    Button("Verify or Restore…", systemImage: "arrow.counterclockwise") { model.dialog = .recover }
                } label: {
                    Label("Backups", systemImage: "lock.shield")
                }
                .menuStyle(.button).fixedSize()
                .disabled(model.busy != nil)
                Spacer(minLength: 0)
                if model.account != nil, !model.readOnly {
                    Picker("Show", selection: Binding(get: { model.query.section }, set: { navigate(nil, section: $0) })) {
                        ForEach(DriveSection.allCases) { section in
                            Label(section.rawValue, systemImage: section.icon).tag(section)
                        }
                    }
                    .labelsHidden().frame(width: 108)
                }
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(model.query.section == .files ? "Search all files" : "Search \(model.query.section.rawValue)", text: $model.query.search)
                        .textFieldStyle(.plain).focused($searching)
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
            HStack(spacing: 8) {
                breadcrumbs
                Spacer(minLength: 4)
                if !model.selection.isEmpty {
                    Button("Save to Finder", systemImage: "square.and.arrow.down") { saveToFinder() }
                        .labelStyle(.iconOnly).disabled(model.query.section == .trash)
                        .help("Save selected items to Finder")
                    Menu { actions(model.selection) } label: { Image(systemName: "ellipsis.circle") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .accessibilityLabel("Selection actions")
                }
                if model.query.section == .trash, model.canDelete {
                    Button("Empty Trash…", systemImage: "trash") { model.deletion = .trash(model.trashCount) }
                        .disabled(model.trashCount == 0 || model.busy != nil)
                }
                Menu {
                    Picker("Type", selection: $model.query.filter) {
                        ForEach(DriveFilter.allCases) { Text($0.rawValue).tag($0) }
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
                    Label(model.query.filter == .all ? "Sort & Filter" : model.query.filter.rawValue,
                          systemImage: model.query.filter == .all ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                }
                .menuStyle(.borderlessButton).fixedSize()
                Picker("Layout", selection: $grid) {
                    Image(systemName: "list.bullet").tag(false).accessibilityLabel("List")
                    Image(systemName: "square.grid.2x2").tag(true).accessibilityLabel("Grid")
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 68)
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
    }

    private var breadcrumbs: some View {
        HStack(spacing: 6) {
            Button(model.readOnly ? "Shared copy" : location) { navigate(nil) }
                .lineLimit(1).font(.headline)
            if !model.query.term.isEmpty {
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                Text("Search results").lineLimit(1)
            } else if model.query.section != .files {
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                Text(model.query.section.rawValue).fontWeight(.medium)
            } else if let folder = model.query.folder.flatMap({ model.catalog.items[$0] }) {
                let chain = model.catalog.ancestors(of: folder)
                if chain.count > 2 {
                    Menu("…") {
                        ForEach(chain.dropLast(2)) { parent in Button(parent.name) { navigate(parent.id) } }
                    }.fixedSize()
                }
                ForEach(chain.suffix(2)) { parent in
                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                    Button(parent.name) { navigate(parent.id) }.lineLimit(1)
                }
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                Text(folder.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
            }
        }
    }

    func navigate(_ folder: UUID?, section: DriveSection = .files, selecting id: UUID? = nil) {
        guard var source = session.selectedSource else { return }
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
