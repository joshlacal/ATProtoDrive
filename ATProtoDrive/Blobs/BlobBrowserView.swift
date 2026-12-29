import AppKit
import Observation
import QuickLook
import SwiftUI

private extension BlobVerificationFilter {
    var title: String {
        switch self {
        case .notVerified: "Not verified"
        case .verified: "Hash verified"
        case .failed: "Verification failed"
        }
    }
}

/// A transfer can outlive the window, selection or search that requested it.
/// Keep the verified download in Activity, but present only the latest request here.
@MainActor @Observable
final class PublicFileQuickLook {
    private struct Request {
        let id = UUID()
        let locator: BlobLocator
        let search: String
        let fromInspector: Bool
    }

    private var request: Request?
    private(set) var url: URL?
    var pending: BlobLocator? { url == nil && request?.fromInspector == false ? request?.locator : nil }
    var pendingInspector: UUID? { url == nil && request?.fromInspector == true ? request?.id : nil }

    func dismissInspector() {
        if request?.fromInspector == true { dismiss() }
    }

    func dismiss() {
        request = nil
        url = nil
    }

    /// A second Space press toggles off a pending preview as well as a visible one.
    /// The Activity entry can finish without taking over the window later.
    func dismissIfRequested(for locator: BlobLocator) -> Bool {
        guard request?.locator == locator, pendingInspector == nil else { return false }
        dismiss()
        return true
    }

    func begin(_ blob: BlobDescriptor, in session: BrowserSession) -> UUID? {
        guard case .publicRepository = blob.locator.scope,
              session.path?.repositoryDestination == .files,
              session.currentRepositoryScope == blob.locator.scope,
              session.searchQuery.matches(blob: blob),
              !BlobPayloadService.isKnownDownloadOnlyFormat(mimeType: blob.mimeType),
              pending != blob.locator,
              session.replaceSelection(with: [.blob(blob.locator)]) else { return nil }
        return start(blob.locator, in: session, fromInspector: false)
    }

    /// A filtered-out inspector can still preview its own file. It must never
    /// restore the hidden row or take the selection away from a different file.
    func beginInspector(_ blob: BlobDescriptor, in session: BrowserSession) -> UUID? {
        guard session.isInspectorPresented, session.inspectedFile == blob.locator,
              case .publicRepository = blob.locator.scope,
              session.path?.repositoryDestination == .files,
              session.currentRepositoryScope == blob.locator.scope,
              !BlobPayloadService.isKnownDownloadOnlyFormat(mimeType: blob.mimeType) else { return nil }
        return start(blob.locator, in: session, fromInspector: true)
    }

    private func start(_ locator: BlobLocator, in session: BrowserSession, fromInspector: Bool) -> UUID {
        let next = Request(locator: locator, search: session.publicFileSearch, fromInspector: fromInspector)
        request = next
        url = nil
        return next.id
    }

    func reconcile(_ session: BrowserSession, store: BlobInventoryStore) {
        guard let request else { return }
        guard session.path?.repositoryDestination == .files,
              session.currentRepositoryScope == request.locator.scope,
              session.publicFileSearch == request.search,
              let blob = store.blob(for: request.locator) else { return dismiss() }
        if url != nil, case .failed = blob.verification { return dismiss() }
        if request.fromInspector {
            if !session.isInspectorPresented || session.inspectedFile != request.locator { dismiss() }
            return
        }
        if session.selectedReferences.count == 1, session.primarySelection == .blob(request.locator) { return }
        // A successful check can remove its own row from “Not verified”.
        // This is the only case where a preview may finish without a selection.
        if session.selectedReferences.isEmpty, !session.searchQuery.verificationValues.isEmpty,
           !session.searchQuery.matches(blob: blob) {
            let remaining = SearchQueryParser.settingVerification(nil, in: request.search)
            if SearchQueryParser.parse(remaining).matches(blob: blob) { return }
        }
        dismiss()
    }

    /// False for stale results, so an old failure cannot replace a newer preview.
    @discardableResult
    func finish(
        _ id: UUID, file: URL?, in session: BrowserSession, store: BlobInventoryStore,
        inline: Bool = false
    ) -> Bool {
        guard request?.id == id else { return false }
        reconcile(session, store: store)
        guard let request else { return false }
        guard let file else {
            dismiss()
            return true
        }
        guard file.isFileURL, let blob = store.blob(for: request.locator),
              case .hashVerified = blob.verification else {
            dismiss()
            return false
        }
        if inline {
            dismiss()
        } else {
            url = file
        }
        return true
    }
}

public struct BlobBrowserView: View {
    @Bindable var store: BlobInventoryStore
    @Bindable var session: BrowserSession
    private let payloadService: BlobPayloadService
    @Environment(TransferQueue.self) private var transferQueue: TransferQueue?

    @FocusState private var isSearchFocused: Bool
    @AppStorage("ATProtoDrive.publicFilesShowContactSheet") private var showContactSheet = false
    @State private var restoredID: String?
    @State private var isCompact = false
    @State private var selectionAnchor: String?
    @State private var lastSelection: String?
    @State private var sortOrder: [KeyPathComparator<BlobTableItem>] = [
        KeyPathComparator(\.suggestedFilename, order: .forward)
    ]
    @State private var actionError: String?
    @State private var activeActionCID: String?
    @State private var copiedCID: String?
    @State private var hoveredTileID: String?
    private var preview: PublicFileQuickLook { session.publicFilePreview }

