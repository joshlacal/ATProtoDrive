import SwiftUI

extension EnvironmentValues {
    @Entry var publicBlobPayloadService = BlobPayloadService()
    @Entry var publicBlobThumbnailCache = PublicBlobThumbnailCache()
}

public struct MainWindowView: View {
    @Bindable var session: BrowserSession
    let publicRepositoryStore: PublicRepositoryStore
    let recentRepositoryStore: RecentRepositoryStore
    @AppStorage(BrowserPreferences.showDeveloperToolsKey) private var showDeveloperTools = false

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
        .onChange(of: showDeveloperTools) { _, isEnabled in
            session.reconcileDeveloperToolsVisibility(showDeveloperTools: isEnabled)
        }
        .sheet(isPresented: $bindableSession.isLocationPickerPresented) {
            BrowserLocationPicker(session: session, recentRepositoryStore: recentRepositoryStore)
        }
    }

    private var inspectorContent: some View {
        Group {
            if case .account(_, .spaces) = session.selectedSource {
                if let inspection = session.inspectedSpaceRecord {
                    RecordInspectorView(
                        record: inspection.record,
                        commit: inspection.commit,
                        space: inspection.space,
                        repo: inspection.repo,
                        account: inspection.account,
                        model: inspection.model
                    )
                    .id(inspection.record.id)
                } else {
                    RecordInspectorView(record: nil)
                }
            } else if let locator = session.inspectedFile,
               let store = publicRepositoryStore.blobStore(for: locator.scope),
               let blob = store.blob(for: locator) {
                FileReferenceInspector(
                    blob: blob, references: store.references(to: locator),
                    session: session, store: publicRepositoryStore
                )
                .environment(store)
                .environment(session)
                .id(blob.locator)
            } else {
                BrowserInspectorView(
                    references: Array(session.selectedReferences.values),
                    primaryRecord: session.primarySelection.flatMap(publicRepositoryStore.record(for:)),
                    referenceScanComplete: session.currentRepositoryScope.flatMap {
                        publicRepositoryStore.blobStore(for: $0)
                    }?.snapshot.referenceScanComplete ?? false,
                    onOpenBlob: { cid in
                        guard let scope = session.currentRepositoryScope else { return }
                        Task {
                            await PublicRepositoryOpenCoordinator.openBlob(
                                cid: cid,
                                in: scope,
                                store: publicRepositoryStore,
                                session: session
                            )
                        }
                    }
                )
            }
        }
    }
}

private struct FileReferenceInspector: View {
    @Environment(\.publicBlobPayloadService) private var payloadService
    let blob: BlobDescriptor
    let references: [BlobReferenceOccurrence]
    let session: BrowserSession
    let store: PublicRepositoryStore

    private struct Target: Identifiable {
        let id: RecordLocator
    }

    @State private var target: Target?

    var body: some View {
        BlobInspectorView(blob: blob, references: references, payloadService: payloadService) { record in
            guard session.currentRepositoryScope == record.scope else { return }
            target = Target(id: record)
        }
        .sheet(item: $target) { link in
            ReferencedRecordSheet(locator: link.id, store: store, openCollection: {
                target = nil
                Task {
                    guard session.currentRepositoryScope == link.id.scope,
                          session.inspectedFile == blob.locator else { return }
                    let opened = await PublicRepositoryOpenCoordinator.openCollection(
                        link.id.collection, store: store, session: session
                    )
                    if opened, store.record(for: .record(link.id)) != nil {
                        session.replaceSelection(with: [.record(link.id)])
                    }
                }
            }, openBlob: { cid in
                target = nil
                Task {
                    await PublicRepositoryOpenCoordinator.openBlob(
                        cid: cid,
                        in: link.id.scope,
                        store: store,
                        session: session
                    )
                }
            })
        }
    }
}

private struct ReferencedRecordSheet: View {
    let locator: RecordLocator
    let store: PublicRepositoryStore
    let openCollection: () -> Void
    let openBlob: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var row: RecordRow?
    @State private var failure: BrowserFailure?
    @State private var attempt = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Referenced Record", systemImage: "doc.text")
                    .font(.headline)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding()
            Divider()
            Group {
                if let row {
                    BrowserInspectorView(
                        reference: .record(locator), record: row,
                        referenceScanComplete: store.blobStore(for: locator.scope)?.snapshot.referenceScanComplete ?? false,
                        onOpenBlob: openBlob
                    )
                } else if let failure {
                    ContentUnavailableView {
                        Label("Couldn’t open this record", systemImage: "doc.badge.ellipsis")
                    } description: {
                        Text(failure.localizedDescription)
                    } actions: {
                        Button("Try Again") {
                            self.failure = nil
                            attempt += 1
                        }
                    }
                } else {
                    ProgressView("Loading record…")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                Text(locator.collection)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("Open Collection", action: openCollection)
                    .disabled(store.state.snapshot?.collections.contains(locator.collection) != true)
            }
            .padding()
        }
        .frame(width: 520, height: 510)
        .task(id: attempt) {
            do {
                row = try await store.referencedRecord(locator)
            } catch is CancellationError {
                if !Task.isCancelled { dismiss() }
            } catch {
                failure = BrowserFailure.normalize(error)
            }
        }
    }
}

private struct BrowserLocationPicker: View {
    let session: BrowserSession
    let recentRepositoryStore: RecentRepositoryStore
    @Environment(AccountStore.self) private var accountStore
    @AppStorage(BrowserPreferences.showDeveloperToolsKey) private var showDeveloperTools = false

    var body: some View {
        let connected = accountStore.accounts.map { SidebarAccountSummary(did: $0.id, handle: $0.handle) }
        let connectedIDs = Set(connected.map(\.did))
        let reconnectRequired = accountStore.reconnectRequiredAccounts
            .filter { !connectedIDs.contains($0.id) }
            .map { SidebarAccountSummary(did: $0.id, handle: $0.handle, needsReconnect: true) }
        let accounts = connected + reconnectRequired
        let locations = DriveSidebarProjection.rows(
            accounts: accounts,
            openedRepositories: session.openedPublicRepositories + recentRepositoryStore.entries,
            showDeveloperTools: showDeveloperTools || session.forceDeveloperTools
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
        .onKeyPress(.upArrow) { move(-1); return .handled }
        .onKeyPress(.downArrow) { move(1); return .handled }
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

    private func move(_ offset: Int) {
        let matches = DriveSidebarProjection.matching(rows, query: query)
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
