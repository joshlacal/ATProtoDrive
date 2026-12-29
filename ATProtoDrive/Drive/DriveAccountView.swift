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
    @State private var copiedSpaceURI: String?
    @State private var copiedSpaceResetToken = 0
    @State private var copiedOpenedAuthority = false
    @State private var copiedOpenedResetToken = 0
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
                    HStack(spacing: 10) {
                        Button(opened.spaceDID == account.id ? "Shared by Me" : "Shared with Me", systemImage: "chevron.left") {
                            owned = opened.spaceDID == account.id
                            session.navigate(to: BrowserPath(source: source))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        HStack(spacing: 5) {
                            Text(opened.spaceDID == account.id ? "Shared by you" : "Shared copy")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .help(opened.uriString())
                            Button {
                                guard PasteboardHelper.copyString(opened.uriString()) else { return }
                                copiedOpenedAuthority = true
                                copiedOpenedResetToken += 1
                            } label: {
                                Image(systemName: copiedOpenedAuthority ? "checkmark" : "doc.on.doc")
                                    .font(.caption)
                                    .foregroundStyle(copiedOpenedAuthority ? DriveTheme.encryptedGreen : .secondary)
                            }
                            .buttonStyle(.borderless)
                            .help(copiedOpenedAuthority ? "Copied share link" : "Copy share link")
                            .task(id: copiedOpenedResetToken) {
                                guard copiedOpenedResetToken > 0 else { return }
                                try? await Task.sleep(for: .seconds(1.8))
                                if !Task.isCancelled {
                                    copiedOpenedAuthority = false
                                }
                            }
                        }

                        Spacer(minLength: 8)
                        if opened.spaceDID == account.id {
                            Button("Manage Access…", systemImage: "person.2") {
                                managing = SpaceItem(ref: opened, accountDID: account.id)
                            }
                            .controlSize(.small)
                        } else {
                            Label("Read Only", systemImage: "eye")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(DriveTheme.subtleSurfaceFill, in: Capsule())
                                .overlay(Capsule().strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1))
                            DriveRememberAddress(space: SpaceItem(ref: opened, accountDID: account.id), storage: storage)
                                .id(opened.uriString())
                                .controlSize(.small)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(DriveTheme.workspaceCanvas)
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
        let trimmedAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(owned ? "Shared by Me" : "Shared with Me")
                        .font(.title2.bold())
                    Text(
                        owned
                            ? "Review and revoke access to shared copies. Changes to your original files stay private."
                            : "Paste a share link from the sender or open a previously shared copy."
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
                    TextField("Paste share link…", text: $address)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { open(address) }
                    Button("Open") { open(address) }
                        .buttonStyle(.borderedProminent)
                        .disabled(trimmedAddress.isEmpty)
                }
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(DriveTheme.destructiveRed)
                }
            }

            Divider()
            if list.isLoading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading shared copies…")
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
                    owned ? "No Shared Copies Created" : "No Shared Copies",
                    systemImage: "person.2",
                    description: Text(owned
                        ? "Select files in My Drive and choose Share a Copy to create a read-only copy for specific accounts."
                        : "Ask the sender for a share link and paste it above to open a shared copy here.")
                )
            } else if !sharedSpaces.isEmpty {
                List(sharedSpaces) { space in
                    let uri = space.ref.uriString()
                    let isCopied = copiedSpaceURI == uri
                    HStack(spacing: 12) {
                        Button { open(uri) } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "folder.badge.person.crop")
                                    .font(.title2)
                                    .foregroundStyle(DriveTheme.folderCyanGradient)
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text("Shared copy · \(space.skey.prefix(6))")
                                            .fontWeight(.medium)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Text(owned ? "Owner" : "Viewer")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(owned ? Color.indigo : Color.secondary)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background((owned ? Color.indigo : Color.secondary).opacity(0.13), in: Capsule())
                                    }
                                    Text(owned ? "Shared by you" : "From \(space.authorityDID)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer()
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .help(uri)

                        Button(
                            isCopied ? "Copied" : "Copy Share Link",
                            systemImage: isCopied ? "checkmark" : "doc.on.doc"
                        ) {
                            copySpaceURI(uri)
                        }
                        .controlSize(.small)
                        .foregroundStyle(isCopied ? DriveTheme.encryptedGreen : .primary)
                        .help(isCopied ? "Copied share link" : "Copy share link")

                        if owned {
                            Button("Manage Access…") { managing = space }
                                .controlSize(.small)
                        } else if saved.contains(uri) {
                            Button("Forget Link…", systemImage: "bookmark.slash") { forgetting = space }
                                .labelStyle(.iconOnly)
                                .controlSize(.small)
                                .help("Forget this saved share link on this Mac")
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
        .task(id: refreshToken) { await list.load(account: account) }
        .task(id: copiedSpaceResetToken) {
            guard copiedSpaceResetToken > 0 else { return }
            try? await Task.sleep(for: .seconds(1.8))
            if !Task.isCancelled {
                copiedSpaceURI = nil
            }
        }
    }

    private func copySpaceURI(_ uri: String) {
        guard PasteboardHelper.copyString(uri) else { return }
        copiedSpaceURI = uri
        copiedSpaceResetToken += 1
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
                    .font(.caption.weight(.medium))
                    .foregroundStyle(DriveTheme.encryptedGreen)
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
    @State private var copiedAddress = false
    @State private var copyResetToken = 0
    @State private var problem: String?
    @State private var showTechnicalDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "person.2.fill")
                    .font(.title3)
                    .foregroundStyle(DriveTheme.systemAccent)
                Text("Manage Access")
                    .font(.title2.bold())
                Spacer()
                if let members {
                    Text("\(members.count) \(members.count == 1 ? "person" : "people")")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }

            Text("Removing someone affects this shared copy only. They can keep files they already saved, and existing access may last until their session expires.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let problem {
                Text(problem)
                    .font(.callout)
                    .foregroundStyle(DriveTheme.destructiveRed)
                    .textSelection(.enabled)
            }

            if let members {
                if members.isEmpty {
                    ContentUnavailableView(
                        "No Other Accounts Listed",
                        systemImage: "person.slash",
                        description: Text("Only your account currently has access to this shared copy.")
                    )
                    .frame(height: 150)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(members.enumerated()), id: \.element.id) { index, member in
                                if index > 0 {
                                    Divider()
                                }
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(member.did == account.id && !account.handle.isEmpty ? account.handle : "Shared recipient")
                                            .fontWeight(.medium)
                                        Text(member.did)
                                            .font(.system(.caption, design: .monospaced))
                                            .foregroundStyle(.tertiary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                            .textSelection(.enabled)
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
                    .frame(height: min(CGFloat(members.count) * 64 + 8, 190))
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

            DisclosureGroup("Technical details", isExpanded: $showTechnicalDetails) {
                Text(space.ref.uriString())
                    .font(.system(.caption, design: .monospaced))
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DriveTheme.inputSurface, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                    .overlay(RoundedRectangle(cornerRadius: DriveTheme.Radius.card).strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1))
                    .textSelection(.enabled)
                    .padding(.top, 4)
            }
            .font(.callout)
            .foregroundStyle(.secondary)

            Divider()

            HStack(spacing: 8) {
                Button(
                    copiedAddress ? "Copied" : "Copy Share Link",
                    systemImage: copiedAddress ? "checkmark" : "doc.on.doc"
                ) {
                    guard PasteboardHelper.copyString(space.ref.uriString()) else { return }
                    copiedAddress = true
                    copyResetToken += 1
                }
                .foregroundStyle(copiedAddress ? DriveTheme.encryptedGreen : .primary)
                .task(id: copyResetToken) {
                    guard copyResetToken > 0 else { return }
                    try? await Task.sleep(for: .seconds(1.8))
                    if !Task.isCancelled {
                        copiedAddress = false
                    }
                }

                Button("Refresh", systemImage: "arrow.clockwise") { Task { await refresh() } }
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
        .frame(width: 520)
        .background(DriveTheme.workspaceCanvas)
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
