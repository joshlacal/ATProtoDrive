import AppKit
import SwiftUI

private enum DefaultPublicBlobEnvironment {
    static let payloadService = BlobPayloadService()
    static let thumbnailCache = PublicBlobThumbnailCache()
}

extension EnvironmentValues {
    @Entry var publicBlobPayloadService = DefaultPublicBlobEnvironment.payloadService
    @Entry var publicBlobThumbnailCache = DefaultPublicBlobEnvironment.thumbnailCache
}

public struct MainWindowView: View {
    @Bindable var session: BrowserSession
    let publicRepositoryStore: PublicRepositoryStore
    let recentRepositoryStore: RecentRepositoryStore
    @AppStorage(BrowserPreferences.showDeveloperToolsKey) private var showDeveloperTools = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(AccountStore.self) private var accountStore: AccountStore?
    @Environment(DriveLibrary.self) private var driveLibrary: DriveLibrary?
    @Environment(TransferQueue.self) private var transferQueue: TransferQueue?

    public init(
        session: BrowserSession,
        publicRepositoryStore: PublicRepositoryStore,
        recentRepositoryStore: RecentRepositoryStore
    ) {
        self.session = session
        self.publicRepositoryStore = publicRepositoryStore
        self.recentRepositoryStore = recentRepositoryStore
    }

    private var showsSecondaryInspector: Bool {
        session.isInspectorPresented && session.supportsInspector && session.selectedSource?.isDrive != true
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
            if showsSecondaryInspector {
                Rectangle()
                    .fill(DriveTheme.hairlineDivider)
                    .frame(width: 1)
                    .accessibilityHidden(true)
                inspectorContent
                    .frame(width: 350)
                    .frame(maxHeight: .infinity)
                    .background(DriveTheme.workspaceCanvas)
                    .transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity))
            }
        }
        .focusedSceneValue(\.browserSession, session)
        .onAppear {
            attachSidebarTransferRouterIfNeeded()
        }
        .onChange(of: showDeveloperTools) { _, isEnabled in
            session.reconcileDeveloperToolsVisibility(showDeveloperTools: isEnabled)
        }
        .overlay(alignment: .bottom) {
            if let notice = session.transferNotice {
                transferNoticePill(notice)
                    .padding(.bottom, 16)
                    .padding(.horizontal, 20)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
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
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: session.isLocationPickerPresented)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: showsSecondaryInspector)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: session.transferNotice?.id)
    }

    private func attachSidebarTransferRouterIfNeeded() {
        guard session.sidebarTransferRouter == nil,
              let accountStore,
              let driveLibrary,
              let transferQueue else { return }
        session.sidebarTransferRouter = DriveSidebarTransferRouter(
            session: session,
            library: driveLibrary,
            accountStore: accountStore,
            queue: transferQueue
        )
    }

    @ViewBuilder
    private func transferNoticePill(_ notice: BrowserTransferNotice) -> some View {
        HStack(spacing: 8) {
            switch notice.tone {
            case .inProgress:
                ProgressView()
                    .controlSize(.small)
            case .success:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(DriveTheme.encryptedGreen)
            case .warning:
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(DriveTheme.conflictAmber)
            case .error:
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(DriveTheme.destructiveRed)
            }
            Text(notice.message)
                .font(.callout)
                .lineLimit(2)
                .truncationMode(.middle)
            if let actionTitle = notice.actionTitle, let action = notice.action {
                Button(actionTitle) {
                    session.performTransferNoticeAction(action)
                }
                .buttonStyle(.plain)
                .font(.callout.weight(.medium))
                .foregroundStyle(DriveTheme.systemAccent)
                .fixedSize()
            }
            Button {
                session.dismissTransferNotice()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Dismiss")
            .accessibilityLabel("Dismiss notice")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.tile))
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.tile)
                .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.14), radius: 10, y: 4)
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

@MainActor
private enum InspectorNavigationCoordinator {
    static func openCollection(
        _ locator: RecordLocator,
        stack: InspectorReferenceStack,
        store: PublicRepositoryStore,
        session: BrowserSession
    ) {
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
    }

    static func openInStudio(
        _ locator: RecordLocator,
        stack: InspectorReferenceStack,
        store: PublicRepositoryStore,
        session: BrowserSession
    ) {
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
    }

    static func openBlob(
        cid: String,
        scope: RepositoryScope,
        stack: InspectorReferenceStack?,
        store: PublicRepositoryStore,
        session: BrowserSession
    ) {
        session.requestStudioNavigation(
            prompt: "You have unsaved changes in this record draft. Discard your edits and open this blob?",
            confirmTitle: "Discard & Leave"
        ) {
            stack?.popToRoot()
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
                    InspectorNavigationCoordinator.openCollection(locator, stack: stack, store: store, session: session)
                },
                onOpenInStudio: { locator in
                    InspectorNavigationCoordinator.openInStudio(locator, stack: stack, store: store, session: session)
                },
                onOpenBlob: { cid, scope in
                    InspectorNavigationCoordinator.openBlob(cid: cid, scope: scope, stack: stack, store: store, session: session)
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
                    InspectorNavigationCoordinator.openCollection(locator, stack: stack, store: store, session: session)
                },
                onOpenInStudio: { locator in
                    InspectorNavigationCoordinator.openInStudio(locator, stack: stack, store: store, session: session)
                },
                onOpenBlob: { cid, scope in
                    InspectorNavigationCoordinator.openBlob(cid: cid, scope: scope, stack: stack, store: store, session: session)
                }
            )
        } else {
            BrowserInspectorView(
                references: references,
                primaryRecord: primaryRecord,
                referenceScanComplete: referenceScanComplete,
                onOpenBlob: { cid in
                    guard let scope = session.currentRepositoryScope else { return }
                    InspectorNavigationCoordinator.openBlob(cid: cid, scope: scope, stack: nil, store: store, session: session)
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
    @State private var isBackHovered = false
    @State private var copiedURI = false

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
                        .foregroundStyle(isBackHovered ? .primary : .secondary)
                        .frame(width: 24, height: 24)
                        .background(
                            isBackHovered ? DriveTheme.hoverFill : .clear,
                            in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .onHover { isBackHovered = $0 }
                .help("Back to previous item")
                .accessibilityLabel("Back")

                ScrollView(.horizontal) {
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
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                .scrollIndicators(.hidden)

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(activeLocator?.uri ?? item.uri, forType: .string)
                    copiedURI = true
                    let targetID = item.id
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        if item.id == targetID {
                            copiedURI = false
                        }
                    }
                } label: {
                    Image(systemName: copiedURI ? "checkmark" : "link")
                        .font(.caption)
                        .foregroundStyle(copiedURI ? DriveTheme.encryptedGreen : .secondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help(copiedURI ? "Copied AT URI" : "Copy referenced AT URI")
                .accessibilityLabel("Copy referenced AT URI")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(DriveTheme.subtleSurfaceFill)

            Rectangle()
                .fill(DriveTheme.hairlineDivider)
                .frame(height: 1)
                .accessibilityHidden(true)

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
            .background(DriveTheme.workspaceCanvas)

            if let locator = activeLocator, canOpenInCurrentRepo {
                Rectangle()
                    .fill(DriveTheme.hairlineDivider)
                    .frame(height: 1)
                    .accessibilityHidden(true)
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
                .background(DriveTheme.subtleSurfaceFill)
            }
        }
        .onExitCommand {
            stack.pop()
        }
        .task(id: "\(item.id)-\(attempt)") {
            resolvedRow = nil
            resolvedLocator = item.locator
            failure = nil
            copiedURI = false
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
