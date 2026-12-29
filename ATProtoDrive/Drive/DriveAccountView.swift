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
    private var source: BrowserSource { .account(did: account.id, destination: .sharedDrive) }
    private var opened: SpaceRef? {
        guard session.path?.source == source, let address = session.path?.driveShareURI else { return nil }
        return try? SpaceRef(uriString: address)
    }
    @State private var error: String?

    var body: some View {
        content
            .sheet(item: $managing) { space in
                DriveShareMembersView(space: space, account: account)
            }
            .alert("Forget this share link on this Mac?", isPresented: Binding(
                get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }
            ), presenting: forgetting) { space in
                Button("Forget Link") {
                    let list = accounts.spaceModel(for: account.id)
                    list.removeCustomSpace(space, accountDID: account.id)
                    Task { await list.load(account: account) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { space in
                Text("This removes the saved share link from Shared with Me for this account. Server access and downloaded files stay unchanged.")
            }
    }

    @ViewBuilder private var content: some View {
        if shared {
            if let opened, let storage = try? DriveSpaces(account: account).openShare(opened.uriString()) {
                VStack(spacing: 0) {
                    HStack {
                        Button(opened.spaceDID == account.id ? "Shared by Me" : "Shared with Me", systemImage: "chevron.left") {
                            owned = opened.spaceDID == account.id
                            session.navigate(to: BrowserPath(source: source))
                        }
                        Text(opened.spaceDID == account.id ? "Shared by you" : "Shared copy")
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .help(opened.uriString())
                        Spacer()
                        if opened.spaceDID == account.id {
                            Button("Manage Access…", systemImage: "person.2") {
                                managing = SpaceItem(ref: opened, accountDID: account.id)
                            }
                        } else {
                            Label("Read only", systemImage: "eye")
                            DriveRememberAddress(space: SpaceItem(ref: opened, accountDID: account.id), storage: storage)
                                .id(opened.uriString())
                        }
                    }
                    .padding(12)
                    Divider()
                    DriveWorkspace(session: session, refreshToken: refreshToken, storage: storage, library: library,
                                   queue: queue, account: account, readOnly: true)
                        .id(opened.uriString())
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
        return VStack(alignment: .leading, spacing: 14) {
            Picker("Copies", selection: $owned) {
                Text("Shared with Me").tag(false)
                Text("Shared by Me").tag(true)
            }.pickerStyle(.segmented).labelsHidden().fixedSize()
            if owned {
                Text("Manage shared copies").font(.title2.bold())
                Text("Check who has access to each copy. Changes to your original files stay private.")
                    .foregroundStyle(.secondary)
            } else {
                Text("Open a shared copy").font(.title2.bold())
                Text("Paste the share link from the sender. Only accounts with permission can open the files.")
                    .foregroundStyle(.secondary)
                HStack {
                    TextField("Paste share link…", text: $address)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { open(address) }
                    Button("Open") { open(address) }.buttonStyle(.borderedProminent).disabled(address.isEmpty)
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            Divider()
            if list.isLoading { ProgressView().controlSize(.small) }
            if let problem = list.error { Text(problem).foregroundStyle(.secondary).textSelection(.enabled) }
            if sharedSpaces.isEmpty {
                ContentUnavailableView("No shared copies", systemImage: "person.2",
                                       description: Text(owned ? "Select files in your drive and choose Share a Copy." : "Ask the sender for a share link to open a shared copy here."))
            } else {
                List(sharedSpaces) { space in
                    HStack(spacing: 12) {
                        Button { open(space.ref.uriString()) } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "folder.badge.person.crop").font(.title2).foregroundStyle(.tint)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Shared copy · \(space.skey.prefix(6))")
                                        .fontWeight(.medium).lineLimit(1)
                                    Text(owned ? "Shared by you" : "From \(space.authorityDID)")
                                        .font(.caption).foregroundStyle(.secondary)
                                        .lineLimit(1).truncationMode(.middle)
                                }
                                Spacer()
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .help(space.ref.uriString())
                        Button("Copy Share Link", systemImage: "doc.on.doc") {
                            _ = PasteboardHelper.copyString(space.ref.uriString())
                        }.labelStyle(.iconOnly).help("Copy share link")
                        if owned {
                            Button("Manage Access…") { managing = space }
                        } else if saved.contains(space.ref.uriString()) {
                            Button("Forget Link…", systemImage: "bookmark.slash") { forgetting = space }
                                .labelStyle(.iconOnly).help("Forget this saved share link on this Mac")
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
    }

    private func open(_ uri: String) {
        do {
            let ref = try SpaceRef(uriString: uri.trimmingCharacters(in: .whitespacesAndNewlines))
            _ = try DriveSpaces(account: account).openShare(ref.uriString())
            self.error = nil
            if session.path?.source != source { session.navigate(to: BrowserPath(source: source)) }
            var path = BrowserPath(source: source)
            path.driveShareURI = ref.uriString()
            session.navigate(to: path)
        } catch {
            self.error = "Enter a valid share link for a shared ATProtoDrive copy."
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
                Label("Link Saved", systemImage: "bookmark.fill")
            } else {
                Button(saving ? "Checking Access…" : "Save Link", systemImage: "bookmark") {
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
                .help("Save this share link in Shared with Me for this account on this Mac")
            }
        }
        .alert("Could not save the share link", isPresented: $failed) {
            Button("OK") {}
        } message: {
            Text("Drive could not confirm read access. Check the share link and connection, then try again.")
        }
    }
}

private struct DriveShareMembersView: View {
    let space: SpaceItem
    let account: AccountStore.Account
    @Environment(\.dismiss) private var dismiss
    @State private var members: [SpaceMemberEntry]?
    @State private var selected: SpaceMemberEntry?
    @State private var busy = false
    @State private var problem: String?
    @State private var showTechnicalDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Manage Access", systemImage: "person.2").font(.title2.bold())
            Text("Removing someone affects this shared copy only. They can keep files they already saved, and existing access may last until their session expires.")
                .foregroundStyle(.secondary)
            if let problem { Text(problem).foregroundStyle(.red).textSelection(.enabled) }
            if let members {
                if members.isEmpty {
                    Text("No other accounts are listed.").foregroundStyle(.secondary)
                } else {
                    List(members) { member in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(member.did == account.id && !account.handle.isEmpty ? account.handle : "Shared recipient")
                                    .fontWeight(.medium)
                                Text(member.write ? "Can edit" : member.read ? "Can view" : "No file access")
                                    .font(.callout).foregroundStyle(.secondary)
                                Text(member.did)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .textSelection(.enabled)
                            }
                            Spacer()
                            Button("Remove…", role: .destructive) { selected = member }
                                .buttonStyle(.bordered).disabled(busy)
                        }.padding(.vertical, 5)
                    }.frame(height: 178)
                }
            }
            DisclosureGroup("Technical details", isExpanded: $showTechnicalDetails) {
                LabeledContent("Share link") {
                    Text(space.ref.uriString())
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                .padding(.top, 4)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            HStack {
                Button("Copy Share Link") { _ = PasteboardHelper.copyString(space.ref.uriString()) }
                Button("Refresh") { Task { await refresh() } }.disabled(busy)
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).disabled(busy)
            }
        }
        .padding(24).frame(width: 500)
        .interactiveDismissDisabled(busy)
        .task { await refresh() }
        .alert("Remove access to this copy?", isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } }),
               presenting: selected) { member in
            Button("Remove Access", role: .destructive) { Task { await refresh(removing: member.did) } }
            Button("Cancel", role: .cancel) {}
        } message: { member in
            Text("Remove \(member.did) from this shared copy. Your own files stay in place.")
        }
    }

    @MainActor private func refresh(removing id: String? = nil) async {
        guard !busy else { return }
        busy = true
        problem = nil
        defer { busy = false }
        do {
            let access = try DriveSpaces(account: account).access(to: space.ref)
            if let id { members = try await access.revoke(id) }
            else { members = try await access.members() }
        } catch is CancellationError {}
        catch {
            members = nil
            problem = "Could not confirm current access. Refresh to check the server. " + DriveBrowser.describe(error)
        }
    }
}