    public init(
        store: BlobInventoryStore,
        session: BrowserSession,
        payloadService: BlobPayloadService = BlobPayloadService()
    ) {
        self.store = store
        self.session = session
        self.payloadService = payloadService
    }

    private var selectedSingleBlob: BlobDescriptor? {
        guard session.selectedReferences.count == 1,
              case .blob(let locator) = session.primarySelection else {
            return nil
        }
        return store.blob(for: locator)
    }

    public var body: some View {
        VStack(spacing: 0) {
            PublicRepositoryToolbar(
                session: session,
                repository: store.repository,
                destination: .files,
                searchText: Binding(
                    get: { session.publicFileSearch },
                    set: updateSearch
                ),
                searchPrompt: "File name, CID or type",
                isSearchFocused: $isSearchFocused,
                onClearSearch: clearSearch
            ) {
                verificationMenu
                sortMenu
                Picker("Layout", selection: $showContactSheet) {
                    Image(systemName: "list.bullet").tag(false).accessibilityLabel("List")
                    Image(systemName: "square.grid.2x2").tag(true).accessibilityLabel("Contact Sheet")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 68)
                .help("Switch between List and Contact Sheet views")
            }

            BrowserTableShell(state: store.loadState, retry: {
                Task { await store.reload() }
            }) { snapshot in
                let surface = BlobBrowserPresentation.surface(blobs: snapshot.blobs, query: session.searchQuery)
                let coverage = searchCoverage(snapshot)
                let recovery = surface == .noMatches || surface == .emptyInventory ? coverage : nil
                VStack(spacing: 0) {
                    browserContent(surface, coverage: coverage)
                    footer(surface: surface, recovery: recovery)
                }
            }
        }
        .background(DriveTheme.workspaceCanvas)
        .onGeometryChange(for: Bool.self) { $0.size.width < 820 } action: { isCompact = $0 }
        .onAppear { restoredID = session.restorePublicFileSelection(from: store) }
        .quickLookPreview(Binding(get: { preview.url }, set: { if $0 == nil { preview.dismiss() } }))
        .onDisappear { preview.dismiss() }
        .onChange(of: session.path) { preview.dismiss() }
        .onChange(of: session.publicFileSearch) {
            actionError = nil
            preview.reconcile(session, store: store)
        }
        .onChange(of: session.selectedItemIDs) {
            if !session.selectedItemIDs.isEmpty { actionError = nil }
            preview.reconcile(session, store: store)
        }
        .onChange(of: preview.pendingInspector) { if preview.pendingInspector != nil { actionError = nil } }
        .searchable(text: Binding(
            get: { session.publicFileSearch },
            set: updateSearch
        ), prompt: Text("File name, CID or type"))
        .searchClearButtonUpdatesBinding()
        .searchFocused($isSearchFocused)
        .focusedSceneValue(\.browserFocusSearchAction, session.driveFindAction)
        .onChange(of: session.filteredInspectorFile) { old, new in
            if new != nil {
                restoredID = nil
            } else if let old, session.primarySelection == .blob(old) {
                restoredID = old.stableID
            }
        }
        .onChange(of: session.driveFindToken) { isSearchFocused = true }
        .onChange(of: store.snapshot.blobs) {
            if isCurrentFilesView { session.reconcileFilteredInspectorFile(in: store) }
            // A scan can change which files match, even when every identifier stays the same.
            pruneSelectionToVisibleItems()
            preview.reconcile(session, store: store)
        }
        .onChange(of: sortOrder) { _, order in
            updateSessionSort(order)
        }
    }

    private func searchCoverage(_ snapshot: BlobInventorySnapshot) -> BlobSearchCoverage {
        let coverage = BlobSearchCoverage(snapshot: snapshot, stale: store.loadState.isStale)
        // Metadata scans cannot establish a hash result.
        if coverage == .needsReferences, !session.searchQuery.tokens.isEmpty,
           session.searchQuery.text.isEmpty, session.searchQuery.tokens.allSatisfy({
               if case .verification = $0 { return true }
               return false
           }) { return .complete }
        return coverage
    }

    private func updateSearch(_ value: String) {
        guard isCurrentFilesView else { return }
        session.searchPublicFiles(value)
        pruneSelectionToVisibleItems()
    }

    private func filterByVerification(_ filter: BlobVerificationFilter?) {
        updateSearch(SearchQueryParser.settingVerification(filter, in: session.publicFileSearch))
    }

