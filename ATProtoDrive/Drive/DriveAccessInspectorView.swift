import Petrel
import SwiftUI

enum DriveAccessInspectorTarget: Equatable {
    case teamDrive(TeamDriveSummary)
    case sharedSpace(SpaceItem)

    var id: String {
        switch self {
        case .teamDrive(let drive): "team:\(drive.id)"
        case .sharedSpace(let space): "share:\(space.id)"
        }
    }

    var addressURI: String {
        switch self {
        case .teamDrive(let drive): drive.spaceRef.uriString()
        case .sharedSpace(let space): space.ref.uriString()
        }
    }
}

/// Inline right-hand Access & Policy Inspector (264–300pt, 280pt default) separated by a 1px hairline.
/// Replaces the modal `DriveShareMembersView` sheet with direct handle-to-DID lookup,
/// inline `org.atgrp.policy` role controls, one-click member removal, and address copying.
struct DriveAccessInspectorView: View {
    static let defaultWidth: CGFloat = 280

    let target: DriveAccessInspectorTarget
    let account: AccountStore.Account
    let teamModel: DriveV3TeamDriveModel
    let spaceList: SpaceListModel
    var openStorage: SpaceDriveStorage? = nil

    @State private var handleInput = ""
    @State private var selectedNewRole: TeamDriveRole = .member
    @State private var resolvedReaders: DriveReaders?
    @State private var isResolving = false
    @State private var lookupError: String?

    @State private var sharedMembers: [SpaceMemberEntry]?
    @State private var isBusy = false
    @State private var mutationError: String?
    @State private var copiedAddress = false
    @State private var isSavingAddress = false
    @State private var addressSaved = false

