import Petrel
import SwiftUI

struct DriveAccountView: View {
    let account: AccountStore.Account
    let shared: Bool
    let session: BrowserSession
    let refreshToken: Int
    let library: DriveLibrary
    let queue: TransferQueue
    @Environment(AccountStore.self) private var accounts
    @Environment(DriveFinderController.self) private var finderController: DriveFinderController?
    @State private var address = ""
    @State private var owned = false
    @State private var managing: SpaceItem?
    @State private var forgetting: SpaceItem?
    @State private var deleting: SpaceItem?
    @State private var deletingBusy = false
    @State private var pendingMountRef: SpaceRef?
    @State private var summaries: [String: DriveShareSummary] = [:]
    @State private var lastRefreshToken: Int?
    @State private var resolvedHandles: [String: String] = [:]
    @State private var copiedSpaceURI: String?
    @State private var copiedSpaceResetToken = 0
    @State private var copiedOpenedAuthority = false
    @State private var copiedOpenedResetToken = 0
    @State private var copiedOpenedLink = false
    @State private var copiedOpenedLinkResetToken = 0
    private var source: BrowserSource { .account(did: account.id, destination: .sharedDrive) }
    private var opened: SpaceRef? {
        guard session.path?.source == source, let address = session.path?.driveShareURI else { return nil }
        return try? SpaceRef(uriString: address)
    }
    @State private var error: String?

