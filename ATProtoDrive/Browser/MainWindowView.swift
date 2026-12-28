import SwiftUI

extension EnvironmentValues {
    @Entry var publicBlobPayloadService = BlobPayloadService()
    @Entry var publicBlobThumbnailCache = PublicBlobThumbnailCache()
}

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
                RecordReferenceInspector(
                    references: Array(session.selectedReferences.values),
                    primaryRecord: session.primarySelection.flatMap(publicRepositoryStore.record(for:)),
                    referenceScanComplete: session.currentRepositoryScope.flatMap {
                        publicRepositoryStore.blobStore(for: $0)
                    }?.snapshot.referenceScanComplete ?? false,
                    session: session,
                    store: publicRepositoryStore
                )
                .id(session.primarySelectionID ?? "empty-record-inspector")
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

    @State private var stack = InspectorReferenceStack(rootTitle: "Blob")

    var body: some View {
        if let active = stack.current {
            InlineReferencedRecordInspector(
                stack: stack,
                item: active,
                store: store,
                session: session,
                onOpenCollection: { locator in
                    session.requestStudioNavigation(
                        prompt: "You have unsaved changes in this record draft. Discard your edits and open \(locator.collection)?",
                        confirmTitle: "Discard & Leave"
                    ) {
                        stack.popToRoot()
                        Task {
                            guard session.currentRepositoryScope == locator.scope else { return }
                            let opened = await PublicRepositoryOpenCoordinator.openCollection(
                                locator.collection, store: store, session: session
                            )
                            if opened, store.record(for: .record(locator)) != nil {
                                session.replaceSelection(with: [.record(locator)])
                            }
                        }
                    }
                },
                onOpenInStudio: { locator in
                    let isSameRecord = session.activeStudioSession?.recordURI == locator.uri
                    let prompt = isSameRecord
                        ? "You have unsaved changes in this record draft. Discard your edits and reload \(locator.rkey)?"
                        : "You have unsaved changes in this record draft. Discard your edits and switch to \(locator.rkey)?"
                    let confirmTitle = isSameRecord ? "Discard & Reload" : "Discard & Switch"
                    session.requestStudioNavigation(prompt: prompt, confirmTitle: confirmTitle) {
                        stack.popToRoot()
                        Task {
                            guard session.currentRepositoryScope == locator.scope else { return }
                            let opened = await PublicRepositoryOpenCoordinator.openCollection(
                                locator.collection, store: store, session: session
                            )
                            if opened {
                                session.replaceSelection(with: [.record(locator)])
                                session.pendingStudioRecord = locator
                            }
                        }
                    }
                },
                onOpenBlob: { cid, scope in
                    session.requestStudioNavigation(
                        prompt: "You have unsaved changes in this record draft. Discard your edits and open this blob?",
                        confirmTitle: "Discard & Leave"
                    ) {
                        stack.popToRoot()
                        Task {
                            await PublicRepositoryOpenCoordinator.openBlob(
                                cid: cid,
                                in: scope,
                                store: store,
                                session: session
                            )
                        }
                    }
                }
            )
        } else {
            BlobInspectorView(blob: blob, references: references, payloadService: payloadService) { record in
                guard session.currentRepositoryScope == record.scope else { return }
                stack.push(
                    InspectorReferenceItem(
                        title: "Referenced Record",
                        uri: record.uri,
                        locator: record
                    )
                )
            }
        }
    }
}

private struct RecordReferenceInspector: View {
    let references: [ResourceReference]
    let primaryRecord: RecordRow?
    let referenceScanComplete: Bool
    let session: BrowserSession
    let store: PublicRepositoryStore

    @State private var stack = InspectorReferenceStack(rootTitle: "Record")

