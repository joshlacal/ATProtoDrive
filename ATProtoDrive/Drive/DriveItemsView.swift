import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DriveDrag: Codable, Transferable {
    let windowID: UUID
    let ids: Set<UUID>

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "blue.catbird.atprotodrive.move"))
    }
}

extension Color {
    static let driveAccentBlue = Color(red: 10.0 / 255.0, green: 132.0 / 255.0, blue: 1.0)
    static let driveStarGold = Color(red: 1.0, green: 214.0 / 255.0, blue: 10.0 / 255.0)
}

enum DriveMarqueeSelection {
    static func rect(from start: CGPoint, to current: CGPoint) -> CGRect {
        CGRect(
            x: min(start.x, current.x),
            y: min(start.y, current.y),
            width: abs(current.x - start.x),
            height: abs(current.y - start.y)
        )
    }

    static func updatedSelection(
        initial: Set<UUID>,
        intersecting: Set<UUID>,
        command: Bool,
        shift: Bool
    ) -> Set<UUID> {
        if command {
            return initial.symmetricDifference(intersecting)
        }
        if shift {
            return initial.union(intersecting)
        }
        return intersecting
    }
}

struct DriveInlineNameField: View {
    let model: DriveBrowser
    let item: DriveItem
    var font: Font = .body
    var alignment: TextAlignment = .leading
    @State private var draft: String
    @State private var didFinish = false
    @FocusState private var isFocused: Bool

    init(model: DriveBrowser, item: DriveItem, font: Font = .body, alignment: TextAlignment = .leading) {
        self.model = model
        self.item = item
        self.font = font
        self.alignment = alignment
        _draft = State(initialValue: item.name)
    }

    var body: some View {
        TextField("Name", text: $draft)
            .textFieldStyle(.plain)
            .font(font)
            .multilineTextAlignment(alignment)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 4))
            .overlay(
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(Color.driveAccentBlue, lineWidth: 1.5)
            )
            .focused($isFocused)
            .onAppear {
                draft = item.name
                didFinish = false
                isFocused = true
            }
            .onSubmit {
                commit()
            }
            .onExitCommand {
                cancel()
            }
            .onChange(of: isFocused) { oldValue, newValue in
                if oldValue && !newValue && !didFinish {
                    commit()
                }
            }
            .accessibilityLabel("Rename \(item.name)")
    }

    private func commit() {
        guard !didFinish else { return }
        if model.commitInlineRename(for: item, proposedName: draft) {
            didFinish = true
        } else {
            isFocused = true
        }
    }

    private func cancel() {
        didFinish = true
        model.cancelInlineRename()
    }
}

struct DriveStarButton: View {
    let starred: Bool
    let interactive: Bool
    let isContainerHovered: Bool
    var font: Font = .caption
    let action: () -> Void
    @State private var isButtonHovered = false

    var body: some View {
        if interactive {
            let showOutline = !starred && (isContainerHovered || isButtonHovered)
            Button(action: action) {
                Image(systemName: starred ? "star.fill" : "star")
                    .font(font)
                    .foregroundStyle(starred ? Color.driveStarGold : Color.secondary.opacity(isButtonHovered ? 0.9 : 0.55))
                    .opacity(starred || showOutline ? 1 : 0)
                    .frame(width: 20, height: 20)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .onHover { isButtonHovered = $0 }
            .help(starred ? "Remove from Starred" : "Add to Starred")
            .accessibilityLabel(starred ? "Remove from Starred" : "Add to Starred")
        } else if starred {
            Image(systemName: "star.fill")
                .font(font)
                .foregroundStyle(Color.driveStarGold)
                .accessibilityLabel("Starred")
        }
    }
}

extension DriveItem {
    /// Used only when the full system description cannot fit in the table.
    var compactKindLabel: String {
        if isFolder { return typeLabel }
        let suffix = fileExtension
        guard (1...8).contains(suffix.utf8.count),
              suffix.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return "File" }
        return suffix.uppercased()
    }

    var displaySize: String { current.map { ByteCountFormatter.string(fromByteCount: $0.size, countStyle: .file) } ?? "—" }

    // File-style formatting already switches to compact KB at 1,000 bytes.
    // Below that threshold use the locale’s narrow byte unit when needed.
    func compactSizeLabel(locale: Locale = .current) -> String {
        guard let size = current?.size, size < 1_000 else { return displaySize }
        return Measurement(value: Double(size), unit: UnitInformationStorage.bytes)
            .formatted(.measurement(width: .narrow, usage: .asProvided).locale(locale))
    }

    var canEditText: Bool {
        !isFolder && (current?.size ?? 0) <= 4 * 1024 * 1024 &&
            (contentType.conforms(to: .plainText) || ["md", "txt", "csv", "json", "log", "yaml", "toml"].contains(fileExtension))
    }
}

struct DriveIcon: View {
    let item: DriveItem
    var size: CGFloat = 24

