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
        .overlay {
            if session.isLocationPickerPresented {
                OmniLocationPaletteOverlay(
                    session: session,
                    publicRepositoryStore: publicRepositoryStore,
                    recentRepositoryStore: recentRepositoryStore
                )
            }
        }
        .animation(.easeOut(duration: 0.14), value: session.isLocationPickerPresented)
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
