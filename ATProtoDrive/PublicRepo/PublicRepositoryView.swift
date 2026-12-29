import SwiftUI

public struct CollectionRow: Identifiable, Hashable, Sendable {
    public var id: String { reference.stableID }
    public let nsid: String
    public let title: String
    public let reference: ResourceReference

    public init(nsid: String, title: String, reference: ResourceReference) {
        self.nsid = nsid
        self.title = title
        self.reference = reference
    }
}

public enum KnownCollectionNames {
    private static let titles = [
        "app.bsky.feed.post": "Posts",
        "app.bsky.actor.profile": "Profile"
    ]
    public static func title(for nsid: String) -> String? { titles[nsid] }
}

public enum PublicRepositoryPresentation {
    public static func collections(_ description: RepositoryDescription) -> [CollectionRow] {
        description.collections.map { nsid in
            CollectionRow(
                nsid: nsid,
                title: KnownCollectionNames.title(for: nsid) ?? nsid,
                reference: .collection(
                    scope: description.repository.scope,
                    collection: nsid
                )
            )
        }
    }
}

@MainActor
public enum PublicRepositoryOpenCoordinator {
    public static func open(
        _ target: RepositoryTarget,
        store: PublicRepositoryStore,
        session: BrowserSession,
        recents: RecentRepositoryStore,
        selectedSource: BrowserSource? = nil
    ) async {
        await store.open(target: target)
        guard !Task.isCancelled, store.target == target,
              case .loaded(let description) = store.state else { return }
        let source = selectedSource ?? .openedPublicRepository(did: description.repository.did)
        session.selectSource(source)
        session.navigate(to: BrowserPath(
            source: source,
            components: [.repository(description.repository.scope)]
        ))
        let sourceAccountDID: String?
        if case .connectedAccount(let did) = target { sourceAccountDID = did }
        else { sourceAccountDID = nil }
        let summary = OpenedRepositorySummary(
            did: description.repository.did,
            handle: description.repository.handle,
            pdsURL: description.repository.pdsURL,
            sourceAccountDID: sourceAccountDID,
            lastOpenedAt: .now
        )
        session.rememberOpenedRepository(summary)
        await recents.remember(summary)
    }

    @discardableResult
    public static func openCollection(
        _ collection: String,
        store: PublicRepositoryStore,
        session: BrowserSession
    ) async -> Bool {
        let originalPath = session.path
        guard let description = store.state.snapshot,
              description.collections.contains(collection),
              let originalSource = session.selectedSource else { return false }
        guard await store.loadCollection(collection) != nil,
              !Task.isCancelled,
              session.selectedSource == originalSource,
              session.path == originalPath,
              store.state.snapshot?.repository.scope == description.repository.scope else { return false }
        let source: BrowserSource
        if case .account(let did, .publicBlobs) = originalSource {
            source = .account(did: did, destination: .publicRecords)
        } else { source = originalSource }
        session.navigate(to: BrowserPath(
            source: source,
            components: [
                .repository(description.repository.scope),
                .collection(scope: description.repository.scope, collection: collection)
            ]
        ))
        return true
    }

    @discardableResult
    public static func openBlob(
        cid: String,
        in scope: RepositoryScope,
        store: PublicRepositoryStore,
        session: BrowserSession
    ) async -> Bool {
        guard let description = store.state.snapshot,
              description.repository.scope == scope else { return false }
        let originalSource = session.selectedSource ?? .openedPublicRepository(did: description.repository.did)
        let targetSource: BrowserSource
        if case .account(let did, _) = originalSource {
            targetSource = .account(did: did, destination: .publicBlobs)
        } else {
            targetSource = originalSource
        }
        let targetPath = BrowserPath(
            source: targetSource,
            components: [.repository(scope)],
            repositoryDestination: .files
        )
        session.navigate(to: targetPath)

        guard let blobStore = store.blobStore(for: scope) else { return false }
        if case .idle = blobStore.loadState {
            await blobStore.reload()
        }
        guard !Task.isCancelled,
              session.path == targetPath,
              store.state.snapshot?.repository.scope == scope else { return false }

        let locator = BlobLocator(scope: scope, cid: cid)
        if let blob = blobStore.blob(for: locator), !session.searchQuery.matches(blob: blob) {
            session.searchPublicFiles("")
        }
        session.replaceSelection(with: [.blob(locator)])
        session.isInspectorPresented = true
        return blobStore.blob(for: locator) != nil
    }

    public static func restorePreviousTarget(
        _ previousTarget: RepositoryTarget?,
        store: PublicRepositoryStore,
        session: BrowserSession
    ) async {
        guard let previousTarget else { return }
        await store.open(target: previousTarget)
        if case .loaded(let description) = store.state,
           let path = session.path, path.components.count >= 2,
           case .collection(_, let collection) = path.components[1],
           description.collections.contains(collection) {
            _ = await store.loadCollection(collection)
        }
    }
}

public struct BrowserBreadcrumbView: View {
    @Bindable var session: BrowserSession
    let repository: ResolvedRepository
    let currentCollection: String?