    var body: some View {
        if let active = stack.current {
            InlineReferencedRecordInspector(
                stack: stack,
                item: active,
                store: store,
                session: session,
                onOpenCollection: { locator in
                    session.requestStudioNavigation(
                        prompt: "You have unsaved changes in this record draft. Discard your edits and open \(locator.collection)?",
                        confirmTitle: "Discard & Leave"
                    ) {
                        stack.popToRoot()
                        Task {
                            guard session.currentRepositoryScope == locator.scope else { return }
                            let opened = await PublicRepositoryOpenCoordinator.openCollection(
                                locator.collection, store: store, session: session
                            )
                            if opened, store.record(for: .record(locator)) != nil {
                                session.replaceSelection(with: [.record(locator)])
                            }
                        }
                    }
                },
                onOpenInStudio: { locator in
                    let isSameRecord = session.activeStudioSession?.recordURI == locator.uri
                    let prompt = isSameRecord
                        ? "You have unsaved changes in this record draft. Discard your edits and reload \(locator.rkey)?"
                        : "You have unsaved changes in this record draft. Discard your edits and switch to \(locator.rkey)?"
                    let confirmTitle = isSameRecord ? "Discard & Reload" : "Discard & Switch"
                    session.requestStudioNavigation(prompt: prompt, confirmTitle: confirmTitle) {
                        stack.popToRoot()
                        Task {
                            guard session.currentRepositoryScope == locator.scope else { return }
                            let opened = await PublicRepositoryOpenCoordinator.openCollection(
                                locator.collection, store: store, session: session
                            )
                            if opened {
                                session.replaceSelection(with: [.record(locator)])
                                session.pendingStudioRecord = locator
                            }
                        }
                    }
                },
                onOpenBlob: { cid, scope in
                    session.requestStudioNavigation(
                        prompt: "You have unsaved changes in this record draft. Discard your edits and open this blob?",
                        confirmTitle: "Discard & Leave"
                    ) {
                        stack.popToRoot()
                        Task {
                            await PublicRepositoryOpenCoordinator.openBlob(
                                cid: cid,
                                in: scope,
                                store: store,
                                session: session
                            )
                        }
                    }
                }
            )
        } else {
            BrowserInspectorView(
                references: references,
                primaryRecord: primaryRecord,
                referenceScanComplete: referenceScanComplete,
                onOpenBlob: { cid in
                    guard let scope = session.currentRepositoryScope else { return }
                    session.requestStudioNavigation(
                        prompt: "You have unsaved changes in this record draft. Discard your edits and open this blob?",
                        confirmTitle: "Discard & Leave"
                    ) {
                        Task {
                            await PublicRepositoryOpenCoordinator.openBlob(
                                cid: cid,
                                in: scope,
                                store: store,
                                session: session
                            )
                        }
                    }
                },
                onOpenATURI: { uri in
                    let title = ParsedATURI.parse(uri)?.collection == "app.bsky.feed.post"
                        ? "Referenced Reply"
                        : "Referenced Record"
                    stack.push(InspectorReferenceItem(title: title, uri: uri, locator: nil))
                }
            )
        }
    }
}

private struct InlineReferencedRecordInspector: View {
    @Bindable var stack: InspectorReferenceStack
    let item: InspectorReferenceItem
    let store: PublicRepositoryStore
    let session: BrowserSession
    let onOpenCollection: (RecordLocator) -> Void
    let onOpenInStudio: (RecordLocator) -> Void
    let onOpenBlob: (String, RepositoryScope) -> Void

    @State private var resolvedRow: RecordRow?
    @State private var resolvedLocator: RecordLocator?
    @State private var failure: BrowserFailure?
    @State private var attempt = 0

    private var activeLocator: RecordLocator? {
        resolvedLocator ?? item.locator
    }

    private var canOpenInCurrentRepo: Bool {
        guard let locator = activeLocator,
              let snapshot = store.state.snapshot else {
            return false
        }
        return locator.scope == snapshot.repository.scope
            && snapshot.collections.contains(locator.collection)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Compact breadcrumb trail inside the 350pt inspector pane
            HStack(spacing: 6) {
                Button {
                    stack.pop()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Back")

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(Array(stack.breadcrumbs.enumerated()), id: \.offset) { index, crumb in
                            if index > 0 {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            if index < stack.breadcrumbs.count - 1 {
                                Button(crumb) {
                                    stack.popTo(index: index)
                                }
                                .buttonStyle(.plain)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            } else {
                                Text(crumb)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.quaternary.opacity(0.2))

            Divider()

            Group {
                if let row = resolvedRow, let locator = activeLocator {
                    BrowserInspectorView(
                        reference: .record(locator),
                        record: row,
                        referenceScanComplete: store.blobStore(for: locator.scope)?.snapshot.referenceScanComplete ?? false,
                        onOpenBlob: { cid in
                            onOpenBlob(cid, locator.scope)
                        },
                        onOpenATURI: { nestedURI in
                            let title = ParsedATURI.parse(nestedURI)?.collection == "app.bsky.feed.post"
                                ? "Referenced Reply"
                                : "Referenced Record"
                            stack.push(InspectorReferenceItem(title: title, uri: nestedURI, locator: nil))
                        }
                    )
                } else if let failure {
                    ContentUnavailableView {
                        Label("Couldn’t load referenced record", systemImage: "doc.badge.ellipsis")
                    } description: {
                        Text(failure.localizedDescription)
                    } actions: {
                        Button("Try Again") {
                            self.failure = nil
                            attempt += 1
                        }
                        .buttonStyle(.bordered)
                    }
                } else {
                    ProgressView("Loading record…")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let locator = activeLocator, canOpenInCurrentRepo {
                Divider()
                HStack(spacing: 8) {
                    Button("Open Collection") {
                        onOpenCollection(locator)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Spacer(minLength: 0)

                    Button("Open in Studio") {
                        onOpenInStudio(locator)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(.quaternary.opacity(0.18))
            }
        }
        .task(id: "\(item.id)-\(attempt)") {
            resolvedRow = nil
            resolvedLocator = item.locator
            failure = nil
            do {
                if let locator = item.locator {
                    resolvedRow = try await store.referencedRecord(locator)
                    resolvedLocator = locator
                } else {
                    let fetched = try await store.referencedRecord(uri: item.uri)
                    resolvedRow = fetched.row
                    resolvedLocator = fetched.locator
                }
            } catch is CancellationError {
                return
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