    private var verificationMenu: some View {
        let values = session.searchQuery.verificationValues
        let current = values.count == 1 ? values.first.flatMap(BlobVerificationFilter.init(rawValue:)) : nil
        let custom = !values.isEmpty && current == nil
        return Menu {
            Picker("Verification", selection: Binding(
                get: { current?.rawValue ?? (custom ? "custom" : "") },
                set: { filterByVerification(BlobVerificationFilter(rawValue: $0)) }
            )) {
                Text("Any").tag("")
                ForEach(BlobVerificationFilter.allCases, id: \.self) { filter in
                    Text(filter.title).tag(filter.rawValue)
                }
                if custom { Text("Custom").tag("custom").disabled(true) }
            }
        } label: {
            Label(
                current?.title ?? (custom ? "Custom" : "Filter"),
                systemImage: values.isEmpty ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill"
            )
            .font(.callout)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Filter by hash checks from previews and downloads. Filtering does not download files.")
    }

    private var sortMenu: some View {
        let currentField = session.sort.field.lowercased()
        return Menu {
            Picker("Sort by", selection: Binding(
                get: { normalizedSortField(currentField) },
                set: { applySortField($0) }
            )) {
                Text("Suggested Name").tag("suggested name")
                Text("CID").tag("cid")
                Text("MIME Type").tag("mime")
                Text("Declared Size").tag("size")
                Text("References").tag("references")
                Text("Verification").tag("verification")
            }
            Divider()
            Button(
                session.sort.ascending ? "Sort Descending" : "Sort Ascending",
                systemImage: session.sort.ascending ? "arrow.down" : "arrow.up"
            ) {
                let ascending = !session.sort.ascending
                session.sort = BrowserSort(field: normalizedSortField(currentField), ascending: ascending)
                syncSortOrder(field: normalizedSortField(currentField), ascending: ascending)
            }
        } label: {
            Label("Sort", systemImage: "arrow.up.arrow.down")
                .font(.callout)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Sort public files")
    }

    private func normalizedSortField(_ field: String) -> String {
        switch field {
        case "cid", "mime", "size", "references", "verification": field
        case "mime type": "mime"
        case "reference count": "references"
        default: "suggested name"
        }
    }

    private func applySortField(_ field: String) {
        session.sort = BrowserSort(field: field, ascending: session.sort.ascending)
        syncSortOrder(field: field, ascending: session.sort.ascending)
    }

    private func syncSortOrder(field: String, ascending: Bool) {
        let order: SortOrder = ascending ? .forward : .reverse
        switch field {
        case "cid": sortOrder = [KeyPathComparator(\.cid, order: order)]
        case "mime": sortOrder = [KeyPathComparator(\.mimeType, order: order)]
        case "size": sortOrder = [KeyPathComparator(\.sizeSortValue, order: order)]
        case "references": sortOrder = [KeyPathComparator(\.referenceCount, order: order)]
        case "verification": sortOrder = [KeyPathComparator(\.verification, order: order)]
        default: sortOrder = [KeyPathComparator(\.suggestedFilename, order: order)]
        }
    }

    @ViewBuilder
    private func browserContent(_ surface: BlobBrowserSurfaceState, coverage: BlobSearchCoverage) -> some View {
        switch surface {
        case .emptyInventory:
            ContentUnavailableView {
                Label(coverage == .complete ? "No public files" : "No files loaded", systemImage: "doc")
            } description: {
                Text(coverage == .complete ? "This repository lists no public files." : coverage.guidance)
            } actions: {
                recoveryControl(coverage)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .noMatches:
            ContentUnavailableView {
                Label(coverage.title, systemImage: "magnifyingglass")
            } description: {
                if !session.searchQuery.verificationValues.isEmpty && (coverage == .complete || coverage == .needsReferences) {
                    Text("Previewing or downloading a file checks its hash. Try a different verification filter or search.")
                } else {
                    Text(coverage.guidance)
                }
            } actions: {
                recoveryControl(coverage)
                if !session.searchQuery.verificationValues.isEmpty {
                    Button("Clear Verification Filter") { filterByVerification(nil) }
                } else {
                    Button("Clear Search") { clearSearch() }
                        .buttonStyle(.bordered)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .unsupportedTokens(let tokens):
            ContentUnavailableView {
                Label("Filter unavailable for public files", systemImage: "line.3.horizontal.decrease.circle")
            } description: {
                Text("Unsupported filter: \(tokens.map(\.id).joined(separator: ", ")). Use source, owner, kind, mime, or verification.")
            } actions: {
                Button("Clear Search") { clearSearch() }
                    .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .rows(let rows):
            if showContactSheet {
                contactSheet(rows)
            } else {
                ScrollViewReader { scroll in
                    fileTable(rows).onChange(of: restoredID, initial: true) { _, id in
                        if let id, session.selectedItemIDs.contains(id) { scroll.scrollTo(id) }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func recoveryControl(_ coverage: BlobSearchCoverage) -> some View {
        if coverage == .morePages {
            pagingControls.buttonStyle(.borderedProminent)
        } else if coverage == .needsReferences {
            if store.isScanningReferences {
                referenceControls
            } else {
                referenceControls.buttonStyle(.borderedProminent)
            }
        }
    }

    private var isCurrentFilesView: Bool {
        session.path?.repositoryDestination == .files && session.currentRepositoryScope == store.repository.scope
    }

    private func clearSearch() {
        session.searchPublicFiles("")
        isSearchFocused = true
    }

    private func fileTable(_ rows: [BlobTableItem]) -> some View {
        let sorted = rows.sorted(by: session.sort)
        return Table(sorted, selection: selectionBinding(items: rows), sortOrder: $sortOrder) {
            TableColumn("Suggested Name", value: \.suggestedFilename) { item in
                draggableBlob(item.blob) {
                    Label {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.suggestedFilename)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if isCompact {
                                Text(item.compactDetails(verifiedSize: store.verifiedSize(for: item.blob.locator)))
                                    .font(.caption)
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                Text(item.referenceSummary)
                                    .font(.caption)
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .help(item.suggestedFilename)
                        .frame(minHeight: isCompact ? 56 : 38)
                    } icon: {
                        Image(systemName: item.blob.fileSymbolName).foregroundStyle(.secondary)
                    }
                }
            }
            if !isCompact {
                TableColumn("CID", value: \.cid) { item in
                    Text(item.cid)
                        .font(.system(.caption, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(item.cid)
                }
                TableColumn("MIME Type", value: \.mimeType) { item in
                    Text(item.mimeType)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(item.mimeType)
                        .foregroundStyle(item.blob.mimeType == nil ? .secondary : .primary)
                }
                .width(min: 120, ideal: 140)
                TableColumn("Declared Size", value: \.sizeSortValue) { item in
                    Text(item.declaredSizeLabel)
                        .monospacedDigit()
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .foregroundStyle(item.blob.declaredSize == nil ? .secondary : .primary)
                }
                .width(min: 112, ideal: 120)
                TableColumn("References", value: \.referenceCount) { item in
                    Text(item.referenceSummary)
                        .monospacedDigit()
                        .foregroundStyle(item.blob.referenceIndexComplete ? .primary : .secondary)
                        .help(item.referenceCountLabel)
                }
                .width(min: 108, ideal: 120)
                TableColumn("Verification", value: \.verification) { item in
                    VStack(alignment: .leading, spacing: 2) {
                        verificationColumnBadge(for: item)
                        if let size = item.verifiedSizeLabel(store.verifiedSize(for: item.blob.locator)) {
                            Text(size)
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Verified size: \(size)")
                        }
                    }
                }
                .width(min: 120, ideal: 136)
            }
        }
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .id(isCompact)
        .onKeyPress(keys: [.space], phases: .down) { key in
            guard key.modifiers.isEmpty, !isSearchFocused, isCurrentFilesView,
                  let blob = selectedSingleBlob, isPublicBlob(blob),
                  !BlobPayloadService.isKnownDownloadOnlyFormat(mimeType: blob.mimeType) else { return .ignored }
            if !preview.dismissIfRequested(for: blob.locator) { previewBlob(blob) }
            return .handled
        }
        .contextMenu(forSelectionType: BlobTableItem.ID.self) { selection in
            if selection.count == 1, let id = selection.first, let item = rows.first(where: { $0.id == id }) {
                let isPublic = isPublicBlob(item.blob)
                let isDownloadOnly = BlobPayloadService.isKnownDownloadOnlyFormat(mimeType: item.blob.mimeType)

                Button("Quick Look", systemImage: "eye") {
                    previewBlob(item.blob)
                }
                .disabled(!isPublic || isDownloadOnly || preview.pending == item.blob.locator || activeActionCID == item.blob.locator.cid)

                Button("Download…", systemImage: "arrow.down.circle") {
                    downloadBlob(item.blob)
                }
                .disabled(!isPublic)

                Divider()

                Button("Copy CID", systemImage: "doc.on.doc") { copyCID(item.cid) }
                Button("Inspect", systemImage: "info.circle") { inspect(selection, in: rows) }
            } else if selection.count > 1 {
                if transferQueue != nil {
                    Button("Download \(selection.count) Files…", systemImage: "arrow.down.circle") {
                        downloadSelection(selection)
                    }
                }
                Button("Inspect \(selection.count) Files", systemImage: "info.circle") { inspect(selection, in: rows) }
            }
        } primaryAction: { selection in
            inspect(selection, in: rows)
        }
    }

    private func contactSheet(_ rows: [BlobTableItem]) -> some View {
        let sorted = rows.sorted(by: session.sort)
        return GeometryReader { bounds in
            let columns = max(1, Int((bounds.size.width - 20) / 158))
            let sizing = GridItem(.flexible(minimum: 72, maximum: 226), spacing: 12)
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVGrid(columns: Array(repeating: sizing, count: columns), spacing: 12) {
                        ForEach(sorted) { item in
                            contactSheetTile(item, in: sorted)
                        }
                    }
                    .padding(16)
                }
                .scrollContentBackground(.hidden)
                .background(DriveTheme.workspaceCanvas)
                .onChange(of: restoredID, initial: true) { _, id in
                    if let id, session.selectedItemIDs.contains(id) {
                        scroll.scrollTo(id)
                    }
                }
                .focusable()
                .onKeyPress(keys: [.space], phases: .down) { key in
                    guard key.modifiers.isEmpty, !isSearchFocused, isCurrentFilesView,
                          let blob = selectedSingleBlob, isPublicBlob(blob),
                          !BlobPayloadService.isKnownDownloadOnlyFormat(mimeType: blob.mimeType) else { return .ignored }
                    if !preview.dismissIfRequested(for: blob.locator) { previewBlob(blob) }
                    return .handled
                }
                .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow]) { press in
                    guard !isSearchFocused, !sorted.isEmpty,
                          press.modifiers.intersection([.command, .control, .option]).isEmpty else { return .ignored }
                    let delta = switch press.key {
                    case .leftArrow: -1
                    case .rightArrow: 1
                    case .upArrow: -columns
                    default: columns
                    }
                    let currentID = lastSelection ?? session.primarySelectionID
                    let currentIdx = sorted.firstIndex { $0.id == currentID }
                    let nextIdx = currentIdx.map { min(max(0, $0 + delta), sorted.count - 1) } ?? 0
                    selectTile(sorted[nextIdx], in: sorted, extending: press.modifiers.contains(.shift))
                    scroll.scrollTo(sorted[nextIdx].id)
                    return .handled
                }
                .onExitCommand {
                    replaceSelectionIfChanged([])
                    selectionAnchor = nil
                    lastSelection = nil
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DriveTheme.workspaceCanvas)
    }

    @ViewBuilder
    private func verificationColumnBadge(for item: BlobTableItem) -> some View {
        switch item.blob.verification {
        case .hashVerified:
            Label("Verified", systemImage: "checkmark.shield.fill")
                .font(.caption.weight(.medium))
                .foregroundStyle(DriveTheme.encryptedGreen)
        case .failed:
            Label("Failed", systemImage: "exclamationmark.triangle.fill")
                .font(.caption.weight(.medium))
                .foregroundStyle(DriveTheme.destructiveRed)
        case .notVerified:
            Text(item.verification)
                .foregroundStyle(.secondary)
        }
    }

    private func contactSheetTile(_ item: BlobTableItem, in sorted: [BlobTableItem]) -> some View {
        let selected = session.selectedItemIDs.contains(item.id)
        let hovered = hoveredTileID == item.id
        let verifiedSize = store.verifiedSize(for: item.blob.locator)
        let displaySize = item.verifiedSizeLabel(verifiedSize) ?? item.declaredSizeLabel

        return draggableBlob(item.blob) {
            VStack(alignment: .leading, spacing: 8) {
                ZStack(alignment: .topTrailing) {
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card, style: .continuous)
                        .fill(DriveTheme.elevatedControlFill)
                        .frame(maxWidth: .infinity)
                        .frame(height: 80)
                        .overlay {
                            PublicBlobThumbnailView(
                                blob: item.blob,
                                payloadService: payloadService,
                                maxHeight: 72
                            )
                            .padding(4)
                        }
                    if case .hashVerified = item.blob.verification {
                        Image(systemName: "checkmark.shield.fill")
                            .font(.caption)
                            .foregroundStyle(DriveTheme.encryptedGreen)
                            .padding(5)
                            .accessibilityLabel("Hash verified")
                    } else if case .failed = item.blob.verification {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(DriveTheme.destructiveRed)
                            .padding(5)
                            .accessibilityLabel("Verification failed")
                    }
                }

                Text(item.suggestedFilename)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 6) {
                    Text(item.mimeType)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    Text(displaySize)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(DriveTheme.Spacing.md)
            .background(
                selected ? DriveTheme.selectionFill : (hovered ? DriveTheme.hoverFill : DriveTheme.subtleSurfaceFill),
                in: RoundedRectangle(cornerRadius: DriveTheme.Radius.tile, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DriveTheme.Radius.tile, style: .continuous)
                    .strokeBorder(
                        selected ? DriveTheme.systemAccent : (hovered ? DriveTheme.hairlineDivider : DriveTheme.hairlineDivider.opacity(0.6)),
                        lineWidth: 1
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: DriveTheme.Radius.tile, style: .continuous))
            .onHover { isHovering in
                hoveredTileID = isHovering ? item.id : (hoveredTileID == item.id ? nil : hoveredTileID)
            }
            .onTapGesture(count: 2) {
                inspect([item.id], in: sorted)
            }
            .onTapGesture {
                let modifiers = NSEvent.modifierFlags
                selectTile(
                    item,
                    in: sorted,
                    extending: modifiers.contains(.shift),
                    toggling: modifiers.contains(.command)
                )
            }
            .help("\(item.suggestedFilename)\n\(item.cid)")
            .contextMenu {
                let isPublic = isPublicBlob(item.blob)
                let isDownloadOnly = BlobPayloadService.isKnownDownloadOnlyFormat(mimeType: item.blob.mimeType)
                if selected && session.selectedItemIDs.count > 1 {
                    if transferQueue != nil {
                        Button("Download \(session.selectedItemIDs.count) Files…", systemImage: "arrow.down.circle") {
                            downloadSelection(session.selectedItemIDs)
                        }
                    }
                    Button("Inspect \(session.selectedItemIDs.count) Files", systemImage: "info.circle") {
                        inspect(session.selectedItemIDs, in: sorted)
                    }
                } else {
                    Button("Quick Look", systemImage: "eye") {
                        previewBlob(item.blob)
                    }
                    .disabled(!isPublic || isDownloadOnly || preview.pending == item.blob.locator || activeActionCID == item.blob.locator.cid)

                    Button("Download…", systemImage: "arrow.down.circle") {
                        downloadBlob(item.blob)
                    }
                    .disabled(!isPublic)

                    Divider()

                    Button("Copy CID", systemImage: "doc.on.doc") { copyCID(item.cid) }
                    Button("Inspect", systemImage: "info.circle") { inspect([item.id], in: sorted) }
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
            .accessibilityAction { inspect([item.id], in: sorted) }
            .id(item.id)
        }
    }

    private func selectTile(
        _ item: BlobTableItem,
        in sorted: [BlobTableItem],
        extending: Bool,
        toggling: Bool = false
    ) {
        var nextIDs = session.selectedItemIDs
        if toggling {
            if nextIDs.insert(item.id).inserted {
                selectionAnchor = item.id
            } else {
                nextIDs.remove(item.id)
                selectionAnchor = nextIDs.first
            }
            lastSelection = selectionAnchor
        } else if extending,
                  let anchor = selectionAnchor,
                  let start = sorted.firstIndex(where: { $0.id == anchor }),
                  let end = sorted.firstIndex(where: { $0.id == item.id }) {
            nextIDs = Set(sorted[min(start, end) ... max(start, end)].map(\.id))
            lastSelection = item.id
        } else {
            nextIDs = [item.id]
            selectionAnchor = item.id
            lastSelection = item.id
        }

        let updated = BlobBrowserPresentation.updatedSelection(
            currentSelectedReferences: session.selectedReferences,
            repositoryScope: store.repository.scope,
            visibleItems: sorted,
            newSelectedIDs: nextIDs
        )
        replaceSelectionIfChanged(updated)
    }

    @ViewBuilder
    private func draggableBlob<Content: View>(_ blob: BlobDescriptor, @ViewBuilder content: () -> Content) -> some View {
        if isPublicBlob(blob) {
            content()
                .draggable(PublicBlobDragItem(blob: blob, payloadService: payloadService))
        } else {
            content()
        }
    }

    private func inspect(_ ids: Set<BlobTableItem.ID>, in rows: [BlobTableItem]) {
        let references = BlobBrowserPresentation.inspectionSelection(
            ids: ids, rows: rows, scope: store.repository.scope
        )
        guard !references.isEmpty, session.replaceSelection(with: references) else { return }
        session.isInspectorPresented = true
    }

    @ViewBuilder
    private func footer(surface: BlobBrowserSurfaceState, recovery: BlobSearchCoverage?) -> some View {
        let visibleCount = surface.visibleCount
        let selectedIDs = session.selectedItemIDs
        VStack(spacing: 0) {
            if let actionError {
                InlineErrorBanner(message: actionError, actionTitle: "Dismiss") { self.actionError = nil }
            }
            if let failure = store.appendFailure, !store.loadState.isStale {
                InlineErrorBanner(message: failure.localizedDescription)
            }
            if let failure = store.referenceFailure {
                InlineErrorBanner(message: failure.localizedDescription)
            }
            Rectangle()
                .fill(DriveTheme.hairlineDivider)
                .frame(height: 1)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    let total = store.snapshot.blobs.count
                    Text(visibleCount == total ? (total == 1 ? "1 file" : "\(total) files") : "\(visibleCount) of \(total) shown")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    if !selectedIDs.isEmpty {
                        Text("· \(selectedIDs.count) selected")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    if copiedCID != nil {
                        Rectangle()
                            .fill(DriveTheme.hairlineDivider)
                            .frame(width: 1, height: 14)
                            .accessibilityHidden(true)
                        Label("CID Copied", systemImage: "checkmark")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(DriveTheme.encryptedGreen)
                    } else if !isCompact && selectedIDs.count < 2 && store.snapshot.blobs.allSatisfy({ $0.verification == .notVerified }) {
                        Rectangle()
                            .fill(DriveTheme.hairlineDivider)
                            .frame(width: 1, height: 14)
                            .accessibilityHidden(true)
                        Text("Metadata only")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    if !isCompact {
                        if recovery != .morePages { pagingControls }
                        if recovery != .needsReferences { referenceControls }
                    }
                    if let selected = selectedSingleBlob {
                        ViewThatFits(in: .horizontal) {
                            selectionActionControls(for: selected).fixedSize()
                            selectionActionControls(for: selected).labelStyle(.iconOnly)
                        }
                    } else if transferQueue != nil, selectedIDs.count > 1, case .rows(let rows) = surface,
                              PublicFileBatch(ids: selectedIDs, rows: rows, scope: store.repository.scope) != nil {
                        let download = Button("Download \(selectedIDs.count) Files…", systemImage: "arrow.down.circle") {
                            downloadSelection(selectedIDs)
                        }
                        ViewThatFits(in: .horizontal) {
                            download.fixedSize()
                            download.labelStyle(.iconOnly)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Download \(selectedIDs.count) files to a new folder and track progress in Activity")
                    }
                }
                if isCompact {
                    HStack(spacing: 8) {
                        if recovery != .morePages { pagingControls }
                        Spacer(minLength: 0)
                        if recovery != .needsReferences { referenceControls }
                    }
                }
                BlobReferenceProgressText(store: store, visibleCount: visibleCount)
            }
            .padding(.horizontal, DriveTheme.Spacing.toolbarHorizontal)
            .padding(.vertical, 10)
            .background(DriveTheme.workspaceCanvas)
        }
    }

    @ViewBuilder
    private func selectionActionControls(for blob: BlobDescriptor) -> some View {
        let isPublic = isPublicBlob(blob)
        let isPreviewing = preview.pending == blob.locator
        let isDownloading = activeActionCID == blob.locator.cid
        let isBusy = isPreviewing || isDownloading
        let isDownloadOnly = BlobPayloadService.isKnownDownloadOnlyFormat(mimeType: blob.mimeType)

        HStack(spacing: 6) {
            Button {
                previewBlob(blob)
            } label: {
                Label(isPreviewing ? "Verifying…" : "Quick Look", systemImage: "eye")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!isPublic || isBusy || isDownloadOnly)
            .help(isDownloadOnly ? "Download this file to view it" : "Verify and preview the selected file in Quick Look (Space)")

            Button {
                downloadBlob(blob)
            } label: {
                Label(isDownloading ? "Downloading…" : "Download…", systemImage: "arrow.down.circle")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!isPublic || isBusy)
            .help("Download…")

            Button {
                copyCID(blob.locator.cid)
            } label: {
                let isCopied = copiedCID == blob.locator.cid
                Label(isCopied ? "Copied" : "Copy CID", systemImage: isCopied ? "checkmark" : "doc.on.doc")
                    .foregroundStyle(isCopied ? DriveTheme.encryptedGreen : .primary)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Copy CID")
        }
    }

    @ViewBuilder
    private var pagingControls: some View {
        if store.isLoadingPage {
            ProgressView().controlSize(.small).accessibilityLabel("Loading files")
        } else if store.canRetryPage {
            Button("Retry Page") { Task { await store.retryPage() } }
        } else if store.canLoadMore {
            Button("Load More") { Task { await store.loadMore() } }
                .help("Load the next page and keep the current search")
        } else if store.snapshot.blobEnumerationComplete && !store.loadState.isStale {
            Text("All pages loaded")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var referenceControls: some View {
        if store.isScanningReferences {
            Button("Cancel Scan") { store.cancelReferenceScan() }
        } else if !store.snapshot.blobs.isEmpty {
            let title = store.referenceFailure != nil ? "Retry Scan" : store.snapshot.referenceScanComplete ? "Scan Again" : "Scan References"
            Button(title) { Task { await store.scanReferences() } }
                .help("Look for references, file types and declared sizes in public records")
        }
    }

    private func isPublicBlob(_ blob: BlobDescriptor) -> Bool {
        if case .publicRepository = blob.locator.scope {
            return true
        }
        return false
    }

    private func previewBlob(_ blob: BlobDescriptor) {
        guard isCurrentFilesView, activeActionCID != blob.locator.cid,
              let request = preview.begin(blob, in: session) else { return }
        let locator = blob.locator
        let mimeType = blob.mimeType
        let suggestedFilename = blob.suggestedFilename
        let service = BlobFileActions(service: payloadService, inventory: store)
        let queue = transferQueue

        actionError = nil

        Task {
            if let queue {
                let jobID = queue.enqueueAndRun(
                    kind: .blobPreview,
                    title: suggestedFilename,
                    subtitle: locator.cid,
                    requiredAccountDIDs: []
                ) { report in
                    let result = try await service.materializePreview(
                        for: locator,
                        mimeType: mimeType
                    ) { state, done, total in
                        report(state, done, total)
                    }
                    return result.fileURL
                }
                await queue.waitForJob(id: jobID)
                let job = queue.job(id: jobID)
                let file = job?.state == .completed ? job?.destinationURL : nil
                if preview.finish(request, file: file, in: session, store: store), job?.state == .failed {
                    actionError = job?.errorMessage ?? "Preview failed."
                }
            } else {
                do {
                    let result = try await service.materializePreview(
                        for: locator,
                        mimeType: mimeType
                    )
                    preview.finish(request, file: result.fileURL, in: session, store: store)
                } catch {
                    if preview.finish(request, file: nil, in: session, store: store) {
                        actionError = error.localizedDescription
                    }
                }
            }
        }
    }

    private func downloadSelection(_ ids: Set<String>) {
        guard isCurrentFilesView, let queue = transferQueue else { return }
        let selection = session.selectedItemIDs
        let search = session.publicFileSearch
        let panel = NSOpenPanel()
        panel.title = "Download \(ids.count) Files"
        panel.message = "Drive will create a new “Public Files” folder here after all \(ids.count) files pass verification. Track progress in Activity."
        panel.prompt = "Download Here"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let directory = panel.url, isCurrentFilesView else { return }

        // A refresh or reference scan may have changed the table during the picker.
        guard selection == session.selectedItemIDs, search == session.publicFileSearch,
              case .rows(let rows) = BlobBrowserPresentation.surface(blobs: store.snapshot.blobs, query: session.searchQuery),
              let batch = PublicFileBatch(ids: ids, rows: rows.sorted(by: session.sort), scope: store.repository.scope) else {
            actionError = "The file list changed. Select the files again to download them."
            return
        }
        actionError = nil
        batch.enqueue(in: queue, to: directory, using: BlobFileActions(service: payloadService, inventory: store))
    }

    private func downloadBlob(_ blob: BlobDescriptor) {
        guard isPublicBlob(blob) else { return }
        let locator = blob.locator
        let suggestedFilename = blob.suggestedFilename
        let mimeType = blob.mimeType
        let service = BlobFileActions(service: payloadService, inventory: store)
        let queue = transferQueue

        actionError = nil

        Task {
            guard let destinationURL = await BlobSavePanelHelper.presentSavePanel(
                suggestedFilename: suggestedFilename,
                mimeType: mimeType
            ) else {
                return
            }

            if let queue {
                service.enqueueDownload(locator, title: suggestedFilename, to: destinationURL, in: queue)
            } else {
                activeActionCID = locator.cid
                defer {
                    if activeActionCID == locator.cid {
                        activeActionCID = nil
                    }
                }
                do {
                    _ = try await service.downloadBlob(locator, to: destinationURL)
                } catch {
                    actionError = error.localizedDescription
                }
            }
        }
    }

    private func selectionBinding(items: [BlobTableItem]) -> Binding<Set<BlobTableItem.ID>> {
        Binding(
            get: { session.selectedItemIDs.intersection(Set(items.map(\.id))) },
            set: { ids in
                let updated = BlobBrowserPresentation.updatedSelection(
                    currentSelectedReferences: session.selectedReferences,
                    repositoryScope: store.repository.scope,
                    visibleItems: items,
                    newSelectedIDs: ids
                )
                replaceSelectionIfChanged(updated)
            }
        )
    }

    private func pruneSelectionToVisibleItems() {
        let items: [BlobTableItem]
        if case .rows(let visible) = BlobBrowserPresentation.surface(
            blobs: store.snapshot.blobs, query: session.searchQuery
        ) {
            items = visible
        } else {
            items = []
        }
        let visibleIDs = Set(items.map(\.id))
        let selected = session.selectedItemIDs.intersection(visibleIDs)
        let updated = BlobBrowserPresentation.updatedSelection(
            currentSelectedReferences: session.selectedReferences,
            repositoryScope: store.repository.scope,
            visibleItems: items,
            newSelectedIDs: selected
        )
        replaceSelectionIfChanged(updated)
    }

    private func replaceSelectionIfChanged(_ references: Set<ResourceReference>) {
        guard isCurrentFilesView, references != Set(session.selectedReferences.values) else { return }
        if references.isEmpty, session.retainFilteredInspectorFile(in: store) { return }
        session.replaceSelection(with: references)
    }

    private func updateSessionSort(_ order: [KeyPathComparator<BlobTableItem>]) {
        guard let first = order.first else { return }
        let field: String
        if first.keyPath == \BlobTableItem.cid { field = "cid" }
        else if first.keyPath == \BlobTableItem.mimeType { field = "mime" }
        else if first.keyPath == \BlobTableItem.sizeSortValue { field = "size" }
        else if first.keyPath == \BlobTableItem.referenceCount { field = "references" }
        else if first.keyPath == \BlobTableItem.verification { field = "verification" }
        else { field = "suggested name" }
        session.sort = BrowserSort(field: field, ascending: first.order == .forward)
    }

    private func copyCID(_ cid: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cid, forType: .string)
        copiedCID = cid
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if copiedCID == cid {
                copiedCID = nil
            }
        }
    }
}

/// Isolates high-frequency `store.referenceProgress` observation from `BlobBrowserView.body`
/// so scan progress ticks do not re-filter or re-sort the file table.
private struct BlobReferenceProgressText: View {
    let store: BlobInventoryStore
    let visibleCount: Int

    var body: some View {
        if store.isScanningReferences {
            let progress = store.referenceProgress
            Text("\(progress.collectionsScanned) collections · \(progress.recordsScanned) records · \(progress.referencesFound) references")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        } else if !store.snapshot.referenceScanComplete && !store.snapshot.blobs.isEmpty && visibleCount > 0 {
            Text("Scan public records to find file types and sizes without downloading files.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

extension View {
    /// SwiftUI reports search text only while the field is being edited. Pressing
    /// the clear button of an unfocused field (VoiceOver and other accessibility
    /// clients) empties the box but leaves the binding, so results stay filtered.
    func searchClearButtonUpdatesBinding() -> some View {
        background(SearchClearInstaller().accessibilityHidden(true))
    }
}

private struct SearchClearInstaller: NSViewRepresentable {
    func makeNSView(context: Context) -> InstallerView { InstallerView() }
    func updateNSView(_ view: InstallerView, context: Context) { view.scheduleInstall() }

    final class InstallerView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self, name: NSWindow.didUpdateNotification, object: nil)
            guard let window else { return }
            // The toolbar search field can appear, or be replaced, after this view.
            NotificationCenter.default.addObserver(
                self, selector: #selector(install), name: NSWindow.didUpdateNotification, object: window
            )
            scheduleInstall()
        }

        func scheduleInstall() {
            DispatchQueue.main.async { [weak self] in self?.install() }
        }

        @objc private func install() {
            for case let item as NSSearchToolbarItem in window?.toolbar?.items ?? [] {
                SearchClearAction.install(on: item.searchField)
            }
        }
    }
}

/// Begins editing, as a mouse click does, before running the original clear action.
@MainActor
private final class SearchClearAction: NSObject {
    private static var key: UInt8 = 0
    private weak var field: NSSearchField?
    private weak var target: AnyObject?
    private let action: Selector

    private init(field: NSSearchField, target: AnyObject?, action: Selector) {
        self.field = field
        self.target = target
        self.action = action
    }

    static func install(on field: NSSearchField) {
        guard let button = (field.cell as? NSSearchFieldCell)?.cancelButtonCell,
              !(button.target is SearchClearAction), let action = button.action else { return }
        let proxy = SearchClearAction(field: field, target: button.target, action: action)
        // NSCell holds its target weakly, so the button cell has to retain the proxy.
        objc_setAssociatedObject(button, &key, proxy, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        button.target = proxy
        button.action = #selector(clear(_:))
    }

    @objc private func clear(_ sender: Any?) {
        if let field, field.currentEditor() == nil { field.window?.makeFirstResponder(field) }
        NSApp.sendAction(action, to: target, from: sender)
    }
}