    public init(session: BrowserSession, repository: ResolvedRepository, currentCollection: String? = nil) {
        self.session = session
        self.repository = repository
        self.currentCollection = currentCollection
    }

    public var body: some View {
        HStack(spacing: 6) {
            Button {
                guard let source = session.selectedSource else { return }
                session.navigate(to: BrowserPath(
                    source: source,
                    components: [.repository(repository.scope)]
                ))
            } label: {
                Text(repository.handle ?? repository.did)
                    .fontWeight(.medium)
            }
            .buttonStyle(.plain)

            Image(systemName: "chevron.right")
                .font(.caption2)
                .foregroundStyle(.secondary)

            Button {
                guard let source = session.selectedSource else { return }
                session.navigate(to: BrowserPath(
                    source: source,
                    components: [.repository(repository.scope)]
                ))
            } label: {
                Text("Public Records")
            }
            .buttonStyle(.plain)

            if let currentCollection {
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                Button {
                    // Current collection segment
                } label: {
                    Text(KnownCollectionNames.title(for: currentCollection) ?? currentCollection)
                        .fontWeight(.medium)
                }
                .buttonStyle(.plain)
            }

            Spacer()
        }
        .font(.callout)
        .padding(.horizontal, DriveTheme.Spacing.toolbarHorizontal)
        .padding(.vertical, 6)
        .background(DriveTheme.workspaceCanvas)
    }
}

public struct PublicRepositoryHeaderView: View {
    public let repository: ResolvedRepository
    public var onNewRecord: (() -> Void)?

