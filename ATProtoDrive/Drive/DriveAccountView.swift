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
    @State private var address = ""
    @State private var owned = false
    @State private var managing: SpaceItem?
    @State private var forgetting: SpaceItem?
    @State private var deleting: SpaceItem?
    @State private var deletingBusy = false
    @State private var summaries: [String: DriveShareSummary] = [:]
    @State private var resolvedHandles: [String: String] = [:]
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
                        await deleteShare(space)
                    }
                )
            }
            .alert("Forget this saved share?", isPresented: Binding(
                get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }
            ), presenting: forgetting) { space in
                Button("Forget Address", role: .destructive) {
                    let list = accounts.spaceModel(for: account.id)
                    Task {
                        await list.forgetShareBookmark(space, account: account)
                        await list.load(account: account)
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("This removes the saved share from your account’s synced bookmarks and Spaces list. Server access and downloaded files stay unchanged. Your server may still list the copy.")
            }
            .alert("Delete this shared copy?", isPresented: Binding(
                get: { deleting != nil }, set: { if !$0 { deleting = nil } }
            ), presenting: deleting) { space in
                Button("Delete Copy", role: .destructive) {
                    Task { await deleteShare(space) }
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
                            owned = opened.spaceDID == account.id
                            session.navigate(to: BrowserPath(source: source))
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            if let openedTitle {
                                Text(openedTitle).font(.headline).lineLimit(1)
                            }
                            if let senderHandle {
                                Text("@\(senderHandle) · \(opened.spaceDID)")
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                    .textSelection(.enabled)
                            } else {
                                Text(opened.spaceDID).font(openedTitle == nil ? .body : .caption)
                                    .foregroundStyle(.secondary).lineLimit(1).textSelection(.enabled)
                            }
                        }
                        Spacer()
                        Button("Copy Link", systemImage: "link") {
                            let link = DriveShareLink.url(for: opened)?.absoluteString ?? openedURI
                            _ = PasteboardHelper.copyString(link)
                        }
                        if opened.spaceDID == account.id {
                            Button("Manage Access…", systemImage: "person.2") {
                                managing = SpaceItem(ref: opened, accountDID: account.id)
                            }
                            Button("Delete Copy…", systemImage: "trash", role: .destructive) {
                                deleting = SpaceItem(ref: opened, accountDID: account.id)
                            }
                        } else {
                            Label("Read only", systemImage: "eye")
                            DriveRememberAddress(
                                space: SpaceItem(ref: opened, accountDID: account.id),
                                account: account,
                                storage: storage
                            )
                            .id(openedURI)
                        }
                    }
                    .padding(12)
                    Divider()
                    DriveWorkspace(session: session, refreshToken: refreshToken, storage: storage, library: library,
                                   queue: queue, account: account, readOnly: true)
                        .id(openedURI)
                }
                .task(id: openedURI) {
                    if let handle = await DriveHandleResolver.shared.resolveHandle(for: opened.spaceDID) {
                        resolvedHandles[opened.spaceDID] = handle
                    }
                    if summaries[openedURI] == nil,
                       let summary = try? await DriveSpaces(account: account).shareSummary(for: opened) {
                        summaries[openedURI] = summary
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
        let sharedSpaces = list.spaces.filter { $0.accountDID == account.id && $0.isOwnAuthority == owned && $0.spaceType == SpaceDriveStorage.shareType }
        let saved = Set(SpaceListModel.loadCustomSpaceURIs(for: account.id))
        let spaceSignature = sharedSpaces.map { $0.ref.uriString() }.joined(separator: "|")
        return VStack(alignment: .leading, spacing: 14) {
            Picker("Copies", selection: $owned) {
                Text("Shared with Me").tag(false)
                Text("Shared by Me").tag(true)
            }.pickerStyle(.segmented).labelsHidden().fixedSize()
            if owned {
                Text("Manage shared copies").font(.title2.bold())
                Text("Check who has access to each copy, add or remove readers, or delete a shared copy. Changes to your original files stay private.")
                    .foregroundStyle(.secondary)
            } else {
                Text("Open a shared copy").font(.title2.bold())
                Text("Open a share link or paste a Space address from the sender. Saved shares sync through your personal Space across your Macs.")
                    .foregroundStyle(.secondary)
                HStack {
                    TextField("blue.catbird.atprotodrive://share?uri=… or at:space/…", text: $address)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { open(address) }
                    Button("Open") { open(address) }.buttonStyle(.borderedProminent).disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            Divider()
            if list.isLoading || deletingBusy { ProgressView().controlSize(.small) }
            if let problem = list.error { Text(problem).foregroundStyle(.secondary).textSelection(.enabled) }
            if sharedSpaces.isEmpty {
                ContentUnavailableView("No shared copies", systemImage: "person.2",
                                       description: Text(owned ? "Select files in your drive and choose Share a Copy." : "Open a share link from a sender or paste its address above."))
            } else {
                List(sharedSpaces) { space in
                    let uri = space.ref.uriString()
                    let summary = summaries[uri]
                    let senderHandle = resolvedHandles[space.authorityDID]
                    HStack(spacing: 12) {
                        Button { open(uri) } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "folder.badge.person.crop").font(.title2).foregroundStyle(.tint)
                                VStack(alignment: .leading, spacing: 3) {
                                    if owned {
                                        Text(summary?.title ?? "Copy · \(space.skey.prefix(8))")
                                            .fontWeight(.medium).lineLimit(1)
                                        Text(summary?.metadataLine ?? uri)
                                            .font(.caption).foregroundStyle(.secondary)
                                            .lineLimit(1).truncationMode(.middle)
                                    } else {
                                        Text(summary?.title ?? (senderHandle.map { "@\($0)" } ?? space.authorityDID))
                                            .fontWeight(.medium).lineLimit(1)
                                        HStack(spacing: 6) {
                                            if let senderHandle {
                                                Text("@\(senderHandle)")
                                            } else {
                                                Text(space.authorityDID)
                                            }
                                            if let summary {
                                                Text("·")
                                                Text(summary.metadataLine)
                                            }
                                        }
                                        .font(.caption).foregroundStyle(.secondary)
                                        .lineLimit(1).truncationMode(.middle)
                                    }
                                }
                                Spacer()
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        Button("Copy Link", systemImage: "link") {
                            let link = DriveShareLink.url(for: space.ref)?.absoluteString ?? uri
                            _ = PasteboardHelper.copyString(link)
                        }.help("Copy clickable share link")
                        if owned {
                            Button("Manage Access…") { managing = space }
                            Button("Delete Copy…", systemImage: "trash", role: .destructive) {
                                deleting = space
                            }
                            .labelStyle(.iconOnly)
                            .help("Delete this shared copy")
                        } else if saved.contains(uri) {
                            Button("Forget Address…", systemImage: "bookmark.slash") { forgetting = space }
                                .labelStyle(.iconOnly).help("Forget this saved share across your Macs")
                        }
                    }
                    .buttonStyle(.bordered).padding(.vertical, 5)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(24)
        .navigationTitle(owned ? "Shared by Me" : "Shared with Me")
        .task(id: refreshToken) { await list.load(account: account) }
        .task(id: "\(owned)-\(spaceSignature)") {
            await loadShareMetadata(for: sharedSpaces)
        }
    }

    @MainActor
    private func loadShareMetadata(for spaces: [SpaceItem]) async {
        let service = DriveSpaces(account: account)
        let foreignDIDs = spaces.filter { !$0.isOwnAuthority }.map(\.authorityDID)
        if !foreignDIDs.isEmpty {
            let handles = await DriveHandleResolver.shared.resolveHandles(for: foreignDIDs)
            for (did, handle) in handles {
                resolvedHandles[did] = handle
            }
        }
        let missing = spaces.filter { summaries[$0.ref.uriString()] == nil }
        guard !missing.isEmpty else { return }
        await withTaskGroup(of: (String, DriveShareSummary?).self) { group in
            for space in missing {
                group.addTask {
                    let summary = try? await service.shareSummary(for: space.ref)
                    return (space.ref.uriString(), summary)
                }
            }
            for await (uri, summary) in group {
                if let summary {
                    summaries[uri] = summary
                }
            }
        }
    }

    @MainActor
    private func deleteShare(_ space: SpaceItem) async {
        guard !deletingBusy else { return }
        deletingBusy = true
        error = nil
        defer { deletingBusy = false }
        let list = accounts.spaceModel(for: account.id)
        do {
            try await list.deleteSpace(space: space, account: account)
            summaries.removeValue(forKey: space.ref.uriString())
            if managing?.id == space.id { managing = nil }
            if opened == space.ref {
                owned = true
                session.navigate(to: BrowserPath(source: source))
            }
        } catch {
            self.error = DriveBrowser.describe(error)
        }
    }

    private func open(_ uri: String) {
        guard let ref = DriveShareLink.parseAddressOrLink(uri) else {
            self.error = "Enter a valid ATProtoDrive share link or at:space/ address."
            return
        }
        do {
            _ = try DriveSpaces(account: account).openShare(ref.uriString())
            self.error = nil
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
    }

    let account: AccountStore.Account
    let session: BrowserSession
    let refreshToken: Int
    let library: DriveLibrary
    let queue: TransferQueue
    @State private var storage: (any DriveCloudStorage)?
    @State private var problem: String?
    @State private var retries = 0

    var body: some View {
        Group {
            if let storage = storage ?? library.openDrive(for: account) {
                DriveWorkspace(session: session, refreshToken: refreshToken, storage: storage, library: library,
                               queue: queue, account: account)
            } else if let problem {
                ContentUnavailableView {
                    Label("Cannot Open My Drive", systemImage: "icloud.slash")
                } description: {
                    Text(problem)
                } actions: {
                    Button("Try Again") { retries += 1 }
                }
            } else {
                ProgressView("Opening My Drive…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: Attempt(number: retries, refresh: refreshToken)) {
            guard storage == nil else { return }
            problem = nil
            do {
                storage = try await library.cloudDrive(for: account)
            } catch is CancellationError {
            } catch { problem = DriveBrowser.describe(error) }
        }
    }
}

/// Persists saved incoming share addresses to the user's personal Space with local cache fallback.
/// Checks that the signed reader can open this Drive before remembering a link.
private struct DriveRememberAddress: View {
    let space: SpaceItem
    let account: AccountStore.Account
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
            } else {
                Button(saving ? "Checking Access…" : "Save Address", systemImage: "bookmark") {
                    saving = true
                    Task {
                        defer { saving = false }
                        do {
                            _ = try await list.saveShareBookmark(
                                uriString: space.ref.uriString(),
                                account: account,
                                credentialTransport: { [space, storage] ref in
                                    guard ref == space.ref else { throw DriveError.invalidLocation }
                                    _ = try await storage.load()
                                    try Task.checkCancellation()
                                }
                            )
                            saved = true
                        } catch { failed = true }
                    }
                }
                .disabled(saving)
                .help("Save this share to your account’s synced bookmarks so it appears on your other Macs")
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
    let onDelete: () async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var members: [SpaceMemberEntry]?
    @State private var handles: [String: String] = [:]
    @State private var selected: SpaceMemberEntry?
    @State private var confirmingDelete = false
    @State private var newReadersInput = ""
    @State private var suggestions: [DriveRecipientSuggestion] = []
    @State private var resolution: DriveReaderResolution?
    @State private var busy = false
    @State private var problem: String?

    private var existingDIDs: Set<String> {
        Set((members ?? []).map(\.did))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Label("Manage Access", systemImage: "person.2").font(.title2.bold())
                Spacer()
                if let summary {
                    Text(summary.metadataLine)
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            if let summary {
                Text(summary.title).font(.headline).lineLimit(1)
            }
            Text(space.ref.uriString()).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            Text("Removing a reader affects this copy only. They can keep files they saved, and access already granted may last until their credential expires.")
                .font(.callout).foregroundStyle(.secondary)

            if let problem { Text(problem).foregroundStyle(.red).textSelection(.enabled) }

            // Add new read-only readers
            VStack(alignment: .leading, spacing: 8) {
                Text("Add Read-Only Readers").font(.headline)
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
                    Text("No other accounts are listed.").foregroundStyle(.secondary)
                } else {
                    List(members) { member in
                        let handle = handles[member.did]
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                if let handle {
                                    Text("@\(handle)").fontWeight(.medium).textSelection(.enabled)
                                    Text(member.did).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                                } else {
                                    Text(member.did).textSelection(.enabled)
                                }
                                Text(member.write ? "Write access" : member.read ? "Read only" : "No file access")
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Remove…", role: .destructive) { selected = member }
                                .buttonStyle(.bordered).disabled(busy)
                        }.padding(.vertical, 5)
                    }.frame(height: 180)
                }
            }

            HStack {
                Button("Copy Link", systemImage: "link") {
                    let link = DriveShareLink.url(for: space.ref)?.absoluteString ?? space.ref.uriString()
                    _ = PasteboardHelper.copyString(link)
                }
                Button("Refresh") { Task { await refresh() } }.disabled(busy)
                Button("Delete Copy…", role: .destructive) { confirmingDelete = true }.disabled(busy)
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).disabled(busy)
            }
        }
        .padding(24).frame(width: 560)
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
                    await onDelete()
                    busy = false
                    dismiss()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Deleting this shared copy removes it from your server and ends access for all readers. Your original files and any local copies already saved by readers remain unaffected.")
        }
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
            let access = try DriveSpaces(account: account).access(to: space.ref)
            let updated = try await access.addReaders(readers)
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