    var body: some View {
        content
            .sheet(item: $managing) { space in
                DriveShareMembersView(
                    space: space,
                    account: account,
                    summary: summaries[space.ref.uriString()],
                    onDelete: {
                        await deleteShare(space, recordError: false)
                    }
                )
            }
            .alert("Forget this address on this Mac?", isPresented: Binding(
                get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }
            ), presenting: forgetting) { space in
                Button("Forget Address", role: .destructive) {
                    let list = accounts.spaceModel(for: account.id)
                    list.removeCustomSpace(space, accountDID: account.id)
                    Task { await list.load(account: account) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("This removes the saved address from Shared with Me and Spaces for this account. Server access and downloaded files stay unchanged. Your server may still list the copy.")
            }
            .alert("Delete this shared copy?", isPresented: Binding(
                get: { deleting != nil }, set: { if !$0 { deleting = nil } }
            ), presenting: deleting) { space in
                Button("Delete Copy", role: .destructive) {
                    Task { _ = await deleteShare(space) }
                }
                .disabled(deletingBusy)
                Button("Cancel", role: .cancel) {}
            } message: { space in
                let label = summaries[space.ref.uriString()]?.title ?? "Copy · \(space.skey.prefix(8))"
                Text("Delete “\(label)” from your server? Readers will lose access to this shared Space, while your original files and any local copies already saved by readers remain unaffected.")
            }
    }

    @ViewBuilder private var content: some View {
        if shared {
            if let opened, let storage = try? DriveSpaces(account: account).openShare(opened.uriString()) {
                let openedURI = opened.uriString()
                let openedTitle = summaries[openedURI]?.title
                let senderHandle = resolvedHandles[opened.spaceDID]
                VStack(spacing: 0) {
                    HStack(spacing: 10) {
                        Button(opened.spaceDID == account.id ? "Shared by Me" : "Shared with Me", systemImage: "chevron.left") {
                            error = nil
                            owned = opened.spaceDID == account.id
                            session.navigate(to: BrowserPath(source: source))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        HStack(spacing: 6) {
                            VStack(alignment: .leading, spacing: 2) {
                                if let openedTitle {
                                    Text(openedTitle)
                                        .font(.headline)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                if let senderHandle {
                                    Text("@\(senderHandle) · \(opened.spaceDID)")
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .textSelection(.enabled)
                                } else {
                                    Text(opened.spaceDID)
                                        .font(.system(openedTitle == nil ? .callout : .caption, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .textSelection(.enabled)
                                }
                            }
                            Button {
                                guard PasteboardHelper.copyString(openedURI) else { return }
                                copiedOpenedAuthority = true
                                copiedOpenedResetToken += 1
                            } label: {
                                Image(systemName: copiedOpenedAuthority ? "checkmark" : "doc.on.doc")
                                    .font(.caption)
                                    .foregroundStyle(copiedOpenedAuthority ? DriveTheme.encryptedGreen : .secondary)
                            }
                            .buttonStyle(.borderless)
                            .help(copiedOpenedAuthority ? "Copied Space address" : "Copy Space address")
                            .accessibilityLabel(copiedOpenedAuthority ? "Copied Space address" : "Copy Space address")
                            .task(id: copiedOpenedResetToken) {
                                guard copiedOpenedResetToken > 0 else { return }
                                try? await Task.sleep(for: .seconds(1.8))
                                if !Task.isCancelled {
                                    copiedOpenedAuthority = false
                                }
                            }
                        }

                        Spacer(minLength: 8)

                        Button(
                            copiedOpenedLink ? "Copied Link" : "Copy Link",
                            systemImage: copiedOpenedLink ? "checkmark" : "link"
                        ) {
                            let link = DriveShareLink.url(for: opened)?.absoluteString ?? openedURI
                            guard PasteboardHelper.copyString(link) else { return }
                            copiedOpenedLink = true
                            copiedOpenedLinkResetToken += 1
                        }
                        .controlSize(.small)
                        .foregroundStyle(copiedOpenedLink ? DriveTheme.encryptedGreen : .primary)
                        .help(copiedOpenedLink ? "Copied clickable share link" : "Copy clickable share link")
                        .task(id: copiedOpenedLinkResetToken) {
                            guard copiedOpenedLinkResetToken > 0 else { return }
                            try? await Task.sleep(for: .seconds(1.8))
                            if !Task.isCancelled {
                                copiedOpenedLink = false
                            }
                        }

                        if opened.spaceDID == account.id {
                            Button("Manage Access…", systemImage: "person.2") {
                                managing = SpaceItem(ref: opened, accountDID: account.id)
                            }
                            .controlSize(.small)
                            Button("Delete Copy…", systemImage: "trash", role: .destructive) {
                                deleting = SpaceItem(ref: opened, accountDID: account.id)
                            }
                            .controlSize(.small)
                            .disabled(deletingBusy)
                        } else {
                            Label("Read Only", systemImage: "eye")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(DriveTheme.subtleSurfaceFill, in: Capsule())
                                .overlay(Capsule().strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1))
                            DriveRememberAddress(space: SpaceItem(ref: opened, accountDID: account.id), storage: storage)
                                .id(openedURI)
                                .controlSize(.small)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(DriveTheme.workspaceCanvas)
                    Divider()
                    if let error {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(DriveTheme.destructiveRed)
                                .accessibilityHidden(true)
                            Text(error)
                                .font(.callout)
                                .foregroundStyle(DriveTheme.destructiveRed)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            Button("Dismiss", systemImage: "xmark") {
                                self.error = nil
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                            .help("Dismiss error")
                            .accessibilityLabel("Dismiss error")
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(DriveTheme.destructiveRed.opacity(0.08))
                        Divider()
                    }
                    DriveWorkspace(
                        session: session,
                        refreshToken: refreshToken,
                        storage: storage,
                        library: library,
                        queue: queue,
                        account: account,
                        readOnly: true,
                        onCatalogLoaded: { catalog in
                            let summary = DriveShareSummary(catalog: catalog, fallbackKey: opened.skey)
                            summaries[openedURI] = summary
                            let accountID = account.id
                            Task {
                                await DriveShareSummaryCache.shared.seed(summary, for: opened, accountDID: accountID)
                            }
                        }
                    )
                        .id(openedURI)
                }
                .task(id: openedURI) {
                    error = nil
                    if let cached = await DriveShareSummaryCache.shared.cachedSummary(for: opened, accountDID: account.id) {
                        summaries[openedURI] = cached
                    }
                    if let handle = await DriveHandleResolver.shared.resolveHandle(for: opened.spaceDID) {
                        resolvedHandles[opened.spaceDID] = handle
                    }
                }
            } else {
                shares
            }
        } else {
            DrivePersonalView(account: account, session: session, refreshToken: refreshToken, library: library, queue: queue)
        }
    }

    private var shares: some View {
        let list = accounts.spaceModel(for: account.id)
        let sharedSpaces = list.spaces.filter {
            $0.accountDID == account.id
                && $0.isOwnAuthority == owned
                && ($0.spaceType == SpaceDriveStorage.shareType || $0.spaceType == DriveSharedFolder.spaceType)
        }
        let saved = Set(SpaceListModel.loadCustomSpaceURIs(for: account.id))
        let trimmedAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let spaceSignature = sharedSpaces.map { $0.ref.uriString() }.joined(separator: "|")
        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(owned ? "Shared by Me" : "Shared with Me")
                        .font(.title2.bold())
                    Text(
                        owned
                            ? "Check who has access to each shared copy or encrypted folder. Changes to read-only copies stay separate from My Drive."
                            : "Open a share link or paste a Space address from the sender. Encrypted folders can be verified and mounted directly into My Drive."
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
                Spacer(minLength: 12)
                Picker("Copies", selection: $owned) {
                    Text("Shared with Me").tag(false)
                    Text("Shared by Me").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }

            if !owned {
                HStack(spacing: 8) {
                    TextField("Paste share link or Space address (at:space/…)", text: $address)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                        .onSubmit { open(address) }
                    Button("Open") { open(address) }
                        .buttonStyle(.borderedProminent)
                        .disabled(trimmedAddress.isEmpty)
                }
            }

            if let mountRef = pendingMountRef, !owned {
                DriveMountEncryptedFolderCard(
                    account: account,
                    spaceRef: mountRef,
                    library: library,
                    finderController: finderController,
                    onMounted: {
                        pendingMountRef = nil
                        address = ""
                        error = nil
                        session.navigate(to: BrowserPath(source: .account(did: account.id, destination: .drive)))
                    },
                    onDismiss: {
                        pendingMountRef = nil
                    }
                )
            }

            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(DriveTheme.destructiveRed)
            }

            Divider()

            if list.isLoading || deletingBusy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(deletingBusy ? "Deleting shared copy…" : "Loading shared items…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            if let problem = list.error {
                Text(problem)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if sharedSpaces.isEmpty && !list.isLoading {
                ContentUnavailableView(
                    owned ? "No Shared Folders or Copies" : "Nothing Shared with You Yet",
                    systemImage: "person.2",
                    description: Text(owned
                        ? "Share an encrypted folder or create a read-only copy from My Drive."
                        : "Open a share link from a collaborator or paste an encrypted folder Space address above.")
                )
            } else if !sharedSpaces.isEmpty {
                List(sharedSpaces) { space in
                    let uri = space.ref.uriString()
                    let isEncryptedFolder = space.spaceType == DriveSharedFolder.spaceType
                    let summary = summaries[uri]
                    let senderHandle = resolvedHandles[space.authorityDID]
                    let isCopied = copiedSpaceURI == uri
                    HStack(spacing: 12) {
                        Button { open(uri) } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "folder.badge.person.crop")
                                    .font(.title2)
                                    .foregroundStyle(DriveTheme.folderCyanGradient)
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(
                                            isEncryptedFolder
                                                ? "Encrypted Folder · \(space.skey.prefix(8))"
                                                : (owned
                                                    ? (summary?.title ?? "Copy · \(space.skey.prefix(8))")
                                                    : (summary?.title ?? senderHandle.map { "@\($0)" } ?? space.authorityDID))
                                        )
                                        .fontWeight(.medium)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        if isEncryptedFolder {
                                            Label("Labyrinth E2EE", systemImage: "lock.shield.fill")
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(DriveTheme.encryptedGreen)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1)
                                                .background(DriveTheme.encryptedGreen.opacity(0.13), in: Capsule())
                                        } else {
                                            Text(owned ? "Owner" : "Viewer")
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(owned ? Color.indigo : Color.secondary)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1)
                                                .background((owned ? Color.indigo : Color.secondary).opacity(0.13), in: Capsule())
                                        }
                                    }
                                    if owned {
                                        Text(isEncryptedFolder ? uri : (summary?.metadataLine ?? uri))
                                            .font((isEncryptedFolder || summary == nil) ? .system(.caption, design: .monospaced) : .caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                            .help(uri)
                                    } else {
                                        HStack(spacing: 6) {
                                            if let senderHandle {
                                                Text("@\(senderHandle)")
                                            } else {
                                                Text(space.authorityDID)
                                                    .font(.system(.caption, design: .monospaced))
                                            }
                                            if isEncryptedFolder {
                                                Text("·")
                                                Text("Encrypted Shared Folder")
                                            } else if let summary {
                                                Text("·")
                                                Text(summary.metadataLine)
                                            }
                                        }
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .help(uri)
                                    }
                                }
                                Spacer()
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)

                        if isEncryptedFolder && !owned {
                            Button("Mount…", systemImage: "externaldrive.badge.plus") {
                                pendingMountRef = space.ref
                                error = nil
                            }
                            .controlSize(.small)
                        }

                        Button(
                            isCopied ? "Copied" : (isEncryptedFolder ? "Copy Address" : "Copy Link"),
                            systemImage: isCopied ? "checkmark" : (isEncryptedFolder ? "doc.on.doc" : "link")
                        ) {
                            copyShareLink(for: space.ref)
                        }
                        .controlSize(.small)
                        .foregroundStyle(isCopied ? DriveTheme.encryptedGreen : .primary)
                        .help(isCopied ? "Copied" : (isEncryptedFolder ? "Copy Space address" : "Copy clickable share link"))

                        if owned && !isEncryptedFolder {
                            Button("Manage Access…") { managing = space }
                                .controlSize(.small)
                            Button("Delete Copy…", systemImage: "trash", role: .destructive) {
                                deleting = space
                            }
                            .labelStyle(.iconOnly)
                            .controlSize(.small)
                            .disabled(deletingBusy)
                            .help("Delete this shared copy")
                            .accessibilityLabel("Delete shared copy")
                        } else if !owned && saved.contains(uri) {
                            Button("Forget Address…", systemImage: "bookmark.slash") { forgetting = space }
                                .labelStyle(.iconOnly)
                                .controlSize(.small)
                                .help("Forget this saved address on this Mac")
                                .accessibilityLabel("Forget saved address")
                        }
                    }
                    .buttonStyle(.bordered)
                    .padding(.vertical, 5)
                }
                .listStyle(.inset)
            }
            Spacer(minLength: 0)
        }
        .padding(24)
        .background(DriveTheme.workspaceCanvas)
        .navigationTitle(owned ? "Shared by Me" : "Shared with Me")
        .task(id: refreshToken) {
            let isManualRefresh = lastRefreshToken != nil && lastRefreshToken != refreshToken
            lastRefreshToken = refreshToken
            if isManualRefresh {
                await DriveShareSummaryCache.shared.evictAll(for: account.id)
                summaries.removeAll()
            }
            await list.load(account: account)
            if isManualRefresh {
                let refreshedSpaces = list.spaces.filter {
                    $0.accountDID == account.id
                        && $0.isOwnAuthority == owned
                        && ($0.spaceType == SpaceDriveStorage.shareType || $0.spaceType == DriveSharedFolder.spaceType)
                }
                await loadShareMetadata(for: refreshedSpaces)
            }
        }
        .task(id: "\(owned)-\(spaceSignature)") {
            await loadShareMetadata(for: sharedSpaces)
        }
        .task(id: copiedSpaceResetToken) {
            guard copiedSpaceResetToken > 0 else { return }
            try? await Task.sleep(for: .seconds(1.8))
            if !Task.isCancelled {
                copiedSpaceURI = nil
            }
        }
    }

    @MainActor
    private func loadShareMetadata(for spaces: [SpaceItem]) async {
        let service = DriveSpaces(account: account)
        let uris = spaces.map { $0.ref.uriString() }
        let cached = await DriveShareSummaryCache.shared.cachedSummaries(for: uris, accountDID: account.id)
        for (uri, summary) in cached {
            summaries[uri] = summary
        }
        let foreignDIDs = spaces.filter { !$0.isOwnAuthority }.map(\.authorityDID)
        if !foreignDIDs.isEmpty {
            let handles = await DriveHandleResolver.shared.resolveHandles(for: foreignDIDs)
            for (did, handle) in handles {
                resolvedHandles[did] = handle
            }
        }
        let missing = spaces.filter {
            $0.spaceType == SpaceDriveStorage.shareType && summaries[$0.ref.uriString()] == nil
        }
        guard !missing.isEmpty else { return }
        let limit = DriveBlockRunner.defaultMaxConcurrency
        await withTaskGroup(of: (String, DriveShareSummary?).self) { group in
            var nextIndex = 0
            for _ in 0..<min(limit, missing.count) {
                let space = missing[nextIndex]
                nextIndex += 1
                group.addTask {
                    let summary = try? await service.shareSummary(for: space.ref)
                    return (space.ref.uriString(), summary)
                }
            }
            for await (uri, summary) in group {
                if let summary {
                    summaries[uri] = summary
                }
                if !Task.isCancelled, nextIndex < missing.count {
                    let space = missing[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        let summary = try? await service.shareSummary(for: space.ref)
                        return (space.ref.uriString(), summary)
                    }
                }
            }
        }
    }

    @MainActor
    private func deleteShare(_ space: SpaceItem, recordError: Bool = true) async -> String? {
        guard !deletingBusy else { return "A shared copy is already being deleted." }
        deletingBusy = true
        if recordError { error = nil }
        defer { deletingBusy = false }
        let list = accounts.spaceModel(for: account.id)
        do {
            try await DriveSpaces(account: account).deleteShare(space.ref)
            list.removeCustomSpace(space, accountDID: account.id)
            summaries.removeValue(forKey: space.ref.uriString())
            if managing?.id == space.id { managing = nil }
            if opened == space.ref {
                owned = true
                session.navigate(to: BrowserPath(source: source))
            }
            await list.load(account: account)
            return nil
        } catch {
            let message = DriveBrowser.describe(error)
            if recordError {
                self.error = message
            }
            return message
        }
    }

    private func copyShareLink(for ref: SpaceRef) {
        let uri = ref.uriString()
        let link = DriveShareLink.url(for: ref)?.absoluteString ?? uri
        guard PasteboardHelper.copyString(link) else { return }
        copiedSpaceURI = uri
        copiedSpaceResetToken += 1
    }

    private func open(_ uri: String) {
        guard let ref = DriveShareLink.parseSharedSpace(uri) else {
            self.error = "Enter a valid ATProtoDrive share link or at:space/ address."
            return
        }
        if ref.spaceType == DriveSharedFolder.spaceType {
            self.error = nil
            owned = false
            pendingMountRef = ref
            return
        }
        do {
            _ = try DriveSpaces(account: account).openShare(ref.uriString())
            self.error = nil
            pendingMountRef = nil
            if session.path?.source != source { session.navigate(to: BrowserPath(source: source)) }
            var path = BrowserPath(source: source)
            path.driveShareURI = ref.uriString()
            session.navigate(to: path)
        } catch {
            self.error = "Enter a valid ATProtoDrive share link or at:space/ address."
        }
    }
}

/// Finds which kind of drive the account has before showing it.
private struct DrivePersonalView: View {
    private struct Attempt: Equatable {
        var number = 0
        var refresh: Int
        var restart: Int
    }

    let account: AccountStore.Account
    let session: BrowserSession
    let refreshToken: Int
    let library: DriveLibrary
    let queue: TransferQueue
    @State private var found: (restart: Int, storage: any DriveCloudStorage)?
    @State private var problem: String?
    @State private var retries = 0

    private var restart: Int { library.restarts(account.id) }
    private var storage: (any DriveCloudStorage)? { found.flatMap { $0.restart == restart ? $0.storage : nil } }

    var body: some View {
        Group {
            if let storage = storage ?? library.openDrive(for: account) {
                DriveWorkspace(session: session, refreshToken: refreshToken, storage: storage, library: library,
                               queue: queue, account: account)
                    .id(restart)
            } else if let problem {
                DriveUnavailableView(
                    title: "Cannot Open My Drive",
                    error: problem,
                    account: account,
                    session: session,
                    onRetry: { retries += 1 }
                )
            } else {
                ProgressView("Opening My Drive…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: Attempt(number: retries, refresh: refreshToken, restart: restart)) {
            guard storage == nil else { return }
            problem = nil
            do {
                let drive = try await library.cloudDrive(for: account)
                found = (restart, drive)
            } catch is CancellationError {
            } catch { problem = DriveBrowser.describe(error) }
        }
    }
}

/// The ordinary Space list already knows how to persist addresses by account.
/// Check that the signed reader can open this Drive before remembering a link.
private struct DriveRememberAddress: View {
    let space: SpaceItem
    let storage: SpaceDriveStorage
    @Environment(AccountStore.self) private var accounts
    @State private var saving = false
    @State private var saved = false
    @State private var failed = false

    var body: some View {
        let list = accounts.spaceModel(for: space.accountDID)
        return Group {
            if saved || list.isCustomSpace(space, accountDID: space.accountDID) {
                Label("Address Saved", systemImage: "bookmark.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(DriveTheme.encryptedGreen)
            } else {
                Button(saving ? "Checking Access…" : "Save Address", systemImage: "bookmark") {
                    saving = true
                    Task {
                        defer { saving = false }
                        do {
                            try await list.openSpace(uriString: space.ref.uriString(), accountDID: space.accountDID,
                                                     credentialTransport: { [space, storage] ref in
                                                         guard ref == space.ref else { throw DriveError.invalidLocation }
                                                         _ = try await storage.load()
                                                         try Task.checkCancellation()
                                                     })
                            saved = true
                        } catch { failed = true }
                    }
                }
                .disabled(saving)
                .help("Save only this address in Shared with Me and Spaces for this account on this Mac")
            }
        }
        .alert("Could not save the address", isPresented: $failed) {
            Button("OK") {}
        } message: {
            Text("Drive could not confirm read access. Check the address and connection, then try again.")
        }
    }
}

private struct DriveShareMembersView: View {
    let space: SpaceItem
    let account: AccountStore.Account
    let summary: DriveShareSummary?
    let onDelete: @MainActor () async -> String?
    @Environment(\.dismiss) private var dismiss
    @State private var members: [SpaceMemberEntry]?
    @State private var handles: [String: String] = [:]
    @State private var selected: SpaceMemberEntry?
    @State private var confirmingDelete = false
    @State private var newReadersInput = ""
    @State private var suggestions: [DriveRecipientSuggestion] = []
    @State private var resolution: DriveReaderResolution?
    @State private var busy = false
    @State private var copiedLink = false
    @State private var copyResetToken = 0
    @State private var problem: String?

    private var existingDIDs: Set<String> {
        Set((members ?? []).map(\.did))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "person.2.fill")
                    .font(.title3)
                    .foregroundStyle(DriveTheme.systemAccent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Manage Copy Access")
                        .font(.title2.bold())
                    if let summary {
                        Text("\(summary.title) · \(summary.metadataLine)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer()
                if let members {
                    Text("\(members.count) \(members.count == 1 ? "reader" : "readers")")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }

            Text(space.ref.uriString())
                .font(.system(.caption, design: .monospaced))
                .padding(9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(DriveTheme.inputSurface, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                .overlay(RoundedRectangle(cornerRadius: DriveTheme.Radius.card).strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1))
                .textSelection(.enabled)

            Text("Removing a reader affects this copy only. They can keep files they already saved, and access already granted may last until their credential expires.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let problem {
                Text(problem)
                    .font(.callout)
                    .foregroundStyle(DriveTheme.destructiveRed)
                    .textSelection(.enabled)
            }

            // Add new read-only readers
            VStack(alignment: .leading, spacing: 8) {
                Text("Add Read-Only Readers")
                    .font(.headline)
                HStack(spacing: 8) {
                    TextField("Handles or DIDs, separated by commas", text: $newReadersInput)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: newReadersInput) {
                            resolution = nil
                            problem = nil
                        }
                        .onSubmit { submitAddReaders() }
                        .disabled(busy)
                    Button(resolution?.isValid == true ? "Add Readers" : "Check") {
                        submitAddReaders()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || newReadersInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if !suggestions.isEmpty, resolution == nil {
                    DriveRecipientSuggestionsView(suggestions: suggestions) { suggestion in
                        newReadersInput = DriveRecipientAutocomplete.applying(suggestion, to: newReadersInput)
                        suggestions = []
                    }
                }
                if let resolution {
                    if !resolution.isValid {
                        DriveReaderIssuesView(resolution: resolution)
                    } else if let readers = resolution.readers {
                        DriveReaderList(readers: readers)
                    }
                }
            }
            .task(id: "\(newReadersInput)|\(existingDIDs.count)") {
                let query = newReadersInput
                guard resolution == nil else {
                    suggestions = []
                    return
                }
                let active = DriveRecipientAutocomplete.activeQuery(in: query).query
                if active.count >= 2 {
                    do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
                }
                guard !Task.isCancelled else { return }
                let found = await DriveRecipientAutocomplete.suggest(
                    for: query,
                    accountDID: account.id,
                    excludedDIDs: existingDIDs,
                    limit: 5,
                    resolveHandle: { handle in
                        try await account.client.resolveHandleToDID(handle: handle)
                    }
                )
                guard !Task.isCancelled, query == newReadersInput else { return }
                suggestions = found
            }

            Divider()

            if let members {
                if members.isEmpty {
                    ContentUnavailableView(
                        "No Other Accounts Listed",
                        systemImage: "person.slash",
                        description: Text("Only your account currently has access to this shared copy.")
                    )
                    .frame(height: 140)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(members.enumerated()), id: \.element.id) { index, member in
                                let handle = handles[member.did]
                                if index > 0 {
                                    Divider()
                                }
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        if let handle {
                                            Text("@\(handle)")
                                                .fontWeight(.medium)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                                .textSelection(.enabled)
                                            Text(member.did)
                                                .font(.system(.caption, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                                .textSelection(.enabled)
                                        } else {
                                            Text(member.did)
                                                .font(.system(.callout, design: .monospaced))
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                                .textSelection(.enabled)
                                        }
                                        memberPermissionBadge(member)
                                    }
                                    Spacer()
                                    Button("Remove…", role: .destructive) { selected = member }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                        .disabled(busy)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                            }
                        }
                    }
                    .frame(height: min(CGFloat(members.count) * 66 + 8, 190))
                    .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                    .overlay(RoundedRectangle(cornerRadius: DriveTheme.Radius.card).strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1))
                }
            } else if busy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Checking current access…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 80)
            }

            Divider()

            HStack(spacing: 8) {
                Button(
                    copiedLink ? "Copied" : "Copy Link",
                    systemImage: copiedLink ? "checkmark" : "link"
                ) {
                    let link = DriveShareLink.url(for: space.ref)?.absoluteString ?? space.ref.uriString()
                    guard PasteboardHelper.copyString(link) else { return }
                    copiedLink = true
                    copyResetToken += 1
                }
                .foregroundStyle(copiedLink ? DriveTheme.encryptedGreen : .primary)
                .task(id: copyResetToken) {
                    guard copyResetToken > 0 else { return }
                    try? await Task.sleep(for: .seconds(1.8))
                    if !Task.isCancelled {
                        copiedLink = false
                    }
                }

                Button("Refresh", systemImage: "arrow.clockwise") { Task { await refresh() } }
                    .disabled(busy)

                Button("Delete Copy…", role: .destructive) { confirmingDelete = true }
                    .disabled(busy)

                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy)
            }
        }
        .padding(24)
        .frame(width: 560)
        .background(DriveTheme.workspaceCanvas)
        .interactiveDismissDisabled(busy)
        .task { await refresh() }
        .alert("Remove access to this copy?", isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } }),
               presenting: selected) { member in
            Button("Remove Access", role: .destructive) { Task { await refresh(removing: member.did) } }
            Button("Cancel", role: .cancel) {}
        } message: { member in
            let label = handles[member.did].map { "@\($0) (\(member.did))" } ?? member.did
            Text("Remove \(label) from this shared copy. Your own files stay in place.")
        }
        .alert("Delete this shared copy?", isPresented: $confirmingDelete) {
            Button("Delete Copy", role: .destructive) {
                Task {
                    busy = true
                    let failure = await onDelete()
                    busy = false
                    if let failure {
                        problem = failure
                    } else {
                        dismiss()
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Deleting this shared copy removes it from your server and ends access for all readers. Your original files and any local copies already saved by readers remain unaffected.")
        }
    }

    private func memberPermissionBadge(_ member: SpaceMemberEntry) -> some View {
        let (title, icon, tint): (String, String, Color) = if member.write {
            ("Editor (Read & Write)", "pencil", DriveTheme.systemAccent)
        } else if member.read {
            ("Viewer (Read Only)", "eye", .secondary)
        } else {
            ("No File Access", "slash.circle", DriveTheme.conflictAmber)
        }
        return Label(title, systemImage: icon)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(tint.opacity(0.13), in: Capsule())
    }

    private func submitAddReaders() {
        let input = newReadersInput
        if let readers = resolution?.readers {
            Task { await add(readers) }
        } else {
            Task { await checkNewReaders(input) }
        }
    }

    @MainActor
    private func checkNewReaders(_ input: String) async {
        guard !busy else { return }
        busy = true
        problem = nil
        suggestions = []
        defer { busy = false }
        do {
            let service = DriveSpaces(account: account)
            let checked = try await service.resolveReadersDetailed(input, existingDIDs: existingDIDs)
            guard input == newReadersInput else { return }
            resolution = checked
        } catch is CancellationError {
        } catch {
            problem = DriveBrowser.describe(error)
        }
    }

    @MainActor
    private func add(_ readers: DriveReaders) async {
        guard !busy else { return }
        busy = true
        problem = nil
        defer { busy = false }
        do {
            let updated = try await DriveSpaces(account: account).addReaders(readers, to: space.ref)
            DriveRecentContactsStore.record(readers: readers.people, for: account.id)
            members = updated
            newReadersInput = ""
            resolution = nil
            suggestions = []
            await resolveMemberHandles(updated)
        } catch is CancellationError {
        } catch {
            problem = "Could not confirm updated access. Refresh to check the server. " + DriveBrowser.describe(error)
        }
    }

    @MainActor private func refresh(removing id: String? = nil) async {
        guard !busy else { return }
        busy = true
        problem = nil
        defer { busy = false }
        do {
            let access = try DriveSpaces(account: account).access(to: space.ref)
            let updated: [SpaceMemberEntry]
            if let id { updated = try await access.revoke(id) }
            else { updated = try await access.members() }
            members = updated
            await resolveMemberHandles(updated)
        } catch is CancellationError {}
        catch {
            members = nil
            problem = "Could not confirm current access. Refresh to check the server. " + DriveBrowser.describe(error)
        }
    }

    @MainActor
    private func resolveMemberHandles(_ list: [SpaceMemberEntry]) async {
        let resolved = await DriveHandleResolver.shared.resolveHandles(for: list.map(\.did))
        for (did, handle) in resolved {
            handles[did] = handle
        }
    }
}

// MARK: - Inline Mount Encrypted Folder Verification Card

/// Verifies a `blue.catbird.drive.folder` Space's signed `folderKey` record, checks owner TOFU pin +
/// Safety Number, lets the recipient pick a My Drive destination and Finder sync option, and mounts
/// the live encrypted folder into `DriveV3Storage`.
private struct DriveMountEncryptedFolderCard: View {
    private struct VerifiedFolder {
        let keyVersion: Int
        let role: DriveSharedRole
        let memberCount: Int
        let ownerHandle: String?
        let ownerPublicKey: DriveSharingPublicKey
        let localIdentity: DriveSharingIdentity
        let keyChangedWarning: Bool
    }

    private struct DestinationOption: Identifiable, Hashable {
        let id: UUID?
        let label: String
    }

    let account: AccountStore.Account
    let spaceRef: SpaceRef
    let library: DriveLibrary
    let finderController: DriveFinderController?
    let onMounted: () -> Void
    let onDismiss: () -> Void

    @State private var verifying = true
    @State private var needsSharingIdentity = false
    @State private var enablingIdentity = false
    @State private var verified: VerifiedFolder?
    @State private var folderName = ""
    @State private var destinations: [DestinationOption] = [DestinationOption(id: nil, label: "My Drive")]
    @State private var selectedParentID: UUID?
    @State private var syncInFinder = true
    @State private var confirmedKeyChange = false
    @State private var showingSafetyNumber = false
    @State private var mounting = false
    @State private var error: String?

    private var canMount: Bool {
        guard let verified, !mounting, !verifying else { return false }
        if verified.keyChangedWarning && !confirmedKeyChange { return false }
        return !folderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "folder.badge.person.crop")
                    .font(.title2)
                    .foregroundStyle(DriveTheme.folderCyanGradient)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Mount Encrypted Folder")
                        .font(.headline)
                    Text(spaceRef.uriString())
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                Spacer(minLength: 8)
                if let verified {
                    Label("Labyrinth E2EE · Key v\(verified.keyVersion)", systemImage: "lock.shield.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(DriveTheme.encryptedGreen)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(DriveTheme.encryptedGreen.opacity(0.13), in: Capsule())
                }
                Button("Dismiss", systemImage: "xmark") {
                    onDismiss()
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .disabled(mounting || enablingIdentity)
            }

            if verifying {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Verifying owner signature and folder key…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else if needsSharingIdentity {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Enable Encrypted Folder Sharing on this account to unwrap the folder key and mount this Space.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Button(enablingIdentity ? "Enabling…" : "Enable Sharing Identity") {
                            Task { await enableIdentityAndRetry() }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(enablingIdentity)
                        if enablingIdentity {
                            ProgressView().controlSize(.small)
                        }
                    }
                }
            } else if let verified {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                    GridRow {
                        Text("Owner")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            Text(verified.ownerHandle.map { "@\($0)" } ?? spaceRef.spaceDID)
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Button("Safety Number…") {
                                showingSafetyNumber = true
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                        }
                    }
                    GridRow {
                        Text("Your role")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            DriveSharedRoleBadge(role: verified.role)
                            Text("\(verified.memberCount) \(verified.memberCount == 1 ? "member" : "members")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    GridRow {
                        Text("Folder name")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        TextField("Shared Folder", text: $folderName)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 280)
                            .disabled(mounting)
                    }
                    GridRow {
                        Text("Mount inside")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 14) {
                            Picker("Mount inside", selection: $selectedParentID) {
                                ForEach(destinations) { option in
                                    Text(option.label).tag(option.id)
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: 220)
                            .disabled(mounting)

                            Toggle("Sync in Finder", isOn: $syncInFinder)
                                .toggleStyle(.checkbox)
                                .disabled(mounting)
                        }
                    }
                }

                if verified.keyChangedWarning {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(DriveTheme.conflictAmber)
                        Text("Owner’s sharing key changed since first seen. Compare Safety Numbers before mounting.")
                            .font(.caption)
                            .foregroundStyle(DriveTheme.conflictAmber)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Toggle("Confirm new key", isOn: $confirmedKeyChange)
                            .toggleStyle(.checkbox)
                            .font(.caption)
                    }
                    .padding(8)
                    .background(DriveTheme.conflictAmber.opacity(0.10), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control))
                }

                HStack(spacing: 10) {
                    if mounting {
                        ProgressView("Mounting folder…").controlSize(.small)
                    }
                    Spacer()
                    Button("Cancel") { onDismiss() }
                        .disabled(mounting)
                    Button("Mount into My Drive") {
                        Task { await mountFolder(verified) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canMount)
                }
            }

            if let error {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(DriveTheme.destructiveRed)
                        .padding(.top, 2)
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(DriveTheme.destructiveRed)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(14)
        .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
        )
        .task(id: spaceRef.uriString()) {
            await verifySpace()
        }
        .sheet(isPresented: $showingSafetyNumber) {
            if let verified {
                DriveSafetyNumberSheet(
                    localDID: account.id,
                    localKey: verified.localIdentity.publicKey,
                    remoteDID: spaceRef.spaceDID,
                    remoteHandle: verified.ownerHandle,
                    remoteKey: verified.ownerPublicKey
                ) {
                    confirmedKeyChange = true
                    showingSafetyNumber = false
                }
            }
        }
    }