    private var liveTeamDrive: TeamDriveSummary? {
        guard case .teamDrive(let drive) = target else { return nil }
        return teamModel.teamDrives.first(where: { $0.id == drive.id }) ?? drive
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    header
                    Divider()
                    switch target {
                    case .teamDrive:
                        if let drive = liveTeamDrive {
                            teamDriveContent(drive)
                        }
                    case .sharedSpace(let space):
                        sharedSpaceContent(space)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            }
            Divider()
            footer
        }
        .background(.background)
        .task(id: target.id) {
            resetTransientState()
            if case .sharedSpace(let space) = target {
                teamModel.resolveHandleIfNeeded(for: space.authorityDID, account: account)
                addressSaved = spaceList.isCustomSpace(space, accountDID: account.id)
                if space.isOwnAuthority {
                    await loadSharedMembers(for: space)
                }
            }
        }
        .task(id: handleInput) {
            await performLiveLookup(for: handleInput)
        }
    }

    @ViewBuilder
    private var header: some View {
        switch target {
        case .teamDrive:
            let drive = liveTeamDrive
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(.indigo.gradient)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(drive?.displayName ?? "Team Drive")
                            .font(.headline)
                            .lineLimit(2)
                            .truncationMode(.middle)
                        Text("Atmosphere Group · Encrypted")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                if let groupDID = drive?.groupDID {
                    Text(groupDID)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(groupDID)
                }
            }
        case .sharedSpace(let space):
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Image(systemName: "folder.badge.person.crop")
                        .font(.system(size: 28))
                        .foregroundStyle(.indigo.gradient)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(space.isOwnAuthority ? "Shared Copy · \(space.skey.prefix(8))" : teamModel.formattedHandle(for: space.authorityDID, fallbackAccount: account))
                            .font(.headline)
                            .lineLimit(2)
                            .truncationMode(.middle)
                        Text(space.isOwnAuthority ? "Shared by Me · Read only" : "Shared with Me · Read only")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                Text(space.authorityDID)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(space.authorityDID)
            }
        }
    }

    @ViewBuilder
    private func teamDriveContent(_ drive: TeamDriveSummary) -> some View {
        if drive.canAdminister {
            addMemberSection(showRolePicker: true) { readers in
                Task { await addTeamMembers(readers, to: drive) }
            }
            Divider()
        }

        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Members")
                    .font(.subheadline.weight(.semibold))
                Text("\(drive.members.count)")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if isBusy {
                    ProgressView().controlSize(.small)
                }
            }

            if let mutationError {
                Text(mutationError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }

            VStack(spacing: 0) {
                ForEach(Array(drive.members.enumerated()), id: \.element.id) { idx, member in
                    if idx > 0 { Divider() }
                    teamMemberRow(member, in: drive)
                }
            }
        }

        Divider()

        VStack(alignment: .leading, spacing: 8) {
            Text("Policy & Encryption")
                .font(.subheadline.weight(.semibold))
            inspectorKeyValue("Encryption", "Labyrinth E2EE")
            inspectorKeyValue("Visibility", "Private · Unlisted")
            inspectorKeyValue("Items", drive.itemCount.map { $0.formatted() } ?? "—")
            inspectorKeyValue("Size", drive.formattedSize)
        }
    }

    private func teamMemberRow(_ member: TeamDriveMember, in drive: TeamDriveSummary) -> some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(member.handle.map { $0.hasPrefix("@") ? $0 : "@\($0)" } ?? teamModel.formattedHandle(for: member.did, fallbackAccount: account))
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(member.did)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(member.did)
            }
            Spacer(minLength: 4)
            if drive.canAdminister {
                Menu {
                    ForEach(TeamDriveRole.allCases) { role in
                        Button {
                            Task { await updateRole(role, for: member.did, in: drive) }
                        } label: {
                            if role == member.role {
                                Label(role.rawValue, systemImage: "checkmark")
                            } else {
                                Text(role.rawValue)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(member.role.rawValue)
                            .font(.caption)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2)
                    }
                    .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(isBusy)
                .help("Change role for \(member.displayHandle)")

                if drive.members.count > 1 {
                    Button {
                        Task { await removeTeamMember(member.did, from: drive) }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isBusy)
                    .help("Remove \(member.displayHandle)")
                    .accessibilityLabel("Remove \(member.displayHandle)")
                }
            } else {
                Text(member.role.rawValue)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func sharedSpaceContent(_ space: SpaceItem) -> some View {
        if space.isOwnAuthority {
            addMemberSection(showRolePicker: false) { readers in
                Task { await addSharedReaders(readers, to: space) }
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Readers")
                        .font(.subheadline.weight(.semibold))
                    if let sharedMembers {
                        Text("\(sharedMembers.count)")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    if isBusy {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Refresh", systemImage: "arrow.clockwise") {
                            Task { await loadSharedMembers(for: space) }
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .help("Refresh readers")
                    }
                }

                if let mutationError {
                    Text(mutationError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }

                if let sharedMembers {
                    if sharedMembers.isEmpty {
                        Text("No readers currently have access to this copy.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(sharedMembers.enumerated()), id: \.element.id) { idx, member in
                                if idx > 0 { Divider() }
                                sharedMemberRow(member, in: space)
                            }
                        }
                    }
                } else if !isBusy {
                    Text("Unable to load reader list.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            Divider()
            Text("Removing a reader revokes access to this copy immediately without affecting your original files.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text("Access")
                    .font(.subheadline.weight(.semibold))
                inspectorKeyValue("Owner", teamModel.formattedHandle(for: space.authorityDID, fallbackAccount: account))
                inspectorKeyValue("Permission", "Read only")
                inspectorKeyValue("Space Key", String(space.skey.prefix(12)))
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                let isSaved = addressSaved || spaceList.isCustomSpace(space, accountDID: account.id)
                if isSaved {
                    HStack {
                        Label("Saved in Shared with Me", systemImage: "bookmark.fill")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        Button("Forget") {
                            spaceList.removeCustomSpace(space, accountDID: account.id)
                            addressSaved = false
                            Task { await spaceList.load(account: account) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                } else {
                    Button {
                        Task { await saveSharedAddress(space) }
                    } label: {
                        Label(isSavingAddress ? "Checking Access…" : "Save Address on This Mac", systemImage: "bookmark")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(isSavingAddress)
                }
                if let mutationError {
                    Text(mutationError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
    }

    private func sharedMemberRow(_ member: SpaceMemberEntry, in space: SpaceItem) -> some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(teamModel.formattedHandle(for: member.did, fallbackAccount: account))
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(member.did)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(member.did)
            }
            Spacer(minLength: 4)
            Text(member.write ? "Write" : member.read ? "Read only" : "None")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button {
                Task { await revokeSharedReader(member.did, from: space) }
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isBusy)
            .help("Remove reader")
            .accessibilityLabel("Remove \(member.did)")
        }
        .padding(.vertical, 8)
        .onAppear {
            teamModel.resolveHandleIfNeeded(for: member.did, account: account)
        }
    }

    private func addMemberSection(
        showRolePicker: Bool,
        onCommit: @escaping (DriveReaders) -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Add Access")
                .font(.subheadline.weight(.semibold))
            HStack(spacing: 6) {
                TextField("Add @handle or DID…", text: $handleInput)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .disabled(isBusy)
                    .onSubmit {
                        if let resolvedReaders {
                            onCommit(resolvedReaders)
                        }
                    }
                if showRolePicker {
                    Picker("Role", selection: $selectedNewRole) {
                        ForEach(TeamDriveRole.allCases) { role in
                            Text(role.rawValue).tag(role)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 82)
                    .disabled(isBusy)
                }
            }
            if isResolving {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Resolving handle…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if let resolvedReaders {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(resolvedReaders.people) { person in
                        VStack(alignment: .leading, spacing: 1) {
                            if person.entered != person.did {
                                Text(person.entered.hasPrefix("@") ? person.entered : "@\(person.entered)")
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                            }
                            Text(person.did)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    Button {
                        onCommit(resolvedReaders)
                    } label: {
                        Text(showRolePicker ? "Add as \(selectedNewRole.rawValue)" : "Grant Read Access")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isBusy)
                }
                .padding(8)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
            } else if let lookupError, !handleInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(lookupError)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var footer: some View {
        VStack(spacing: 8) {
            Button {
                _ = PasteboardHelper.copyString(target.addressURI)
                copiedAddress = true
                Task {
                    try? await Task.sleep(for: .seconds(2))
                    copiedAddress = false
                }
            } label: {
                Label(copiedAddress ? "Address Copied" : "Copy Address",
                      systemImage: copiedAddress ? "checkmark" : "doc.on.doc")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
        }
        .padding(14)
    }

    private func inspectorKeyValue(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Text(value)
                .font(.callout.monospacedDigit())
                .lineLimit(1)
                .truncationMode(.middle)
                .multilineTextAlignment(.trailing)
        }
    }

    private func resetTransientState() {
        handleInput = ""
        resolvedReaders = nil
        lookupError = nil
        mutationError = nil
        sharedMembers = nil
        copiedAddress = false
    }

    private func performLiveLookup(for raw: String) async {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            resolvedReaders = nil
            lookupError = nil
            isResolving = false
            return
        }
        // Wait briefly so rapid typing doesn't spam handle resolution.
        do { try await Task.sleep(for: .milliseconds(280)) } catch { return }
        guard !Task.isCancelled else { return }

        // Require either a DID prefix or a domain dot before resolving a handle.
        let looksResolvable = trimmed.contains("did:") || trimmed.contains(".")
        guard looksResolvable else {
            resolvedReaders = nil
            lookupError = nil
            return
        }

        isResolving = true
        lookupError = nil
        defer { isResolving = false }
        do {
            let readers = try await DriveSpaces(account: account).resolveReaders(trimmed)
            guard !Task.isCancelled, handleInput.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed else { return }
            resolvedReaders = readers
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            resolvedReaders = nil
            lookupError = DriveBrowser.describe(error)
        }
    }

    private func addTeamMembers(_ readers: DriveReaders, to drive: TeamDriveSummary) async {
        guard !isBusy else { return }
        isBusy = true
        mutationError = nil
        defer { isBusy = false }
        do {
            try await teamModel.addMembers(readers, role: selectedNewRole, to: drive.id, account: account)
            handleInput = ""
            resolvedReaders = nil
        } catch {
            mutationError = DriveBrowser.describe(error)
        }
    }

    private func updateRole(_ role: TeamDriveRole, for did: String, in drive: TeamDriveSummary) async {
        guard !isBusy else { return }
        isBusy = true
        mutationError = nil
        defer { isBusy = false }
        do {
            try await teamModel.updateMemberRole(did: did, to: role, in: drive.id, account: account)
        } catch {
            mutationError = DriveBrowser.describe(error)
        }
    }

    private func removeTeamMember(_ did: String, from drive: TeamDriveSummary) async {
        guard !isBusy else { return }
        isBusy = true
        mutationError = nil
        defer { isBusy = false }
        do {
            try await teamModel.removeMember(did: did, from: drive.id, account: account)
        } catch {
            mutationError = DriveBrowser.describe(error)
        }
    }

    private func loadSharedMembers(for space: SpaceItem) async {
        guard !isBusy else { return }
        isBusy = true
        mutationError = nil
        defer { isBusy = false }
        do {
            let access = try DriveSpaces(account: account).access(to: space.ref)
            let members = try await access.members()
            sharedMembers = members
            for member in members {
                teamModel.resolveHandleIfNeeded(for: member.did, account: account)
            }
        } catch is CancellationError {
            return
        } catch {
            sharedMembers = nil
            mutationError = DriveBrowser.describe(error)
        }
    }

    private func addSharedReaders(_ readers: DriveReaders, to space: SpaceItem) async {
        guard !isBusy else { return }
        isBusy = true
        mutationError = nil
        defer { isBusy = false }
        do {
            let updated = try await DriveSpaces(account: account).addReaders(readers, to: space.ref)
            sharedMembers = updated
            handleInput = ""
            resolvedReaders = nil
            for member in updated {
                teamModel.resolveHandleIfNeeded(for: member.did, account: account)
            }
        } catch {
            mutationError = DriveBrowser.describe(error)
        }
    }

    private func revokeSharedReader(_ did: String, from space: SpaceItem) async {
        guard !isBusy else { return }
        isBusy = true
        mutationError = nil
        defer { isBusy = false }
        do {
            let access = try DriveSpaces(account: account).access(to: space.ref)
            sharedMembers = try await access.revoke(did)
        } catch {
            mutationError = DriveBrowser.describe(error)
        }
    }

    private func saveSharedAddress(_ space: SpaceItem) async {
        guard !isSavingAddress else { return }
        isSavingAddress = true
        mutationError = nil
        defer { isSavingAddress = false }
        do {
            let storage = try openStorage ?? DriveSpaces(account: account).openShare(space.ref.uriString())
            try await spaceList.openSpace(
                uriString: space.ref.uriString(),
                accountDID: account.id,
                credentialTransport: { ref in
                    guard ref == space.ref else { throw DriveError.invalidLocation }
                    _ = try await storage.load()
                    try Task.checkCancellation()
                }
            )
            addressSaved = true
        } catch {
            mutationError = "Could not confirm read access for this address."
        }
    }
}

/// Inline right-hand Share Inspector replacing the `DriveShareSheet` modal when sharing
/// selected items from `My Drive` or `On My Mac`.
struct DriveInlineShareInspectorView: View {
    @Bindable var model: DriveBrowser
    @Environment(AccountStore.self) private var accounts
    @State private var sender = ""
    @State private var identifier = ""
    @State private var resolved: DriveReaders?
    @State private var isResolving = false
    @State private var lookupError: String?
    @State private var createdAddress: String?
    @State private var copiedAddress = false

    private var account: AccountStore.Account? {
        model.account ?? accounts.account(for: sender)
    }

    private var selectionLabel: String {
        if let item = model.selected { return "“\(item.name)”" }
        return "\(model.selection.count) selected items"
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 10) {
                        Image(systemName: "person.badge.plus")
                            .font(.system(size: 26))
                            .foregroundStyle(.indigo.gradient)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Share a Copy")
                                .font(.headline)
                            Text(selectionLabel)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 0)
                        Button("Close", systemImage: "xmark") {
                            model.inlineSharePresented = false
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .disabled(model.busy != nil)
                    }

                    Divider()

                    if let createdAddress, let resolved {
                        let count = resolved.people.count
                        VStack(alignment: .leading, spacing: 10) {
                            Label("Shared with \(count) \(count == 1 ? "account" : "accounts")", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                                .font(.subheadline.weight(.semibold))
                            Text("Send this Space address to the readers so they can open it in Shared & Teams.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            Text(createdAddress)
                                .font(.caption.monospaced())
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                                .textSelection(.enabled)
                        }
                    } else {
                        Text("Readers get a read-only copy of the current files. Future edits, earlier versions, and Trash stay private.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        if model.account == nil {
                            Picker("Share from", selection: $sender) {
                                ForEach(accounts.accounts) { Text($0.handle).tag($0.id) }
                            }
                            .controlSize(.small)
                            .onAppear { sender = accounts.activeAccount?.id ?? accounts.accounts.first?.id ?? "" }
                            .onChange(of: sender) { resolved = nil }
                            .disabled(model.busy != nil)
                        } else if let account {
                            HStack {
                                Text("Account").font(.callout).foregroundStyle(.secondary)
                                Spacer()
                                Text(account.handle).font(.callout).lineLimit(1).truncationMode(.middle)
                            }
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text("Readers")
                                .font(.subheadline.weight(.semibold))
                            TextField("Handles or DIDs, comma separated", text: $identifier)
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.small)
                                .disabled(model.busy != nil)
                                .onChange(of: identifier) { model.problem = nil }
                            if isResolving {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.mini)
                                    Text("Looking up accounts…").font(.caption).foregroundStyle(.secondary)
                                }
                            } else if let resolved {
                                VStack(alignment: .leading, spacing: 6) {
                                    ForEach(resolved.people) { person in
                                        VStack(alignment: .leading, spacing: 1) {
                                            if person.entered != person.did {
                                                Text(person.entered.hasPrefix("@") ? person.entered : "@\(person.entered)")
                                                    .font(.caption.weight(.medium))
                                            }
                                            Text(person.did)
                                                .font(.caption2.monospaced())
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                        }
                                    }
                                }
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
                            } else if let lookupError {
                                Text(lookupError).font(.caption).foregroundStyle(.secondary)
                            }
                        }

                        if let error = model.problem {
                            Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                        }
                        if let busy = model.busy {
                            ProgressView(busy).controlSize(.small)
                        }
                    }
                }
                .padding(16)
            }
            Divider()
            HStack(spacing: 8) {
                if let createdAddress {
                    Button {
                        _ = PasteboardHelper.copyString(createdAddress)
                        copiedAddress = true
                        Task {
                            try? await Task.sleep(for: .seconds(2))
                            copiedAddress = false
                        }
                    } label: {
                        Label(copiedAddress ? "Copied" : "Copy Address",
                              systemImage: copiedAddress ? "checkmark" : "doc.on.doc")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    Button("Done") { model.inlineSharePresented = false }
                        .buttonStyle(.bordered)
                } else {
                    Button("Cancel") {
                        if model.busy != nil { model.cancel() }
                        model.inlineSharePresented = false
                    }
                    .buttonStyle(.bordered)
                    Button("Grant Read Access") {
                        grantAccess()
                    }
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity)
                    .disabled(model.busy != nil || resolved == nil || account == nil)
                }
            }
            .padding(14)
        }
        .background(.background)
        .task(id: identifier) {
            await resolveHandles(identifier)
        }
    }

    private func resolveHandles(_ raw: String) async {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let account else {
            resolved = nil
            lookupError = nil
            isResolving = false
            return
        }
        do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
        guard !Task.isCancelled else { return }
        guard trimmed.contains("did:") || trimmed.contains(".") else {
            resolved = nil
            lookupError = nil
            return
        }
        isResolving = true
        lookupError = nil
        defer { isResolving = false }
        do {
            let readers = try await DriveSpaces(account: account).resolveReaders(trimmed)
            guard !Task.isCancelled, identifier.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed else { return }
            resolved = readers
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            resolved = nil
            lookupError = DriveBrowser.describe(error)
        }
    }

    private func grantAccess() {
        guard let account, let resolved else { return }
        let service = DriveSpaces(account: account)
        let selected = model.selection
        let catalog = model.catalog
        let storage = model.storage
        model.run("Sharing") {
            let ref = try await model.queue.driveOperation("Share a copy", accounts: [account.id], onStart: { model.job = $0 }) { report in
                try await service.share(selection: selected, catalog: catalog, from: storage, with: resolved, progress: report)
            }
            createdAddress = ref.uriString()
        }
    }
}