    var body: some View {
        Group {
            if item.isFolder {
                Image(systemName: "folder.fill")
                    .resizable().scaledToFit()
                    .foregroundStyle(.cyan.gradient)
            } else if item.fileExtension == DriveArchive.fileExtension {
                Image(systemName: "lock.doc.fill")
                    .resizable().scaledToFit().foregroundStyle(.indigo.gradient)
            } else {
                Image(nsImage: NSWorkspace.shared.icon(for: item.contentType))
                    .resizable().scaledToFit()
            }
        }
        .frame(width: size, height: size)
        .accessibilityLabel(item.typeLabel)
    }
}

enum DriveGridRange {
    static func anchor(_ previous: UUID?, selected: Set<UUID>, in items: [DriveItem]) -> UUID? {
        if let previous, selected.contains(previous) { return previous }
        guard !selected.isEmpty else { return nil }
        return items.first(where: { selected.contains($0.id) })?.id
    }

    static func ids(from anchor: UUID, through end: UUID, in items: [DriveItem]) -> Set<UUID>? {
        guard let start = items.firstIndex(where: { $0.id == anchor }),
              let finish = items.firstIndex(where: { $0.id == end }) else { return nil }
        return Set(items[min(start, finish)...max(start, finish)].map(\.id))
    }
}

extension DriveBrowser {
    private var acceptsFileCommands: Bool {
        loaded && busy == nil && dialog == nil && comparison == nil && preview == nil && inlineRename == nil
    }

    fileprivate var itemToOpen: DriveItem? {
        guard acceptsFileCommands, query.section != .trash, let selected,
              visible.contains(where: { $0.id == selected.id }) else { return nil }
        return selected
    }

    func selectFirstSearchResult() -> UUID? {
        guard acceptsFileCommands, !query.term.isEmpty, let item = visible.first else { return nil }
        selection = [item.id]
        return item.id
    }
}

/// Recheck the window and selection when the menu action actually runs.
@MainActor
struct DriveOpenAction {
    let perform: @MainActor () -> Void

    init?(model: DriveBrowser, session: BrowserSession, open: @escaping @MainActor (DriveItem) -> Void) {
        guard !session.isLocationPickerPresented, let item = model.itemToOpen else { return nil }
        let path = session.path
        perform = {
            guard !session.isLocationPickerPresented, session.path == path, model.itemToOpen == item else { return }
            open(item)
        }
    }
}

private struct DriveTableLayout: Hashable {
    let section: DriveSection
    let showsLocation: Bool
}

extension DriveWorkspace {
    private var revealID: UUID? {
        guard let id = session.path?.driveSelection, model.selection.contains(id) else { return nil }
        return id
    }

    private var revealWindow: NSWindow? {
        guard !searching, model.dialog == nil, model.preview == nil, !session.isLocationPickerPresented,
              NSApp.isActive, !NSWorkspace.shared.isVoiceOverEnabled,
              let window = NSApp.keyWindow, window.isMainWindow, window.attachedSheet == nil,
              !(window.firstResponder is NSTextView) else { return nil }
        return window
    }