    public init(repository: ResolvedRepository, onNewRecord: (() -> Void)? = nil) {
        self.repository = repository
        self.onNewRecord = onNewRecord
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "server.rack")
                    .font(.title2)
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(repository.handle ?? repository.did)
                        .font(.headline)
                    Text(repository.did)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Spacer()
                if let onNewRecord {
                    Button {
                        onNewRecord()
                    } label: {
                        Label("New Record", systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .help("Create a new record in this public repository")
                }
                Text("PDS: \(repository.pdsURL.host() ?? repository.pdsURL.absoluteString)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.quaternary)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }

            if repository.handleIsCorrect == false {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("Handle verification mismatch: declared handle may not resolve to this DID.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                .padding(.top, 2)
            }
        }
        .padding(12)
        .background(DriveTheme.workspaceCanvas)
        .overlay(
            Rectangle()
                .frame(height: 1)
                .foregroundStyle(DriveTheme.hairlineDivider),
            alignment: .bottom
        )
    }
}

public struct PublicRepositoryView: View {
    private struct InlineCreateContext {
        let repository: ResolvedRepository
        let defaultCollection: String?
        let studioSession: RecordStudioSession
    }

    @Bindable var session: BrowserSession
    let store: PublicRepositoryStore
    let owningAccount: AccountStore.Account?
    let mutationService: PublicRecordMutationService
    @State private var inlineCreateContext: InlineCreateContext?
    @State private var copiedNSID: String?

    public init(
        session: BrowserSession,
        store: PublicRepositoryStore,
        owningAccount: AccountStore.Account? = nil,
        mutationService: PublicRecordMutationService = PublicRecordMutationService()
    ) {
        self.session = session
        self.store = store
        self.owningAccount = owningAccount
        self.mutationService = mutationService
    }

    private func writableAccount(for repository: ResolvedRepository) -> AccountStore.Account? {
        guard let owningAccount,
              PublicRecordPresentation.isWriteEnabled(
                  repository: repository,
                  owningAccount: owningAccount
              ) else {
            return nil
        }
        return owningAccount
    }

    private func setInlineCreateContext(_ newContext: InlineCreateContext?) {
        if let previous = inlineCreateContext?.studioSession,
           previous !== newContext?.studioSession {
            session.unregisterActiveStudio(previous)
        }
        inlineCreateContext = newContext
        if let newStudio = newContext?.studioSession {
            session.registerActiveStudio(newStudio) {
                self.setInlineCreateContext(nil)
            }
        }
    }

    public var body: some View {
        BrowserTableShell(state: store.state, retry: {
            Task { await store.refresh() }
        }) { description in
            let canWrite = writableAccount(for: description.repository) != nil
            if let createContext = inlineCreateContext,
               let account = writableAccount(for: createContext.repository) {
                RecordDocumentStudio(
                    session: createContext.studioSession,
                    backend: .publicRepository(
                        repository: createContext.repository,
                        account: account,
                        mutationService: mutationService,
                        onRefreshRequested: {
                            await store.refresh()
                        }
                    ),
                    backTitle: "Public Records",
                    onSaved: { result in
                        await store.refresh()
                        if let recordStore = store.recordStore(for: result.collection) {
                            await recordStore.refresh()
                        }
                    },
                    onClose: {
                        setInlineCreateContext(nil)
                    }
                )
            } else {
                VStack(spacing: 0) {
                    PublicRepositoryToolbar(
                        session: session,
                        repository: description.repository,
                        destination: .records
                    ) {
                        if canWrite {
                            Button {
                                setInlineCreateContext(InlineCreateContext(
                                    repository: description.repository,
                                    defaultCollection: nil,
                                    studioSession: .forCreating(defaultCollection: nil)
                                ))
                            } label: {
                                Label("New Record", systemImage: "plus")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .help("Create a new record in this public repository")
                        }
                    }

                    if description.repository.handleIsCorrect == false {
                        InlineErrorBanner(
                            message: "Handle verification mismatch: the declared handle may not resolve to this DID."
                        )
                    }

                    let rows = PublicRepositoryPresentation.collections(description)
                    if rows.isEmpty {
                        ContentUnavailableView {
                            Label("No Collections", systemImage: "folder")
                        } description: {
                            Text("This repository does not list any public record collections yet.")
                        } actions: {
                            if canWrite {
                                Button {
                                    setInlineCreateContext(InlineCreateContext(
                                        repository: description.repository,
                                        defaultCollection: nil,
                                        studioSession: .forCreating(defaultCollection: nil)
                                    ))
                                } label: {
                                    Label("New Record", systemImage: "plus")
                                }
                                .buttonStyle(.borderedProminent)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(DriveTheme.workspaceCanvas)
                    } else {
                        Table(rows, selection: Binding(
                            get: { session.primarySelectionID },
                            set: { selectedID in
                                if let selectedID, let row = rows.first(where: { $0.id == selectedID }) {
                                    session.replaceSelection(with: [row.reference])
                                } else {
                                    session.replaceSelection(with: [])
                                }
                            }
                        )) {
                            TableColumn("Collection") { row in
                                HStack(spacing: 9) {
                                    Image(systemName: "folder.fill")
                                        .font(.system(size: 16))
                                        .foregroundStyle(DriveTheme.folderCyanGradient)
                                    Text(row.title)
                                        .fontWeight(row.title != row.nsid ? .medium : .regular)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                .frame(minHeight: 34)
                            }
                            TableColumn("NSID") { row in
                                Text(row.nsid)
                                    .foregroundStyle(.secondary)
                                    .font(.system(.caption, design: .monospaced))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(row.nsid)
                            }
                            TableColumn("Action") { row in
                                Button("Open") {
                                    Task {
                                        await PublicRepositoryOpenCoordinator.openCollection(
                                            row.nsid,
                                            store: store,
                                            session: session
                                        )
                                    }
                                }
                                .buttonStyle(.borderless)
                                .foregroundStyle(DriveTheme.systemAccent)
                            }
                            .width(min: 60, ideal: 72, max: 84)
                        }
                        .tableStyle(.inset(alternatesRowBackgrounds: false))
                        .contextMenu(forSelectionType: String.self) { selection in
                            if let selectedID = selection.first,
                               let row = rows.first(where: { $0.id == selectedID }) {
                                Button("Open Collection", systemImage: "folder") {
                                    Task {
                                        await PublicRepositoryOpenCoordinator.openCollection(
                                            row.nsid,
                                            store: store,
                                            session: session
                                        )
                                    }
                                }
                                if canWrite {
                                    Button("New Record in \(row.title)", systemImage: "plus") {
                                        setInlineCreateContext(InlineCreateContext(
                                            repository: description.repository,
                                            defaultCollection: row.nsid,
                                            studioSession: .forCreating(defaultCollection: row.nsid)
                                        ))
                                    }
                                }
                                Divider()
                                Button("Copy NSID", systemImage: "doc.on.doc") {
                                    #if os(macOS)
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(row.nsid, forType: .string)
                                    copiedNSID = row.nsid
                                    let target = row.nsid
                                    Task {
                                        try? await Task.sleep(for: .seconds(1.5))
                                        if copiedNSID == target {
                                            copiedNSID = nil
                                        }
                                    }
                                    #endif
                                }
                            }
                        } primaryAction: { selection in
                            if let selectedID = selection.first,
                               let row = rows.first(where: { $0.id == selectedID }) {
                                Task {
                                    await PublicRepositoryOpenCoordinator.openCollection(
                                        row.nsid,
                                        store: store,
                                        session: session
                                    )
                                }
                            }
                        }
                    }

                    Rectangle()
                        .fill(DriveTheme.hairlineDivider)
                        .frame(height: 1)
                        .accessibilityHidden(true)
                    HStack(spacing: 10) {
                        Text(rows.count == 1 ? "1 collection" : "\(rows.count) collections")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        if copiedNSID != nil {
                            Rectangle()
                                .fill(DriveTheme.hairlineDivider)
                                .frame(width: 1, height: 14)
                                .accessibilityHidden(true)
                            Label("NSID Copied", systemImage: "checkmark")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(DriveTheme.encryptedGreen)
                        }
                        Spacer(minLength: 0)
                        if let host = description.repository.pdsURL.host(), !host.isEmpty {
                            Text(host)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .padding(.horizontal, DriveTheme.Spacing.toolbarHorizontal)
                    .padding(.vertical, 8)
                    .background(DriveTheme.workspaceCanvas)
                }
            }
        }
        .onDisappear {
            if let activeStudio = inlineCreateContext?.studioSession {
                session.unregisterActiveStudio(activeStudio)
            }
        }
    }
}