    @MainActor
    private func verifySpace() async {
        verifying = true
        needsSharingIdentity = false
        verified = nil
        error = nil
        confirmedKeyChange = false
        defer { verifying = false }

        do {
            guard let v3 = try await library.cloudDrive(for: account) as? DriveV3Storage else {
                error = "Mounting encrypted shared folders requires a Labyrinth Storage v3 My Drive."
                return
            }
            let keys = try await v3.store.keys()
            let identity = try keys.sharingIdentity()
            let host = DriveSharedPetrelHost(account: account)
            let service = DriveSharedFolderService(host: host)

            if try await service.fetchSharingKey(for: account.id) == nil {
                needsSharingIdentity = true
                return
            }

            let ownerPublicKey: DriveSharingPublicKey
            if spaceRef.spaceDID == account.id {
                ownerPublicKey = identity.publicKey
            } else if let fetched = try await service.fetchSharingKey(for: spaceRef.spaceDID) {
                ownerPublicKey = fetched
            } else {
                throw DriveError.notConfigured
            }

            var pinStore = try await v3.loadPinStore()
            let (pinResult, _) = try pinStore.evaluate(did: spaceRef.spaceDID, observedKey: ownerPublicKey, keys: keys)
            let keyChanged: Bool
            if case .keyChanged = pinResult { keyChanged = true } else { keyChanged = false }

            let listed = try await host.listRecords(in: spaceRef, repo: spaceRef.spaceDID, kind: .folderKey)
            var records: [Int: DriveFolderKeyRecord] = [:]
            for entry in listed {
                guard let raw = entry.record else { continue }
                let (parsed, _) = try DriveFolderKeyRecord.fromRecord(raw, key: entry.key)
                records[parsed.keyVersion] = parsed
            }
            let chain = try DriveFolderKeyRecord.unwrapKeyChain(
                records: records,
                for: account.id,
                identity: identity,
                ownerPublicKey: ownerPublicKey,
                spaceURI: spaceRef.uriString()
            )
            guard let role = chain.latestMemberList.role(for: account.id) else {
                throw DriveError.wrongPolicy
            }

            let ownerHandle = await DriveHandleResolver.shared.resolveHandle(for: spaceRef.spaceDID)
            if folderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                folderName = ownerHandle.map { "\($0) Shared Folder" } ?? "Shared Folder"
            }

            // Populate My Drive destination picker excluding mounted shared folders and their descendants.
            if let catalog = try? await v3.load() {
                destinations = Self.buildDestinationOptions(from: catalog)
            } else {
                destinations = [DestinationOption(id: nil, label: "My Drive")]
            }

            verified = VerifiedFolder(
                keyVersion: chain.latestVersion,
                role: role,
                memberCount: chain.latestMemberList.members.count,
                ownerHandle: ownerHandle,
                ownerPublicKey: ownerPublicKey,
                localIdentity: identity,
                keyChangedWarning: keyChanged
            )
        } catch is CancellationError {
            return
        } catch {
            self.error = DriveBrowser.describe(error)
        }
    }

    @MainActor
    private func enableIdentityAndRetry() async {
        enablingIdentity = true
        error = nil
        defer { enablingIdentity = false }
        do {
            guard let v3 = try await library.cloudDrive(for: account) as? DriveV3Storage else {
                error = "Mounting encrypted shared folders requires a Labyrinth Storage v3 My Drive."
                return
            }
            let keys = try await v3.store.keys()
            let service = DriveSharedFolderService(host: DriveSharedPetrelHost(account: account))
            _ = try await service.enableSharing(for: account.id, driveKeys: keys)
            await verifySpace()
        } catch is CancellationError {
            return
        } catch {
            self.error = DriveBrowser.describe(error)
        }
    }

    @MainActor
    private func mountFolder(_ verified: VerifiedFolder) async {
        mounting = true
        error = nil
        defer { mounting = false }

        do {
            guard let v3 = try await library.cloudDrive(for: account) as? DriveV3Storage else {
                error = "Mounting encrypted shared folders requires a Labyrinth Storage v3 My Drive."
                return
            }
            let keys = try await v3.store.keys()
            var pinStore = try await v3.loadPinStore()
            if verified.keyChangedWarning {
                let sealed = try pinStore.confirmChangedKey(
                    for: spaceRef.spaceDID,
                    newKey: verified.ownerPublicKey,
                    keys: keys
                )
                try await v3.savePin(sealed, updating: pinStore)
            } else {
                let (_, sealed) = try pinStore.evaluate(
                    did: spaceRef.spaceDID,
                    observedKey: verified.ownerPublicKey,
                    keys: keys
                )
                if let sealed {
                    try await v3.savePin(sealed, updating: pinStore)
                }
            }

            let mount = DriveSharedMount(
                spaceURI: spaceRef.uriString(),
                ownerDID: spaceRef.spaceDID,
                latestKeyVersion: verified.keyVersion,
                role: verified.role,
                memberCount: verified.memberCount,
                isEncrypted: true
            )
            _ = try await v3.mountSharedFolder(
                name: folderName,
                parent: selectedParentID,
                mount: mount
            )
            library.changed(account.id)
            if syncInFinder, let finderController, !finderController.isAccountMountedInFinder(account.id) {
                await finderController.setAccountFinderEnabled(true, account: account)
            }
            onMounted()
        } catch is CancellationError {
            return
        } catch {
            self.error = DriveBrowser.describe(error)
        }
    }

    private static func buildDestinationOptions(from catalog: DriveCatalog) -> [DestinationOption] {
        var options = [DestinationOption(id: nil, label: "My Drive")]
        let regularFolders = catalog.items.values
            .filter { item in
                guard item.kind == .folder, item.trashedAt == nil else { return false }
                var cursor = item.parent
                var steps = 0
                while let parentID = cursor, steps <= DriveFormat.maximumDepth + 2 {
                    if catalog.items[parentID]?.kind == .shared { return false }
                    cursor = catalog.items[parentID]?.parent
                    steps += 1
                }
                return true
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        for folder in regularFolders {
            options.append(DestinationOption(id: folder.id, label: "My Drive / \(folder.name)"))
        }
        return options
    }
}