    var itemsArea: some View {
        let items = model.visible
        let openSelection = searching ? nil : DriveOpenAction(model: model, session: session, open: open)
        return Group {
            if items.isEmpty { emptyView }
            else if grid { tiles(items) }
            else {
                ScrollViewReader { scroll in
                    table(items)
                        .onChange(of: revealID, initial: true) { _, id in
                            if let id { scroll.scrollTo(id) }
                        }
                        .onChange(of: filesFocused) { scrollToSearchResult(scroll) }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(.rect)
        .overlay {
            if dropTarget && model.canAdd {
                RoundedRectangle(cornerRadius: 12)
                    .fill(.tint.opacity(0.09))
                    .strokeBorder(.tint, style: StrokeStyle(lineWidth: 2, dash: [8]))
                    .padding(8).allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard model.canAdd, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
            model.importFiles(urls)
            return true
        } isTargeted: { dropTarget = $0 }
        .focusedValue(\.driveOpen, openSelection)
        .onDeleteCommand {
            guard !searching, model.inlineRename == nil, !model.readOnly, !model.selection.isEmpty else { return }
            guard model.query.section != .trash else {
                if model.canDelete, model.busy == nil { model.deletion = .items(model.selection) }
                return
            }
            model.trashOrRestore()
        }
        .onKeyPress(.space) {
            guard !searching, model.inlineRename == nil, let item = model.selected, !item.isFolder, model.query.section != .trash else { return .ignored }
            return model.quickLook(item) ? .handled : .ignored
        }
        .onKeyPress(.return) {
            guard !searching, model.inlineRename == nil else { return .ignored }
            if let selected = model.selected, model.canInlineRename(selected) {
                model.beginInlineRename(selected, surface: .canvas)
                return .handled
            }
            guard let openSelection else { return .ignored }
            openSelection.perform()
            return .handled
        }
    }

    private func scrollToSearchResult(_ scroll: ScrollViewProxy) {
        if filesFocused, !model.query.term.isEmpty, let item = model.selected {
            scroll.scrollTo(item.id)
        }
    }

    private func table(_ items: [DriveItem]) -> some View {
        @Bindable var model = model
        return Table(items, selection: $model.selection, sortOrder: $model.query.sortOrder) {
            TableColumn("Name", sortUsing: DriveOrder(field: .name)) { item in
                DriveTableNameCell(
                    model: model,
                    item: item,
                    locationPath: model.query.showsLocation ? path(for: item) : nil
                )
            }.width(min: 145, ideal: 210)
            TableColumn("Kind", sortUsing: DriveOrder(field: .kind)) { item in
                let label = item.typeLabel
                ViewThatFits(in: .horizontal) {
                    Text(verbatim: label).fixedSize()
                    Text(verbatim: item.compactKindLabel)
                }
                .foregroundStyle(.secondary).lineLimit(1)
                .help(label)
                .accessibilityLabel(Text(verbatim: label))
            }.width(min: 70, ideal: 100, max: 220)
            TableColumn(model.query.section == .trash ? "Date deleted" : "Date modified", sortUsing: DriveOrder(field: .date)) { item in
                let date = item.trashedAt ?? item.modified
                ViewThatFits(in: .horizontal) {
                    Text(date, format: .dateTime.month(.abbreviated).day().year().hour().minute())
                    Text(date, format: .dateTime.month(.abbreviated).day().year())
                    Text(date, format: .dateTime.month(.twoDigits).day(.twoDigits).year(.twoDigits))
                }
                .lineLimit(1).foregroundStyle(.secondary)
                .help(date.formatted(date: .complete, time: .standard))
            }.width(min: 100, ideal: 135, max: 220)
            TableColumn("Size", sortUsing: DriveOrder(field: .size)) { item in
                let label = item.displaySize
                ViewThatFits(in: .horizontal) {
                    Text(verbatim: label).fixedSize()
                    Text(verbatim: item.compactSizeLabel()).minimumScaleFactor(0.85)
                }
                .monospacedDigit().lineLimit(1).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .help(label)
                .accessibilityLabel(Text(verbatim: label))
            }.width(min: 60, ideal: 84, max: 124)
        }
        // Search adds a second line to file rows. Don't reuse AppKit's measured
        // rows across that transition, or recreate the table for every keystroke.
        .focused($filesFocused)
        .task(id: revealID) {
            // Removing the notice and swapping the search table can take
            // multiple AppKit layout passes. Never reclaim a new responder.
            guard let id = revealID, let window = revealWindow else { return }
            let previous = window.firstResponder
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled, revealID == id, revealWindow === window,
                  window.firstResponder === previous || window.firstResponder === window else { return }
            filesFocused = true
        }
        .id(DriveTableLayout(section: model.query.section, showsLocation: model.query.showsLocation))
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .contextMenu(forSelectionType: UUID.self) { selected in
            if selected.isEmpty { addActions } else { actions(selected) }
        } primaryAction: { selected in
            if selected.count == 1, let id = selected.first, let item = model.catalog.items[id] { open(item) }
        }
    }

    private func tiles(_ items: [DriveItem]) -> some View {
        DriveGridCanvasView(
            model: model,
            items: items,
            searching: searching,
            filesFocused: $filesFocused,
            revealID: revealID,
            hasRevealWindow: { revealWindow != nil },
            lastSelection: $lastSelection,
            selectionAnchor: $selectionAnchor,
            open: open,
            pathForItem: path(for:),
            selectItem: select,
            scrollToSearchResult: scrollToSearchResult,
            contextActions: actions
        )
    }

    private func select(_ item: DriveItem, in items: [DriveItem], extending: Bool, toggling: Bool = false) {
        if toggling {
            if model.selection.insert(item.id).inserted {
                selectionAnchor = item.id
            } else {
                model.selection.remove(item.id)
                selectionAnchor = DriveGridRange.anchor(selectionAnchor, selected: model.selection, in: items)
            }
            lastSelection = selectionAnchor
            return
        }
        if extending, let anchor = DriveGridRange.anchor(selectionAnchor, selected: model.selection, in: items),
           let range = DriveGridRange.ids(from: anchor, through: item.id, in: items) {
            model.selection = range
            selectionAnchor = anchor
        } else {
            model.selection = [item.id]
            selectionAnchor = item.id
        }
        lastSelection = item.id
    }

    private func path(for item: DriveItem) -> String {
        let parent = model.catalog.ancestors(of: item).map(\.name).joined(separator: "  ›  ")
        let root = model.teamDrive?.displayTitle ?? (model.readOnly ? "Shared copy" : model.account == nil ? "On My Mac" : "My Drive")
        return parent.isEmpty ? root : parent
    }

    private var emptyView: some View {
        let filtered = !model.query.term.isEmpty || model.query.hasFilters
        let section = model.query.section
        let title: String = switch section {
        case .files where model.readOnly: "This shared folder is empty"
        case .files: model.query.folder == nil ? "Bring your files together" : "This folder is empty"
        case .starred: "No starred files"
        case .recent: "No recent files"
        case .trash: "Trash is empty"
        }
        let hint: String = switch section {
        case .files where model.readOnly: "Shared copies include only the files selected by the sender."
        case .files where model.teamDrive != nil:
            "Drop files and folders here to upload them to this Labyrinth-encrypted Team Shared Drive."
        case .files: model.account == nil
            ? "Drop files and folders here, or choose them in Finder. They stay on this Mac."
            : "Drop files and folders here to upload them to your personal Space."
        case .starred: "Choose Add to Starred from a file or folder’s shortcut menu."
        case .recent: "Files you add or change will appear here."
        case .trash: "Items you move here can be restored to their original folders."
        }
        return ContentUnavailableView {
            Label(filtered ? "No matching items" : title, systemImage: filtered ? "magnifyingglass" : section.icon)
        } description: {
            Text(filtered ? "Try another name or broaden your search." : hint)
        } actions: {
            if filtered {
                if model.query.scopedFolder != nil {
                    Button("Search All Files") { model.query.searchInFolder = false }.buttonStyle(.borderedProminent)
                }
                if model.query.hasFilters {
                    Button("Clear Filters") { model.query.clearFilters() }
                } else {
                    Button("Clear Search") { model.query.search = "" }
                }
            } else if model.canAdd {
                HStack {
                    Button(model.account == nil ? "Choose Files…" : "Upload Files…") { chooseFiles() }.buttonStyle(.borderedProminent)
                    Button("New Folder…") { model.dialog = .newFolder }
                    if model.account == nil && model.query.folder == nil {
                        Button("Restore Backup…") { model.dialog = .recover }
                    }
                }
            }
        }
    }

    var statusBar: some View {
        let visible = model.visible
        return HStack(spacing: 8) {
            if let busy = model.busy {
                if let job = model.progress, let total = job.totalBytes, total > 0 {
                    ProgressView(value: Double(job.bytesCompleted), total: Double(total)).frame(width: 100)
                    Text(ByteCountFormatter.string(fromByteCount: job.bytesCompleted, countStyle: .file))
                } else { ProgressView().controlSize(.small) }
                Text(model.waitingLabel ?? busy + "…")
                Button("Cancel") { model.cancel() }.buttonStyle(.link)
            } else {
                if !compactControls || model.selection.isEmpty {
                    Text("\(visible.count) \(visible.count == 1 ? "item" : "items")").monospacedDigit()
                }
                if !model.selection.isEmpty {
                    Text("\(compactControls ? "" : "·  ")\(model.selection.count) selected").monospacedDigit()
                }
                Spacer()
                if model.account != nil && !model.readOnly {
                    Button {
                        model.dialog = .encryption
                    } label: {
                        if model.isEncrypted {
                            Label("Encrypted", systemImage: "lock.shield.fill")
                                .foregroundStyle(.green)
                        } else {
                            Label("Encrypt…", systemImage: "lock.open")
                        }
                    }
                    .buttonStyle(.link)
                    .help(model.isEncrypted ? "Labyrinth end-to-end encryption is active for My Drive" : "Encrypt My Drive end-to-end with Labyrinth")
                    Divider().frame(height: 14)
                    if model.offlineConflict {
                        Button {
                            model.openOfflineConflicts()
                        } label: {
                            let count = model.offlineConflicts.count
                            Label(count > 0 ? "Resolve \(count) \(count == 1 ? "Conflict" : "Conflicts")…" : "Resolve Changes…",
                                  systemImage: "exclamationmark.icloud")
                                .foregroundStyle(.orange)
                        }
                        .buttonStyle(.link)
                    } else if let status = model.offlineStatus {
                        Button(status.pending ? "Changes pending" : "Available offline", systemImage: status.pending ? "icloud.and.arrow.up" : "checkmark.icloud") {
                            model.dialog = .offline
                        }
                        .help("Last synced " + status.lastSync.formatted())
                        .buttonStyle(.link)
                        Button("Sync Now", systemImage: "arrow.triangle.2.circlepath") { model.sync() }
                            .labelStyle(.iconOnly).buttonStyle(.borderless).help("Sync My Drive")
                    } else {
                        Button("Keep Offline…", systemImage: "icloud.and.arrow.down") { model.dialog = .offline }
                            .buttonStyle(.link)
                    }
                    Divider().frame(height: 14)
                }
                if !model.readOnly && !(model.account == nil && model.library.isSample) {
                    finderStatusControl
                    Divider().frame(height: 14)
                }
                Button {
                    if model.isShowingStorageLens {
                        model.closeStorageLens()
                    } else {
                        model.showUsage()
                    }
                } label: {
                    Label("Storage", systemImage: model.account == nil ? "internaldrive" : "icloud")
                        .foregroundStyle(model.isShowingStorageLens ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.link)
                .accessibilityAddTraits(model.isShowingStorageLens ? [.isSelected] : [])
                .help(model.isShowingStorageLens
                      ? "Close Storage Lens and return to files"
                      : "Inspect current files, previous versions, and Trash in the Storage Lens")
            }
        }
        .font(.callout).foregroundStyle(.secondary)
        .labelStyle(DriveStatusLabelStyle(compact: compactControls && model.account != nil))
        .padding(.horizontal, 18).frame(height: 34)
    }

    @ViewBuilder
    private var finderStatusControl: some View {
        DriveFinderStatusButton(model: model)
    }

    @ViewBuilder
    var finderApprovalStrip: some View {
        if !model.readOnly && !(model.account == nil && model.library.isSample) && !dismissedFinderApprovalStrip {
            DriveFinderApprovalStrip(
                model: model,
                onboardingMountAttempted: onboardingFinderMountAttempted,
                dismiss: {
                    dismissedFinderApprovalStrip = true
                    onboardingFinderMountAttempted = false
                }
            )
        }
    }
}

private struct DriveDropTargetModifier: ViewModifier {
    let model: DriveBrowser
    let item: DriveItem
    let cornerRadius: CGFloat
    @State private var isInternalTargeted = false
    @State private var isURLTargeted = false

    private var canDrop: Bool {
        !model.readOnly && model.query.section != .trash
    }

    private var isFolderDropHighlighted: Bool {
        canDrop && item.isFolder && (isInternalTargeted || isURLTargeted)
    }

    func body(content: Content) -> some View {
        if !canDrop {
            content
        } else {
            content
                .overlay {
                    if isFolderDropHighlighted {
                        RoundedRectangle(cornerRadius: cornerRadius)
                            .fill(Color.driveAccentBlue.opacity(0.12))
                            .overlay(
                                RoundedRectangle(cornerRadius: cornerRadius)
                                    .strokeBorder(Color.driveAccentBlue, lineWidth: 2)
                            )
                            .allowsHitTesting(false)
                    }
                }
                .dropDestination(for: URL.self) { urls, _ in
                    guard model.canAdd, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
                    model.importFiles(urls, into: item.isFolder ? item.id : nil)
                    return true
                } isTargeted: { targeted in
                    isURLTargeted = targeted && item.isFolder && model.canAdd
                }
                .draggable(DriveDrag(windowID: model.windowID, ids: model.selection.contains(item.id) ? model.selection : [item.id]))
                .dropDestination(for: DriveDrag.self) { payloads, _ in
                    guard item.isFolder, let payload = payloads.first, payload.windowID == model.windowID,
                          !payload.ids.contains(item.id) else { return false }
                    model.moveItems(payload.ids, into: item.id)
                    return true
                } isTargeted: { targeted in
                    isInternalTargeted = targeted && item.isFolder
                }
        }
    }
}

private struct DriveTableNameCell: View {
    let model: DriveBrowser
    let item: DriveItem
    let locationPath: String?
    @State private var isHovered = false

    private var isRenaming: Bool {
        model.inlineRename == DriveInlineRename(itemID: item.id, surface: .canvas)
    }

    private var isSingleSelected: Bool {
        model.selection == [item.id]
    }

    private var canMutate: Bool {
        !model.readOnly && model.query.section != .trash
    }

    var body: some View {
        HStack(spacing: 9) {
            DriveIcon(item: item, size: 26)
            VStack(alignment: .leading, spacing: 1) {
                if isRenaming {
                    DriveInlineNameField(model: model, item: item)
                } else if isSingleSelected && model.canInlineRename(item) {
                    Text(item.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .onTapGesture {
                            model.beginInlineRename(item, surface: .canvas)
                        }
                } else {
                    Text(item.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if let locationPath {
                    Text(locationPath)
                        .lineLimit(1)
                        .truncationMode(.head)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            DriveStarButton(
                starred: item.starred,
                interactive: canMutate,
                isContainerHovered: isHovered,
                font: .caption
            ) {
                model.toggleStar(for: item)
            }
        }
        .padding(.horizontal, 4)
        .contentShape(.rect)
        .frame(minHeight: 38)
        .onHover { isHovered = $0 }
        .modifier(DriveDropTargetModifier(model: model, item: item, cornerRadius: 8))
    }
}

private struct DriveGridTileView<ContextMenuContent: View>: View {
    let model: DriveBrowser
    let item: DriveItem
    let selected: Bool
    let isSingleSelected: Bool
    let locationPath: String?
    let onOpen: () -> Void
    let onSelect: () -> Void
    @ViewBuilder let contextMenuContent: () -> ContextMenuContent
    @State private var isHovered = false

    private var isRenaming: Bool {
        model.inlineRename == DriveInlineRename(itemID: item.id, surface: .canvas)
    }

    private var canMutate: Bool {
        !model.readOnly && model.query.section != .trash
    }

    var body: some View {
        VStack(spacing: 7) {
            ZStack(alignment: .topTrailing) {
                DriveThumbnail(model: model, item: item, size: 62)
                    .frame(maxWidth: .infinity)
                    .frame(height: 80)
                DriveStarButton(
                    starred: item.starred,
                    interactive: canMutate,
                    isContainerHovered: isHovered,
                    font: .callout
                ) {
                    model.toggleStar(for: item)
                }
            }
            if isRenaming {
                DriveInlineNameField(model: model, item: item, font: .body.weight(.medium), alignment: .center)
            } else if isSingleSelected && model.canInlineRename(item) {
                Text(item.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .fontWeight(.medium)
                    .onTapGesture {
                        model.beginInlineRename(item, surface: .canvas)
                    }
            } else {
                Text(item.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .fontWeight(.medium)
            }
            Text(locationPath ?? (item.isFolder ? "Folder" : item.displaySize))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.head)
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity)
        .padding(12)
        .background(selected ? Color.driveAccentBlue.opacity(0.14) : Color.secondary.opacity(0.06), in: .rect(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(selected ? Color.driveAccentBlue : Color.clear))
        .contentShape(.rect)
        .onHover { isHovered = $0 }
        .onTapGesture(count: 2) {
            guard !isRenaming else { return }
            onOpen()
        }
        .onTapGesture {
            guard !isRenaming else { return }
            onSelect()
        }
        .help(locationPath.map { "\($0)  ›  \(item.name)" } ?? item.name)
        .contextMenu { contextMenuContent() }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
        .accessibilityAction { onOpen() }
        .modifier(DriveDropTargetModifier(model: model, item: item, cornerRadius: 12))
    }
}

private struct DriveGridCanvasView<ContextMenuContent: View>: View {
    let model: DriveBrowser
    let items: [DriveItem]
    let searching: Bool
    let filesFocused: FocusState<Bool>.Binding
    let revealID: UUID?
    let hasRevealWindow: () -> Bool
    @Binding var lastSelection: UUID?
    @Binding var selectionAnchor: UUID?
    let open: (DriveItem) -> Void
    let pathForItem: (DriveItem) -> String
    let selectItem: (DriveItem, [DriveItem], Bool, Bool) -> Void
    let scrollToSearchResult: (ScrollViewProxy) -> Void
    @ViewBuilder let contextActions: (Set<UUID>) -> ContextMenuContent

    @State private var tileFrames: [UUID: CGRect] = [:]
    @State private var marqueeStart: CGPoint?
    @State private var marqueeCurrent: CGPoint?
    @State private var marqueeInitialSelection: Set<UUID> = []

    private var marqueeRect: CGRect? {
        guard let start = marqueeStart, let current = marqueeCurrent else { return nil }
        return DriveMarqueeSelection.rect(from: start, to: current)
    }

    var body: some View {
        GeometryReader { bounds in
            let columns = max(1, Int((bounds.size.width - 20) / 158))
            let sizing = GridItem(.flexible(minimum: 72, maximum: 226), spacing: 12)
            ScrollViewReader { scroll in
                ScrollView {
                    ZStack(alignment: .topLeading) {
                        Color.clear
                            .frame(minWidth: bounds.size.width, minHeight: bounds.size.height)
                            .contentShape(.rect)
                            .onTapGesture {
                                if model.inlineRename != nil {
                                    model.cancelInlineRename()
                                }
                                let modifiers = NSEvent.modifierFlags
                                if !modifiers.contains(.command) && !modifiers.contains(.shift) {
                                    model.selection = []
                                    lastSelection = nil
                                    selectionAnchor = nil
                                }
                            }

                        LazyVGrid(columns: Array(repeating: sizing, count: columns), spacing: 12) {
                            ForEach(items) { item in
                                let selected = model.selection.contains(item.id)
                                let isSingleSelected = model.selection == [item.id]
                                DriveGridTileView(
                                    model: model,
                                    item: item,
                                    selected: selected,
                                    isSingleSelected: isSingleSelected,
                                    locationPath: model.query.showsLocation ? pathForItem(item) : nil,
                                    onOpen: { open(item) },
                                    onSelect: {
                                        let modifiers = NSEvent.modifierFlags
                                        selectItem(item, items, modifiers.contains(.shift), modifiers.contains(.command))
                                    },
                                    contextMenuContent: {
                                        contextActions(selected ? model.selection : [item.id])
                                    }
                                )
                                .onGeometryChange(for: CGRect.self) { proxy in
                                    proxy.frame(in: .named("driveGridCanvas"))
                                } action: { frame in
                                    tileFrames[item.id] = frame
                                }
                                .id(item.id)
                            }
                        }
                        .padding(16)

                        if let rect = marqueeRect {
                            Rectangle()
                                .fill(Color.driveAccentBlue.opacity(0.16))
                                .overlay(
                                    Rectangle()
                                        .strokeBorder(Color.driveAccentBlue, lineWidth: 1)
                                )
                                .frame(width: rect.width, height: rect.height)
                                .offset(x: rect.minX, y: rect.minY)
                                .allowsHitTesting(false)
                        }
                    }
                    .coordinateSpace(name: "driveGridCanvas")
                    .gesture(
                        DragGesture(minimumDistance: 4, coordinateSpace: .named("driveGridCanvas"))
                            .onChanged { value in
                                guard model.inlineRename == nil else { return }
                                if marqueeStart == nil {
                                    marqueeStart = value.startLocation
                                    marqueeInitialSelection = model.selection
                                    filesFocused.wrappedValue = true
                                }
                                marqueeCurrent = value.location
                                let rect = DriveMarqueeSelection.rect(from: value.startLocation, to: value.location)
                                var intersecting = Set<UUID>()
                                for item in items {
                                    if let frame = tileFrames[item.id], frame.intersects(rect) {
                                        intersecting.insert(item.id)
                                    }
                                }
                                let modifiers = NSEvent.modifierFlags
                                let updated = DriveMarqueeSelection.updatedSelection(
                                    initial: marqueeInitialSelection,
                                    intersecting: intersecting,
                                    command: modifiers.contains(.command),
                                    shift: modifiers.contains(.shift)
                                )
                                if model.selection != updated {
                                    model.selection = updated
                                    selectionAnchor = DriveGridRange.anchor(selectionAnchor, selected: updated, in: items)
                                    lastSelection = selectionAnchor
                                }
                            }
                            .onEnded { _ in
                                marqueeStart = nil
                                marqueeCurrent = nil
                                marqueeInitialSelection = []
                            }
                    )
                }
                .onChange(of: model.query) {
                    tileFrames.removeAll()
                    marqueeStart = nil
                    marqueeCurrent = nil
                    marqueeInitialSelection = []
                }
                .onChange(of: revealID, initial: true) { _, id in
                    if let id {
                        scroll.scrollTo(id)
                        if hasRevealWindow() { filesFocused.wrappedValue = true }
                    }
                }
                .onChange(of: filesFocused.wrappedValue) { scrollToSearchResult(scroll) }
                .focusable()
                .focused(filesFocused)
                .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow]) { press in
                    guard !searching, model.inlineRename == nil, !items.isEmpty,
                          press.modifiers.intersection([.command, .control, .option]).isEmpty else { return .ignored }
                    let delta = switch press.key {
                    case .leftArrow: -1
                    case .rightArrow: 1
                    case .upArrow: -columns
                    default: columns
                    }
                    let selected = DriveGridRange.anchor(lastSelection, selected: model.selection, in: items)
                    let current = items.firstIndex { $0.id == selected }
                    let next = current.map { min(max(0, $0 + delta), items.count - 1) } ?? 0
                    selectItem(items[next], items, press.modifiers.contains(.shift), false)
                    scroll.scrollTo(items[next].id)
                    return .handled
                }
                .onKeyPress(keys: ["a"]) { press in
                    guard press.modifiers.contains(.command), !searching, model.inlineRename == nil else { return .ignored }
                    model.selection = Set(items.map(\.id))
                    selectionAnchor = items.first?.id
                    lastSelection = items.last?.id
                    return .handled
                }
                .onExitCommand {
                    guard model.inlineRename == nil else { return }
                    model.selection = []
                    lastSelection = nil
                    selectionAnchor = nil
                }
            }
        }
    }
}

private struct DriveStatusLabelStyle: LabelStyle {
    let compact: Bool

    func makeBody(configuration: Configuration) -> some View {
        if compact {
            Label(configuration).labelStyle(.iconOnly)
        } else {
            Label(configuration).labelStyle(.titleAndIcon)
        }
    }
}

private struct DriveFinderStatusButton: View {
    @Bindable var model: DriveBrowser
    @Environment(DriveFinderController.self) private var finderController: DriveFinderController?
    @State private var isPopoverPresented = false

    var body: some View {
        if let finderController, !finderController.isDisabled {
            let teamURI = model.teamDrive?.spaceURI
            let mounted = teamURI.map { finderController.isMounted(forTeamSpaceURI: $0) }
                ?? finderController.isMounted(for: model.account?.id)
            let domainID = teamURI.map { finderController.domainID(forTeamSpaceURI: $0) }
                ?? finderController.domainID(for: model.account?.id)
            let userEnabled = teamURI.map { finderController.isUserEnabled(forTeamSpaceURI: $0) }
                ?? finderController.isUserEnabled(for: model.account?.id)
            let needsEnable = mounted && finderController.registeredDomainIDs.contains(domainID) && !userEnabled
            let status = teamURI.flatMap { finderController.status(forTeamSpaceURI: $0) }
                ?? finderController.status(for: model.account?.id)
            let isPaused = model.account != nil && finderController.isPaused(accountDID: model.account?.id)
            let syncState: DriveSyncHealthState? = isPaused ? .paused : status?.state
            let pendingCount = status?.pendingChangesCount ?? 0

            HStack(spacing: 6) {
                if needsEnable {
                    Button {
                        isPopoverPresented.toggle()
                    } label: {
                        Label("Enable in Settings…", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                    .buttonStyle(.link)
                    .help("Enable ATProtoDrive under System Settings → Login Items & Extensions → File Providers")
                } else if mounted {
                    Button {
                        isPopoverPresented.toggle()
                    } label: {
                        Label(syncStateLabel(syncState, pendingCount: pendingCount), systemImage: syncState?.systemImage ?? "folder.badge.gearshape")
                            .monospacedDigit()
                            .foregroundStyle(statusButtonColor(for: syncState))
                    }
                    .buttonStyle(.link)
                    .help("Inspect Finder sync status and pending files")

                    Button("Open in Finder", systemImage: "folder") {
                        Task { await finderController.openInFinder(domainID: domainID) }
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Open this drive in Finder")
                } else {
                    Button("Show in Finder…", systemImage: "folder.badge.plus") {
                        isPopoverPresented.toggle()
                    }
                    .buttonStyle(.link)
                    .help("Mount this drive in Finder’s sidebar")
                }
            }
            .popover(isPresented: $isPopoverPresented, arrowEdge: .top) {
                DriveFinderStatusPopover(model: model) {
                    isPopoverPresented = false
                }
            }
        }
    }

    private func syncStateLabel(_ state: DriveSyncHealthState?, pendingCount: Int) -> String {
        switch state {
        case .conflict: "Conflict"
        case .vaultLocked: "Unlock needed"
        case .authRequired: "Sign in needed"
        case .pendingUpload:
            pendingCount > 0 ? "Pending · \(pendingCount)" : "Pending"
        case .syncing:
            pendingCount > 0 ? "Syncing · \(pendingCount) pending" : "Syncing"
        case .limited: "Waiting for server"
        case .paused: "Sync paused"
        case .offline: "Offline"
        case .error: "Sync error"
        case .upToDate, .none: "In Finder"
        }
    }

    private func statusButtonColor(for state: DriveSyncHealthState?) -> Color {
        switch state {
        case .conflict, .vaultLocked, .authRequired: .orange
        case .error: .red
        case .syncing, .pendingUpload: .accentColor
        case .upToDate, .offline, .limited, .paused, .none: .secondary
        }
    }
}

private struct DriveFinderApprovalStrip: View {
    @Bindable var model: DriveBrowser
    let onboardingMountAttempted: Bool
    let dismiss: () -> Void
    @Environment(DriveFinderController.self) private var finderController: DriveFinderController?

    var body: some View {
        if let finderController, !finderController.isDisabled {
            let teamURI = model.teamDrive?.spaceURI
            let domainID = teamURI.map { finderController.domainID(forTeamSpaceURI: $0) }
                ?? finderController.domainID(for: model.account?.id)
            let isMounted = teamURI.map { finderController.isMounted(forTeamSpaceURI: $0) }
                ?? finderController.isMounted(for: model.account?.id)
            let isUserEnabled = teamURI.map { finderController.isUserEnabled(forTeamSpaceURI: $0) }
                ?? finderController.isUserEnabled(for: model.account?.id)
            let needsExtensionApproval = isMounted
                && finderController.registeredDomainIDs.contains(domainID)
                && !isUserEnabled
            let needsLoginItemsApproval = isMounted
                && model.account != nil
                && finderController.needsLoginItemsApproval
            let mountError = onboardingMountAttempted ? finderController.lastError : nil
            let needsHelperRegistration = onboardingMountAttempted
                && model.account != nil
                && finderController.needsHelperRegistration

            if needsExtensionApproval || needsLoginItemsApproval || needsHelperRegistration || (mountError?.isEmpty == false) {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(stripMessage(
                        needsExtensionApproval: needsExtensionApproval,
                        needsLoginItemsApproval: needsLoginItemsApproval,
                        needsHelperRegistration: needsHelperRegistration,
                        mountError: mountError
                    ))
                    .font(.callout)
                    .lineLimit(2)
                    Spacer(minLength: 0)
                    if needsExtensionApproval {
                        Button("Open Extensions Settings…") {
                            finderController.openExtensionsSettings()
                        }
                        .controlSize(.small)
                        .fixedSize()
                    }
                    if needsLoginItemsApproval {
                        Button("Open Login Items…") {
                            finderController.openLoginItemsSettings()
                        }
                        .controlSize(.small)
                        .fixedSize()
                    }
                    if needsHelperRegistration && !needsLoginItemsApproval {
                        Button("Register Helper") {
                            Task { await finderController.retryRegisterBackgroundAgent() }
                        }
                        .controlSize(.small)
                        .fixedSize()
                    }
                    Button("Dismiss", systemImage: "xmark", action: dismiss)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.quaternary.opacity(0.5))
            }
        }
    }

    private func stripMessage(
        needsExtensionApproval: Bool,
        needsLoginItemsApproval: Bool,
        needsHelperRegistration: Bool,
        mountError: String?
    ) -> String {
        if needsExtensionApproval && needsLoginItemsApproval {
            return "Approve ATProtoDrive in File Providers and Login Items in System Settings to finish Finder setup."
        }
        if needsExtensionApproval {
            return "Enable ATProtoDrive in System Settings → Login Items & Extensions → File Providers to show this drive in Finder."
        }
        if needsLoginItemsApproval {
            return "Allow ATProtoDrive in Login Items so My Drive keeps syncing when the app is closed."
        }
        if let mountError, !mountError.isEmpty {
            return mountError
        }
        if needsHelperRegistration {
            return "Background sync helper is not registered yet."
        }
        return ""
    }
}
