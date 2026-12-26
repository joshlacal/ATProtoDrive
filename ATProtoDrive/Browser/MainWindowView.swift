import SwiftUI
public struct MainWindowView: View {
    @Bindable var session: BrowserSession
    let publicRepositoryStore: PublicRepositoryStore
    let recentRepositoryStore: RecentRepositoryStore

    public init(
        session: BrowserSession,
        publicRepositoryStore: PublicRepositoryStore,
        recentRepositoryStore: RecentRepositoryStore
    ) {
        self.session = session
        self.publicRepositoryStore = publicRepositoryStore
        self.recentRepositoryStore = recentRepositoryStore
    }

    public var body: some View {
        @Bindable var bindableSession = session
        HStack(spacing: 0) {
            NavigationSplitView(columnVisibility: $bindableSession.columnVisibility) {
                DriveSidebarView(session: bindableSession, recentRepositoryStore: recentRepositoryStore)
                    .navigationSplitViewColumnWidth(min: 190, ideal: 230, max: 300)
            } detail: {
                ContentBrowserView(
                    session: bindableSession,
                    publicRepositoryStore: publicRepositoryStore,
                    recentRepositoryStore: recentRepositoryStore
                )
            }
            if session.isInspectorPresented, session.supportsInspector, session.selectedSource?.isDrive != true {
                Divider()
                inspectorContent
                    .frame(width: 350)
                    .frame(maxHeight: .infinity)
            }
        }
        .focusedSceneValue(\.browserSession, session)
        .sheet(isPresented: $bindableSession.isLocationPickerPresented) {
            BrowserLocationPicker(session: session, recentRepositoryStore: recentRepositoryStore)
        }
    }

    private var inspectorContent: some View {
        Group {
            if session.selectedReferences.count == 1,
               case .blob(let locator) = session.primarySelection,
               let store = publicRepositoryStore.blobStore(for: locator.scope),
               let blob = store.blob(for: locator) {
                BlobInspectorView(blob: blob, references: store.references(to: locator)) { record in
                    Task {
                        guard session.currentRepositoryScope == record.scope else { return }
                        let opened = await PublicRepositoryOpenCoordinator.openCollection(
                            record.collection, store: publicRepositoryStore, session: session
                        )
                        if opened, publicRepositoryStore.record(for: .record(record)) != nil {
                            session.replaceSelection(with: [.record(record)])
                        }
                    }
                }
                .id(blob.locator)
            } else {
                BrowserInspectorView(
                    references: Array(session.selectedReferences.values),
                    primaryRecord: session.primarySelection.flatMap(publicRepositoryStore.record(for:)),
                    referenceScanComplete: session.currentRepositoryScope.flatMap {
                        publicRepositoryStore.blobStore(for: $0)
                    }?.snapshot.referenceScanComplete ?? false
                )
            }
        }
    }
}

private struct BrowserLocationPicker: View {
    let session: BrowserSession
    let recentRepositoryStore: RecentRepositoryStore
    @Environment(AccountStore.self) private var accountStore

    var body: some View {
        let accounts = accountStore.accounts.map { SidebarAccountSummary(did: $0.id, handle: $0.handle) }
        let locations = DriveSidebarProjection.rows(
            accounts: accounts,
            openedRepositories: session.openedPublicRepositories + recentRepositoryStore.entries
        )
        BrowserLocationList(rows: locations, current: session.selectedSource) { source in
            session.isLocationPickerPresented = false
            session.goToLocation(source)
        }
    }
}

struct BrowserLocationList: View {
    let rows: [DriveSidebarRow]
    let current: BrowserSource?
    let open: (BrowserSource) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var searching: Bool
    @State private var query = ""
    @State private var highlighted: BrowserSource?

    var body: some View {
        let matches = DriveSidebarProjection.matching(rows, query: query)
        let selected = matches.first { $0.source == highlighted } ?? matches.first
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Go to a location, account, or repository", text: $query)
                    .textFieldStyle(.plain)
                    .focused($searching)
                    .onSubmit { openHighlightedLocation() }
                    .onKeyPress(.upArrow) { move(-1, in: matches); return .handled }
                    .onKeyPress(.downArrow) { move(1, in: matches); return .handled }
                    .onChange(of: query) { highlighted = nil }
                    .accessibilityLabel("Go to Location")
                    .accessibilityHint("Use the arrow keys to choose a location and Return to open it.")
                if !query.isEmpty {
                    Button {
                        query = ""
                        searching = true
                    } label: {
                        Label("Clear Search", systemImage: "xmark.circle.fill")
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            }
            .font(.title3)
            .padding(.horizontal, 18)
            .frame(height: 54)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(matches) { row in
                            locationButton(row, selected: row.source == selected?.source)
                                .id(row.source)
                        }
                    }
                    .padding(8)
                }
                .onChange(of: selected?.source) { _, source in
                    if let source { proxy.scrollTo(source) }
                }
                .overlay {
                    if matches.isEmpty {
                        ContentUnavailableView("No Locations Found", systemImage: "magnifyingglass",
                                               description: Text("Try an account handle or a sidebar name."))
                    }
                }
            }
            .frame(height: 320)
            Divider()
            HStack(spacing: 12) {
                Text("↑ ↓  Navigate")
                Text("↩  Open")
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 18)
            .frame(height: 44)
        }
        .frame(width: 500)
        .onAppear { searching = true }
    }

    // SwiftUI can retain the text field's submit action while editing.
    // Read the live query and highlight when Return arrives.
    private func openHighlightedLocation() {
        let matches = DriveSidebarProjection.matching(rows, query: query)
        if let selected = matches.first(where: { $0.source == highlighted }) ?? matches.first {
            open(selected.source)
        }
    }

    private func move(_ offset: Int, in matches: [DriveSidebarRow]) {
        guard !matches.isEmpty else { return }
        let index = matches.firstIndex { $0.source == highlighted } ?? 0
        highlighted = matches[min(max(index + offset, 0), matches.count - 1)].source
    }

    private func locationButton(_ row: DriveSidebarRow, selected: Bool) -> some View {
        Button {
            open(row.source)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: row.symbolName)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 20)
                Text(row.title).fontWeight(.medium)
                if row.source == current {
                    Image(systemName: "checkmark")
                        .font(.caption.bold())
                        .accessibilityLabel("Current location")
                }
                Spacer(minLength: 8)
                Text(row.locationName).foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 12)
            .frame(minHeight: 38)
            .contentShape(Rectangle())
            .background(Color.accentColor.opacity(selected ? 0.14 : 0), in: .rect(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .help(row.accountDID ?? row.subtitle ?? row.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
