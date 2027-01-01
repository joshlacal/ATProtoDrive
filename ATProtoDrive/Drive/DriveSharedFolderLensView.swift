import Petrel
import SwiftUI

// MARK: - Center-Pane Shared Folder Vault Lens

/// Unified, direct-manipulation center-pane lens for Mode 1 Labyrinth encrypted shared folders
/// (`blue.catbird.drive.folder`). Replaces modal sheets for sharing identity enrollment, initial
/// folder sharing, post-share collaborator management, role editing, and epoch key rotation, while
/// docking 60-digit safety-number verification in the right inspector pane.
struct DriveSharedFolderLensView: View {
    struct CollaboratorRow: Identifiable, Hashable, Sendable {
        let did: String
        var handle: String?
        var role: DriveSharedRole
        var publicKey: DriveSharingPublicKey?
        var keyChangedWarning: Bool
        var confirmedKeyChange: Bool
        var isVerified: Bool
        let isOwner: Bool

        var id: String { did }
        var displayName: String { handle ?? did }
    }

    @Bindable var model: DriveBrowser
    let folder: DriveItem
    let location: String
    let close: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @State private var localIdentity: DriveSharingIdentity?
    @State private var checkingIdentity = true
    @State private var acknowledgedPublicRecord = false
    @State private var enrollingIdentity = false

    @State private var recipientInput = ""
    @State private var newRecipientRole: DriveSharedRole = .edit
    @State private var pendingRecipients: [CollaboratorRow] = []

    @State private var activeMembers: [DriveSharedMember] = []
    @State private var memberPublicKeys: [String: DriveSharingPublicKey] = [:]
    @State private var memberKeyChanged: Set<String> = []
    @State private var verifiedMemberDIDs: Set<String> = []
    @State private var loadedMemberList: DriveSharedMemberList?
    @State private var loadedKeysByVersion: [Int: Data] = [:]
    @State private var activeKeyVersion: Int?
    @State private var activeMountOverride: DriveSharedMount?

    @State private var pinStore = DrivePinStore()
    @State private var selectedCollaboratorDID: String?
    @State private var stagedRemoval: DriveSharedMember?
    @State private var removalMode: DriveMemberRemovalMode = .copyBeforeRemoval

    @State private var isLoadingMembers = false
    @State private var busyMessage: String?
    @State private var statusNotice: String?
    @State private var error: String?
    @State private var copiedAddress = false
    @State private var copyResetToken = 0
    @FocusState private var recipientFieldFocused: Bool

    private var activeMount: DriveSharedMount? {
        activeMountOverride ?? folder.sharedMount
    }

    private var isActiveSharedFolder: Bool {
        activeMount != nil
    }

    private var canManageMembers: Bool {
        !isActiveSharedFolder || activeMount?.role == .admin
    }

    private var displayKeyVersion: Int {
        activeKeyVersion ?? activeMount?.latestKeyVersion ?? 1
    }

    private var displayedCollaborators: [CollaboratorRow] {
        if let mount = activeMount {
            let sorted = activeMembers.sorted { lhs, rhs in
                let lhsOwner = lhs.role == .admin || lhs.did == mount.ownerDID
                let rhsOwner = rhs.role == .admin || rhs.did == mount.ownerDID
                if lhsOwner != rhsOwner { return lhsOwner }
                let leftName = lhs.handle ?? lhs.did
                let rightName = rhs.handle ?? rhs.did
                let order = leftName.localizedStandardCompare(rightName)
                return order == .orderedSame ? lhs.did < rhs.did : order == .orderedAscending
            }
            return sorted.map { member in
                let isOwner = member.role == .admin || member.did == mount.ownerDID
                let isVerified = verifiedMemberDIDs.contains(member.did)
                return CollaboratorRow(
                    did: member.did,
                    handle: member.handle,
                    role: member.role,
                    publicKey: memberPublicKeys[member.did],
                    keyChangedWarning: memberKeyChanged.contains(member.did) && !isVerified,
                    confirmedKeyChange: isVerified,
                    isVerified: isVerified,
                    isOwner: isOwner
                )
            }
        }

        var rows: [CollaboratorRow] = []
        if let account = model.account {
            rows.append(
                CollaboratorRow(
                    did: account.id,
                    handle: account.handle,
                    role: .admin,
                    publicKey: localIdentity?.publicKey,
                    keyChangedWarning: false,
                    confirmedKeyChange: true,
                    isVerified: true,
                    isOwner: true
                )
            )
        }
        rows.append(contentsOf: pendingRecipients)
        return rows
    }

    private var totalMemberCount: Int {
        if isActiveSharedFolder {
            return max(activeMembers.count, activeMount?.memberCount ?? 0)
        }
        return (model.account != nil ? 1 : 0) + pendingRecipients.count
    }

    private var editorCount: Int {
        if isActiveSharedFolder {
            return activeMembers.filter(\.role.canWrite).count
        }
        return (model.account != nil ? 1 : 0) + pendingRecipients.filter(\.role.canWrite).count
    }

    private var hasUnconfirmedKeyChange: Bool {
        pendingRecipients.contains { $0.keyChangedWarning && !$0.confirmedKeyChange }
    }

    private var canCreate: Bool {
        !isActiveSharedFolder
            && busyMessage == nil
            && !pendingRecipients.isEmpty
            && totalMemberCount <= DriveSharedFolder.maxMembers
            && editorCount <= DriveSharedFolder.maxEditors
            && !hasUnconfirmedKeyChange
            && localIdentity != nil
    }

    private var exceedsCapacity: Bool {
        totalMemberCount > DriveSharedFolder.maxMembers || editorCount > DriveSharedFolder.maxEditors
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            if checkingIdentity {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Checking Labyrinth sharing identity…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                Divider()
            } else if localIdentity == nil {
                identityEnrollmentBanner
                Divider()
            }

            if canManageMembers {
                collaboratorInputBar
                Divider()
            }

            if let busyMessage {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(busyMessage)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 9)
                Divider()
            }

            if let statusNotice {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.callout)
                        .foregroundStyle(DriveTheme.encryptedGreen)
                        .padding(.top, 1)
                    Text(statusNotice)
                        .font(.callout)
                        .foregroundStyle(DriveTheme.encryptedGreen)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button {
                        self.statusNotice = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss notice")
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .background(
                    DriveTheme.bannerFill(
                        for: DriveTheme.encryptedGreen,
                        colorScheme: colorScheme,
                        contrast: contrast,
                        reduceTransparency: reduceTransparency
                    )
                )
                Divider()
            }

            if let error {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(DriveTheme.destructiveRed)
                        .padding(.top, 1)
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(DriveTheme.destructiveRed)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button {
                        self.error = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss error")
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .background(
                    DriveTheme.bannerFill(
                        for: DriveTheme.destructiveRed,
                        colorScheme: colorScheme,
                        contrast: contrast,
                        reduceTransparency: reduceTransparency
                    )
                )
                Divider()
            }

            collaboratorRoster

            if let target = stagedRemoval, let mount = activeMount, mount.role == .admin {
                Divider()
                revocationStagingStrip(for: target, mount: mount)
            }
        }
        .background(DriveTheme.workspaceCanvas)
        .task(id: folder.id) {
            model.onConfirmSharedCollaboratorVerification = { did in
                confirmCollaboratorVerification(for: did)
            }
            await loadInitialState()
        }
        .onDisappear {
            model.onConfirmSharedCollaboratorVerification = nil
            model.sharedFolderSafetyNumberSelection = nil
        }
    }

    // MARK: - Top Header Bar

    private var headerBar: some View {
        HStack(spacing: 14) {
            Button(action: close) {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                        .font(.caption.weight(.semibold))
                    Text(location)
                        .font(.callout)
                }
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Return to \(location)")

            Rectangle()
                .fill(DriveTheme.hairlineColor(contrast: contrast))
                .frame(width: 1, height: 18)
                .accessibilityHidden(true)

            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        .fill(Color.cyan.opacity(0.14))
                        .overlay(
                            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                                .strokeBorder(Color.cyan.opacity(0.32), lineWidth: 1)
                        )
                    Image(systemName: "folder.badge.person.crop")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(DriveTheme.folderCyanGradient)
                }
                .frame(width: 34, height: 34)

                VStack(alignment: .leading, spacing: 2) {
                    Text(folder.name)
                        .font(.title3.bold())
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark.shield.fill")
                            .font(.caption2)
                        Text("Labyrinth E2EE · Key v\(displayKeyVersion)")
                            .font(.caption.weight(.medium))
                            .monospacedDigit()
                    }
                    .foregroundStyle(DriveTheme.encryptedGreen)
                }
            }

            Spacer(minLength: 12)

            if let mount = activeMount {
                HStack(spacing: 8) {
                    Button(
                        copiedAddress ? "Copied" : "Copy Address",
                        systemImage: copiedAddress ? "checkmark" : "doc.on.doc"
                    ) {
                        copyAddress(mount.spaceURI)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .foregroundStyle(copiedAddress ? DriveTheme.encryptedGreen : .primary)
                    .task(id: copyResetToken) {
                        guard copyResetToken > 0 else { return }
                        try? await Task.sleep(for: .seconds(1.8))
                        if !Task.isCancelled {
                            copiedAddress = false
                        }
                    }

                    Button("Refresh", systemImage: "arrow.clockwise") {
                        Task { await loadMembership(for: mount) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .disabled(busyMessage != nil || isLoadingMembers)
                }
            } else {
                Button("Create Shared Folder") {
                    Task { await createSharedFolder() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(!canCreate)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    // MARK: - Inline Sharing Identity Enrollment Banner

    private var identityEnrollmentBanner: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "globe")
                    .font(.title3)
                    .foregroundStyle(DriveTheme.conflictAmber)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Enable Encrypted Folder Sharing — Public Visibility Disclosure")
                        .font(.headline)
                    Text("Sharing requires publishing your Labyrinth X25519 + ML-KEM-768 + Ed25519 public key at `blue.catbird.drive.sharingKey/self` in your public ATProto repository. Private decryption keys never leave your devices.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
            }

            HStack(spacing: 12) {
                Toggle(isOn: $acknowledgedPublicRecord) {
                    Text("I understand this publishes a public sharing key record on my account.")
                        .font(.callout.weight(.medium))
                }
                .toggleStyle(.checkbox)
                .disabled(enrollingIdentity)

                Spacer(minLength: 12)

                if enrollingIdentity {
                    ProgressView("Publishing…")
                        .controlSize(.small)
                }

                Button("Enable Sharing") {
                    Task { await publishSharingIdentity() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(enrollingIdentity || !acknowledgedPublicRecord || model.account == nil)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(
            DriveTheme.bannerFill(
                for: DriveTheme.conflictAmber,
                colorScheme: colorScheme,
                contrast: contrast,
                reduceTransparency: reduceTransparency
            )
        )
    }

    // MARK: - Single-Line Collaborator Input Bar

    private var collaboratorInputBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                TextField("Enter handle or DID…", text: $recipientInput)
                    .textFieldStyle(.plain)
                    .font(.body)
                    .focused($recipientFieldFocused)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        DriveTheme.recessedFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency),
                        in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
                            .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
                    )
                    .frame(maxWidth: 340)
                    .disabled(localIdentity == nil || busyMessage != nil)
                    .onSubmit {
                        Task { await addCollaborator() }
                    }

                Picker("Role", selection: $newRecipientRole) {
                    Text("Editor").tag(DriveSharedRole.edit)
                    Text("Viewer").tag(DriveSharedRole.view)
                }
                .labelsHidden()
                .frame(width: 96)
                .disabled(localIdentity == nil || busyMessage != nil)

                Button("Add") {
                    Task { await addCollaborator() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                    localIdentity == nil
                        || busyMessage != nil
                        || recipientInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
            }

            Spacer(minLength: 12)

            Text("\(totalMemberCount)/\(DriveSharedFolder.maxMembers) members · \(editorCount)/\(DriveSharedFolder.maxEditors) editors")
                .font(.system(.caption, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(exceedsCapacity ? DriveTheme.destructiveRed : .secondary)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(DriveTheme.chromeFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))
    }

    // MARK: - Full-Height Collaborator Roster

    @ViewBuilder
    private var collaboratorRoster: some View {
        let rows = displayedCollaborators
        if isLoadingMembers && rows.isEmpty {
            VStack(spacing: 10) {
                ProgressView()
                Text("Loading verified member roster…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if rows.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "person.badge.plus")
                    .font(.title2)
                    .foregroundStyle(.tertiary)
                Text("Add a collaborator above to share this folder")
                    .font(.callout.weight(.medium))
                Text("Each collaborator must enable Encrypted Folder Sharing on their account first.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(rows) { row in
                        collaboratorRowView(row)
                        Divider()
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func collaboratorRowView(_ row: CollaboratorRow) -> some View {
        let isSelected = selectedCollaboratorDID == row.did
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(row.displayName)
                        .font(.body.weight(.medium))
                        .lineLimit(1)

                    Text(roleLabel(for: row.role, isOwner: row.isOwner))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(row.role == .edit ? DriveTheme.systemAccent : .secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            (row.role == .edit ? DriveTheme.systemAccent : Color.secondary).opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 4)
                        )

                    if row.keyChangedWarning {
                        HStack(spacing: 4) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption2)
                            Text("Sharing key changed since first seen")
                                .font(.caption2.weight(.medium))
                        }
                        .foregroundStyle(DriveTheme.conflictAmber)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            DriveTheme.conflictAmber.opacity(0.14),
                            in: RoundedRectangle(cornerRadius: 4)
                        )
                    } else if row.isVerified && !row.isOwner {
                        HStack(spacing: 4) {
                            Image(systemName: "checkmark.shield.fill")
                                .font(.caption2)
                            Text("Verified")
                                .font(.caption2.weight(.medium))
                        }
                        .foregroundStyle(DriveTheme.encryptedGreen)
                    }
                }

                Text(row.did)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }

            Spacer(minLength: 12)

            if row.isOwner {
                Text("Admin")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
            } else if canManageMembers {
                Picker(
                    "Role for \(row.displayName)",
                    selection: Binding(
                        get: { row.role },
                        set: { newRole in
                            updateRole(for: row, to: newRole)
                        }
                    )
                ) {
                    Text("Editor").tag(DriveSharedRole.edit)
                    Text("Viewer").tag(DriveSharedRole.view)
                }
                .labelsHidden()
                .frame(width: 92)
                .controlSize(.small)
                .disabled(busyMessage != nil)

                Button("Remove", role: .destructive) {
                    stageOrRemove(row)
                }
                .buttonStyle(.plain)
                .font(.callout)
                .foregroundStyle(.secondary)
                .disabled(busyMessage != nil)
                .help("Remove \(row.displayName)")
            } else {
                Text(roleLabel(for: row.role, isOwner: false))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(isSelected ? DriveTheme.selectionFill : Color.clear)
        .overlay(alignment: .leading) {
            if isSelected {
                Rectangle()
                    .fill(DriveTheme.systemAccent)
                    .frame(width: 2)
            }
        }
        .contentShape(.rect)
        .onTapGesture {
            if !row.isOwner {
                selectCollaborator(row)
            }
        }
    }

    // MARK: - Inline Revocation Staging Strip

    private func revocationStagingStrip(for target: DriveSharedMember, mount: DriveSharedMount) -> some View {
        let nextVersion = displayKeyVersion + 1
        let targetName = target.handle ?? target.did
        return HStack(alignment: .center, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text("Revoke access for")
                        .font(.callout.weight(.medium))
                    Text(targetName)
                        .font(.system(.callout, design: .monospaced).weight(.medium))
                        .foregroundStyle(DriveTheme.systemAccent)
                        .lineLimit(1)
                    Button("Cancel") {
                        stagedRemoval = nil
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                    .disabled(busyMessage != nil)
                }

                Picker("Preservation mode", selection: $removalMode) {
                    Text("Copy unique files first (Recommended)").tag(DriveMemberRemovalMode.copyBeforeRemoval)
                    Text("Remove now").tag(DriveMemberRemovalMode.removeNow)
                }
                .pickerStyle(.radioGroup)
                .horizontalRadioGroupLayout()
                .labelsHidden()
                .disabled(busyMessage != nil)

                Text("Rotates to folder key v\(nextVersion) so removed members cannot decrypt future writes (Key v\(displayKeyVersion) → Key v\(nextVersion)).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 12)

            Button("Remove & Rotate to Key v\(nextVersion)", role: .destructive) {
                Task { await executeRemoval(target, mount: mount) }
            }
            .buttonStyle(.borderedProminent)
            .tint(DriveTheme.destructiveRed)
            .controlSize(.regular)
            .disabled(busyMessage != nil)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(DriveTheme.chromeFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))
    }

    // MARK: - Helpers

    private func roleLabel(for role: DriveSharedRole, isOwner: Bool) -> String {
        if isOwner || role == .admin { return "Admin" }
        return role == .edit ? "Editor" : "Viewer"
    }

    private func copyAddress(_ address: String) {
        guard PasteboardHelper.copyString(address) else { return }
        copiedAddress = true
        copyResetToken += 1
    }

    private func selectCollaborator(_ row: CollaboratorRow) {
        selectedCollaboratorDID = row.did
        guard let account = model.account, let localIdentity else { return }
        if let remoteKey = row.publicKey ?? memberPublicKeys[row.did] {
            model.sharedFolderSafetyNumberSelection = DriveSharedSafetyNumberSelection(
                did: row.did,
                handle: row.handle,
                localDID: account.id,
                localKey: localIdentity.publicKey,
                remoteKey: remoteKey,
                keyChangedWarning: row.keyChangedWarning,
                isVerified: row.isVerified
            )
        } else {
            Task { await fetchAndSelectCollaboratorKey(row) }
        }
    }

    private func stageOrRemove(_ row: CollaboratorRow) {
        if isActiveSharedFolder {
            if let member = activeMembers.first(where: { $0.did == row.did }) {
                stagedRemoval = member
            }
        } else {
            pendingRecipients.removeAll { $0.did == row.did }
            if selectedCollaboratorDID == row.did {
                selectedCollaboratorDID = nil
                model.sharedFolderSafetyNumberSelection = nil
            }
        }
    }

    private func updateRole(for row: CollaboratorRow, to newRole: DriveSharedRole) {
        guard newRole != row.role else { return }
        if let mount = activeMount {
            Task { await changeActiveMemberRole(did: row.did, to: newRole, mount: mount) }
        } else if let idx = pendingRecipients.firstIndex(where: { $0.did == row.did }) {
            pendingRecipients[idx].role = newRole
        }
    }

    private func confirmCollaboratorVerification(for did: String) {
        if let idx = pendingRecipients.firstIndex(where: { $0.did == did }) {
            pendingRecipients[idx].confirmedKeyChange = true
            pendingRecipients[idx].keyChangedWarning = false
            pendingRecipients[idx].isVerified = true
            if let key = pendingRecipients[idx].publicKey {
                Task { await persistPinVerification(did: did, newKey: key) }
            }
            selectCollaborator(pendingRecipients[idx])
        } else {
            verifiedMemberDIDs.insert(did)
            memberKeyChanged.remove(did)
            if let key = memberPublicKeys[did] {
                Task { await persistPinVerification(did: did, newKey: key) }
            }
            if let updated = displayedCollaborators.first(where: { $0.did == did }) {
                selectCollaborator(updated)
            }
        }
        statusNotice = "Safety number marked as verified."
    }

    // MARK: - Async Operations

    @MainActor
    private func loadInitialState() async {
        checkingIdentity = true
        error = nil
        defer { checkingIdentity = false }

        guard let account = model.account, let v3 = model.remoteStorage as? DriveV3Storage else {
            return
        }
        do {
            let service = DriveSharedFolderService(host: DriveSharedPetrelHost(account: account))
            if try await service.fetchSharingKey(for: account.id) != nil {
                let keys = try await v3.store.keys()
                localIdentity = try keys.sharingIdentity()
            }
        } catch is CancellationError {
            return
        } catch DriveError.vaultLocked {
            model.handleVaultLocked()
            return
        } catch {
            self.error = DriveBrowser.describe(error)
        }

        if let mount = activeMount {
            await loadMembership(for: mount)
        } else if localIdentity != nil {
            recipientFieldFocused = true
        }
    }

    @MainActor
    private func publishSharingIdentity() async {
        guard let account = model.account else { return }
        guard let v3 = model.remoteStorage as? DriveV3Storage else {
            error = "Encrypted shared folders require a Labyrinth Storage v3 My Drive."
            return
        }
        enrollingIdentity = true
        error = nil
        defer { enrollingIdentity = false }
        do {
            let keys = try await v3.store.keys()
            let service = DriveSharedFolderService(host: DriveSharedPetrelHost(account: account))
            let identity = try await service.enableSharing(for: account.id, driveKeys: keys)
            localIdentity = identity
            statusNotice = "Sharing identity published at blue.catbird.drive.sharingKey/self."
            if let mount = activeMount {
                await loadMembership(for: mount)
            } else {
                recipientFieldFocused = true
            }
        } catch is CancellationError {}
        catch DriveError.vaultLocked {
            model.handleVaultLocked()
        } catch {
            self.error = DriveBrowser.describe(error)
        }
    }

    @MainActor
    private func loadMembership(for mount: DriveSharedMount) async {
        guard let account = model.account, let v3 = model.remoteStorage as? DriveV3Storage else {
            return
        }
        isLoadingMembers = true
        error = nil
        defer { isLoadingMembers = false }
        do {
            let space = try SpaceRef(uriString: mount.spaceURI)
            let host = DriveSharedPetrelHost(account: account)
            let service = DriveSharedFolderService(host: host)
            let keys = try await v3.store.keys()
            let identity = try keys.sharingIdentity()
            localIdentity = identity

            let ownerPublicKey: DriveSharingPublicKey
            if mount.ownerDID == account.id {
                ownerPublicKey = identity.publicKey
            } else if let fetched = try await service.fetchSharingKey(for: mount.ownerDID) {
                ownerPublicKey = fetched
            } else {
                throw DriveError.notConfigured
            }

            let listed = try await host.listRecords(in: space, repo: mount.ownerDID, kind: .folderKey)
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
                spaceURI: space.uriString()
            )
            loadedKeysByVersion = chain.keysByVersion
            loadedMemberList = chain.latestMemberList
            activeKeyVersion = chain.latestVersion
            activeMembers = chain.latestMemberList.members

            var fetchedKeys: [String: DriveSharingPublicKey] = [account.id: identity.publicKey]
            let otherDIDs = chain.latestMemberList.members.map(\.did).filter { $0 != account.id }
            try await DriveBlockRunner.run(
                otherDIDs,
                maxConcurrency: DriveBlockRunner.defaultMaxConcurrency,
                operation: { did in
                    let pubKey = try? await service.fetchSharingKey(for: did)
                    return (did, pubKey)
                },
                onComplete: { pair in
                    if let pubKey = pair.1 {
                        fetchedKeys[pair.0] = pubKey
                    }
                }
            )
            memberPublicKeys = fetchedKeys

            var changed: Set<String> = []
            var verified = verifiedMemberDIDs
            for (did, pubKey) in fetchedKeys where did != account.id {
                let (evaluation, _) = try pinStore.evaluate(did: did, observedKey: pubKey, keys: keys)
                switch evaluation {
                case .keyChanged:
                    changed.insert(did)
                case .matched(let pin):
                    if pin.verifiedAt != nil {
                        verified.insert(did)
                    }
                case .newlyPinned:
                    break
                }
            }
            memberKeyChanged = changed
            verifiedMemberDIDs = verified

            if let selectedDID = selectedCollaboratorDID,
               let row = displayedCollaborators.first(where: { $0.did == selectedDID }) {
                selectCollaborator(row)
            }
        } catch is CancellationError {
            return
        } catch DriveError.vaultLocked {
            model.handleVaultLocked()
        } catch {
            self.error = DriveBrowser.describe(error)
        }
    }

    @MainActor
    private func fetchAndSelectCollaboratorKey(_ row: CollaboratorRow) async {
        guard let account = model.account, let localIdentity else { return }
        do {
            let service = DriveSharedFolderService(host: DriveSharedPetrelHost(account: account))
            guard let pubKey = try await service.fetchSharingKey(for: row.did) else {
                error = "No public sharing key found for \(row.displayName)."
                return
            }
            memberPublicKeys[row.did] = pubKey
            guard selectedCollaboratorDID == row.did else { return }
            model.sharedFolderSafetyNumberSelection = DriveSharedSafetyNumberSelection(
                did: row.did,
                handle: row.handle,
                localDID: account.id,
                localKey: localIdentity.publicKey,
                remoteKey: pubKey,
                keyChangedWarning: row.keyChangedWarning,
                isVerified: row.isVerified
            )
        } catch is CancellationError {}
        catch {
            self.error = DriveBrowser.describe(error)
        }
    }

    @MainActor
    private func persistPinVerification(did: String, newKey: DriveSharingPublicKey) async {
        guard let v3 = model.remoteStorage as? DriveV3Storage else { return }
        do {
            let keys = try await v3.store.keys()
            _ = try pinStore.confirmChangedKey(for: did, newKey: newKey, keys: keys, verified: true)
        } catch {}
    }

    @MainActor
    private func addCollaborator() async {
        guard let account = model.account, let v3 = model.remoteStorage as? DriveV3Storage else { return }
        let raw = AccountStore.normalizeHandle(recipientInput)
        guard !raw.isEmpty else { return }

        busyMessage = "Looking up sharing key…"
        error = nil
        statusNotice = nil
        defer { busyMessage = nil }

        do {
            let did: String
            if raw.hasPrefix("did:") {
                did = raw
            } else {
                did = try await account.client.resolveHandleToDID(handle: raw)
            }
            guard did != account.id else {
                error = "You are already the folder owner."
                return
            }

            let host = DriveSharedPetrelHost(account: account)
            let service = DriveSharedFolderService(host: host)

            if let mount = activeMount {
                guard mount.role == .admin,
                      mount.ownerDID == account.id,
                      let currentMemberList = loadedMemberList,
                      let currentVersion = activeKeyVersion,
                      let currentFolderKey = loadedKeysByVersion[currentVersion],
                      let ownerIdentity = localIdentity
                else {
                    error = "Refresh membership while unlocked as the folder owner before adding a collaborator."
                    return
                }
                guard !currentMemberList.members.contains(where: { $0.did == did }) else {
                    error = "This account is already a member of this shared folder."
                    return
                }

                busyMessage = "Adding \(raw) and rotating to Key v\(currentVersion + 1)…"
                let keys = try await v3.store.keys()
                var recipientKeys = memberPublicKeys
                recipientKeys[account.id] = ownerIdentity.publicKey
                for existing in currentMemberList.members where existing.did != account.id && recipientKeys[existing.did] == nil {
                    guard let fetched = try await service.fetchSharingKey(for: existing.did) else {
                        throw DriveError.recipientSharingNotEnabled(did: existing.handle ?? existing.did)
                    }
                    recipientKeys[existing.did] = fetched
                }

                var workingPinStore = pinStore
                let result = try await service.addMember(
                    did: did,
                    handle: raw,
                    role: newRecipientRole,
                    to: try SpaceRef(uriString: mount.spaceURI),
                    ownerDID: account.id,
                    ownerIdentity: ownerIdentity,
                    driveKeys: keys,
                    currentKeyVersion: currentVersion,
                    currentFolderKey: currentFolderKey,
                    currentMemberList: currentMemberList,
                    recipientKeys: recipientKeys,
                    pinStore: &workingPinStore
                )
                pinStore = workingPinStore
                loadedKeysByVersion[result.newKeyVersion] = result.newFolderKey
                activeKeyVersion = result.newKeyVersion
                loadedMemberList = result.memberList
                activeMembers = result.memberList.members
                if let fetched = try? await service.fetchSharingKey(for: did) {
                    memberPublicKeys[did] = fetched
                }
                recipientInput = ""
                statusNotice = "Added \(raw) and rotated folder key to v\(result.newKeyVersion)."
                if let addedRow = displayedCollaborators.first(where: { $0.did == did }) {
                    selectCollaborator(addedRow)
                }
            } else {
                guard !pendingRecipients.contains(where: { $0.did == did }) else {
                    error = "This account is already in the list."
                    return
                }
                guard let pubKey = try await service.fetchSharingKey(for: did) else {
                    throw DriveError.recipientSharingNotEnabled(did: raw)
                }
                let keys = try await v3.store.keys()
                let (verification, _) = try pinStore.evaluate(did: did, observedKey: pubKey, keys: keys)
                let changed: Bool
                let verified: Bool
                switch verification {
                case .keyChanged:
                    changed = true
                    verified = false
                case .matched(let pin):
                    changed = false
                    verified = pin.verifiedAt != nil
                case .newlyPinned:
                    changed = false
                    verified = false
                }
                let added = CollaboratorRow(
                    did: did,
                    handle: raw,
                    role: newRecipientRole,
                    publicKey: pubKey,
                    keyChangedWarning: changed,
                    confirmedKeyChange: !changed,
                    isVerified: verified,
                    isOwner: false
                )
                pendingRecipients.append(added)
                recipientInput = ""
                selectCollaborator(added)
            }
        } catch is CancellationError {}
        catch DriveError.vaultLocked {
            model.handleVaultLocked()
        } catch {
            self.error = DriveBrowser.describe(error)
        }
    }

    @MainActor
    private func createSharedFolder() async {
        guard let account = model.account, let v3 = model.remoteStorage as? DriveV3Storage else { return }
        busyMessage = "Creating encrypted shared folder…"
        error = nil
        statusNotice = nil
        defer { busyMessage = nil }

        do {
            let keys = try await v3.store.keys()
            var workingPinStore = pinStore
            for recipient in pendingRecipients where recipient.confirmedKeyChange {
                if let pubKey = recipient.publicKey {
                    _ = try workingPinStore.confirmChangedKey(
                        for: recipient.did,
                        newKey: pubKey,
                        keys: keys,
                        verified: recipient.isVerified
                    )
                }
            }
            pinStore = workingPinStore

            let service = DriveSharedFolderService(host: DriveSharedPetrelHost(account: account))
            let result = try await service.createSharedFolder(
                ownerDID: account.id,
                ownerHandle: account.handle,
                driveKeys: keys,
                recipients: pendingRecipients.map { ($0.did, $0.handle, $0.role) },
                pinStore: &workingPinStore
            )
            pinStore = workingPinStore

            activeMountOverride = result.mount
            loadedKeysByVersion = [1: result.folderKey]
            activeKeyVersion = 1
            loadedMemberList = result.memberList
            activeMembers = result.memberList.members
            for recipient in pendingRecipients {
                if let pubKey = recipient.publicKey {
                    memberPublicKeys[recipient.did] = pubKey
                }
                if recipient.isVerified {
                    verifiedMemberDIDs.insert(recipient.did)
                }
            }
            pendingRecipients = []
            statusNotice = "Encrypted shared folder created (\(result.space.uriString()))."
        } catch is CancellationError {}
        catch DriveError.vaultLocked {
            model.handleVaultLocked()
        } catch {
            self.error = DriveBrowser.describe(error)
        }
    }

    @MainActor
    private func changeActiveMemberRole(did memberDID: String, to newRole: DriveSharedRole, mount: DriveSharedMount) async {
        guard let account = model.account,
              mount.role == .admin,
              mount.ownerDID == account.id,
              let currentMemberList = loadedMemberList,
              let currentVersion = activeKeyVersion,
              let currentFolderKey = loadedKeysByVersion[currentVersion],
              let ownerIdentity = localIdentity
        else {
            error = "Refresh membership while unlocked as the folder owner before changing roles."
            return
        }

        busyMessage = "Updating role and rotating to Key v\(currentVersion + 1)…"
        error = nil
        statusNotice = nil
        defer { busyMessage = nil }

        do {
            let space = try SpaceRef(uriString: mount.spaceURI)
            let host = DriveSharedPetrelHost(account: account)
            let service = DriveSharedFolderService(host: host)

            var recipientKeys = memberPublicKeys
            recipientKeys[account.id] = ownerIdentity.publicKey
            for existing in currentMemberList.members where existing.did != account.id && recipientKeys[existing.did] == nil {
                guard let fetched = try await service.fetchSharingKey(for: existing.did) else {
                    throw DriveError.recipientSharingNotEnabled(did: existing.handle ?? existing.did)
                }
                recipientKeys[existing.did] = fetched
            }

            var demotedLastHead: Int?
            if let existing = currentMemberList.members.first(where: { $0.did == memberDID }),
               existing.role.canWrite && !newRole.canWrite {
                let orderedKeys = try loadedKeysByVersion
                    .sorted { $0.key > $1.key }
                    .map { try DriveV3Keys(drive: $0.value, space: space.uriString()) }
                let headRecords = try await host.listRecords(in: space, repo: memberDID, kind: .head)
                for listed in headRecords {
                    guard let raw = listed.record else { continue }
                    for keySet in orderedKeys {
                        if let head = try? DriveV3Codec.head(raw, key: listed.key, keySet) {
                            demotedLastHead = max(demotedLastHead ?? 0, head.sequence)
                            break
                        }
                    }
                }
            }

            let result = try await service.updateMemberRole(
                did: memberDID,
                to: newRole,
                in: space,
                ownerDID: account.id,
                ownerIdentity: ownerIdentity,
                currentKeyVersion: currentVersion,
                currentFolderKey: currentFolderKey,
                currentMemberList: currentMemberList,
                recipientKeys: recipientKeys,
                demotedEditorLastHead: demotedLastHead
            )
            loadedKeysByVersion[result.newKeyVersion] = result.newFolderKey
            activeKeyVersion = result.newKeyVersion
            loadedMemberList = result.memberList
            activeMembers = result.memberList.members
            let label = result.memberList.members.first(where: { $0.did == memberDID })?.handle ?? memberDID
            statusNotice = "Updated \(label) to \(newRole == .edit ? "Editor" : "Viewer") and rotated to Key v\(result.newKeyVersion)."
        } catch is CancellationError {}
        catch DriveError.vaultLocked {
            model.handleVaultLocked()
        } catch {
            self.error = DriveBrowser.describe(error)
        }
    }

    @MainActor
    private func executeRemoval(_ member: DriveSharedMember, mount: DriveSharedMount) async {
        guard let account = model.account,
              mount.role == .admin,
              mount.ownerDID == account.id,
              let currentMemberList = loadedMemberList,
              let currentVersion = activeKeyVersion,
              let currentFolderKey = loadedKeysByVersion[currentVersion],
              let ownerIdentity = localIdentity
        else {
            error = "Refresh membership while unlocked as the folder owner before removing a collaborator."
            return
        }

        busyMessage = "Revoking access and rotating to Key v\(currentVersion + 1)…"
        error = nil
        statusNotice = nil
        defer { busyMessage = nil }

        do {
            let space = try SpaceRef(uriString: mount.spaceURI)
            let host = DriveSharedPetrelHost(account: account)
            let service = DriveSharedFolderService(host: host)

            var recipientKeys: [String: DriveSharingPublicKey] = [account.id: ownerIdentity.publicKey]
            for remaining in currentMemberList.members where remaining.did != member.did && remaining.did != account.id {
                if let cached = memberPublicKeys[remaining.did] {
                    recipientKeys[remaining.did] = cached
                } else if let fetched = try await service.fetchSharingKey(for: remaining.did) {
                    recipientKeys[remaining.did] = fetched
                } else {
                    throw DriveError.recipientSharingNotEnabled(did: remaining.handle ?? remaining.did)
                }
            }

            let orderedKeys = try loadedKeysByVersion
                .sorted { $0.key > $1.key }
                .map { try DriveV3Keys(drive: $0.value, space: space.uriString()) }

            var removedLastHead: Int?
            var removedItems: [DriveV3Item] = []
            var removedContents: [UUID: [DriveV3Content]] = [:]
            var ownerBlobCIDs: Set<String> = []

            if member.role.canWrite {
                let headRecords = try await host.listRecords(in: space, repo: member.did, kind: .head)
                for listed in headRecords {
                    guard let raw = listed.record else { continue }
                    for keySet in orderedKeys {
                        if let head = try? DriveV3Codec.head(raw, key: listed.key, keySet) {
                            removedLastHead = max(removedLastHead ?? 0, head.sequence)
                            break
                        }
                    }
                }

                let itemRecords = try await host.listRecords(in: space, repo: member.did, kind: .item)
                for listed in itemRecords {
                    guard let raw = listed.record else { continue }
                    for keySet in orderedKeys {
                        if let (entry, _) = try? DriveV3Codec.entry(raw, key: listed.key, keySet),
                           case .item(let item) = entry {
                            removedItems.append(item)
                            break
                        }
                    }
                }

                let memberContentRecords = try await host.listRecords(in: space, repo: member.did, kind: .content)
                let memberContentByKey = Dictionary(
                    memberContentRecords.compactMap { entry in
                        entry.record.map { (entry.key, $0) }
                    },
                    uniquingKeysWith: { _, latest in latest }
                )
                for item in removedItems {
                    for version in item.versions {
                        var opened: [DriveV3Content] = []
                        for ref in version.content {
                            guard let raw = memberContentByKey[ref.key] else { continue }
                            for keySet in orderedKeys {
                                if let content = try? DriveV3Codec.content(raw, ref: ref, keySet) {
                                    opened.append(content)
                                    break
                                }
                            }
                        }
                        if !opened.isEmpty {
                            removedContents[version.id] = opened
                        }
                    }
                }

                if removalMode == .copyBeforeRemoval {
                    let ownerContentRecords = try await host.listRecords(in: space, repo: account.id, kind: .content)
                    for listed in ownerContentRecords {
                        guard let raw = listed.record,
                              case .object(let fields) = try? raw.toData(),
                              case .array(let blobs) = fields["blobs"] else { continue }
                        for blob in blobs {
                            if case .object(let dict) = blob {
                                if case .link(let refLink) = dict["ref"] {
                                    ownerBlobCIDs.insert(refLink.cid.string)
                                } else if case .object(let refObj) = dict["ref"],
                                          let cid = refObj["$link"]?.stringValue {
                                    ownerBlobCIDs.insert(cid)
                                }
                            }
                        }
                    }
                }
            }

            let result = try await service.removeMember(
                did: member.did,
                from: space,
                ownerDID: account.id,
                ownerIdentity: ownerIdentity,
                currentKeyVersion: currentVersion,
                currentFolderKey: currentFolderKey,
                currentMemberList: currentMemberList,
                recipientKeys: recipientKeys,
                removedEditorLastHead: removedLastHead,
                removedEditorItems: removedItems,
                removedEditorContents: removedContents,
                ownerExistingBlobCIDs: ownerBlobCIDs,
                mode: removalMode
            )

            loadedKeysByVersion[result.newKeyVersion] = result.newFolderKey
            activeKeyVersion = result.newKeyVersion
            let opened = try result.newFolderKeyRecord.openWithFolderKey(result.newFolderKey, spaceURI: space.uriString())
            loadedMemberList = opened.memberList
            activeMembers = opened.memberList.members
            stagedRemoval = nil
            if selectedCollaboratorDID == member.did {
                selectedCollaboratorDID = nil
                model.sharedFolderSafetyNumberSelection = nil
            }

            let label = member.handle ?? member.did
            if !result.atRiskItemNames.isEmpty {
                statusNotice = "Removed \(label) and rotated to Key v\(result.newKeyVersion). Files still needing copies: \(result.atRiskItemNames.joined(separator: ", "))."
            } else if !result.copiedBlobCIDs.isEmpty {
                statusNotice = "Copied \(result.copiedBlobCIDs.count) unique blob\(result.copiedBlobCIDs.count == 1 ? "" : "s"), removed \(label), and rotated to Key v\(result.newKeyVersion)."
            } else {
                statusNotice = "Removed \(label) and rotated folder key to Key v\(result.newKeyVersion)."
            }
        } catch is CancellationError {
            return
        } catch DriveError.vaultLocked {
            model.handleVaultLocked()
        } catch {
            self.error = DriveBrowser.describe(error)
        }
    }
}

// MARK: - Docked Right-Pane Safety Number Inspector

/// Docked `264–350pt` right inspector pane displaying the 60-digit symmetric safety number
/// (`DriveSafetyNumber.compute`, 12 groups of 5 SF Mono digits) whenever a collaborator row
/// is selected in `DriveSharedFolderLensView`.
struct DriveSharedFolderSafetyInspectorView: View {
    @Bindable var model: DriveBrowser

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @State private var copiedSafetyNumber = false
    @State private var copyResetToken = 0

    var body: some View {
        if let selection = model.sharedFolderSafetyNumberSelection {
            let safetyNumber = DriveSafetyNumber.compute(
                localDID: selection.localDID,
                localKey: selection.localKey,
                remoteDID: selection.did,
                remoteKey: selection.remoteKey
            )
            let displayName = selection.handle ?? selection.did

            VStack(alignment: .leading, spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack(alignment: .top, spacing: 10) {
                            LabyrinthVaultEmblem(
                                systemImage: "checkmark.shield.fill",
                                accent: .indigo,
                                size: 36
                            )
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Verify Safety Number")
                                    .font(.headline)
                                Text(displayName)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer(minLength: 0)
                        }

                        Text("Compare this 60-digit safety number with \(displayName) over an out-of-band channel (in person, phone, or Signal) to confirm end-to-end encryption.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        if selection.keyChangedWarning && !selection.isVerified {
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(DriveTheme.conflictAmber)
                                    .padding(.top, 2)
                                Text("Sharing key changed since first seen. Confirm these digits before trusting the new key.")
                                    .font(.caption)
                                    .foregroundStyle(DriveTheme.conflictAmber)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                DriveTheme.bannerFill(
                                    for: DriveTheme.conflictAmber,
                                    colorScheme: colorScheme,
                                    contrast: contrast,
                                    reduceTransparency: reduceTransparency
                                ),
                                in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                            )
                        }

                        LazyVGrid(
                            columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4),
                            spacing: 6
                        ) {
                            ForEach(Array(safetyNumber.groups.enumerated()), id: \.offset) { _, group in
                                Text(group)
                                    .font(.system(.callout, design: .monospaced).weight(.medium))
                                    .monospacedDigit()
                                    .padding(.vertical, 6)
                                    .frame(maxWidth: .infinity)
                                    .background(
                                        DriveTheme.recessedFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency),
                                        in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
                                            .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
                                    )
                            }
                        }
                        .padding(10)
                        .background(
                            DriveTheme.workspaceCanvas,
                            in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                                .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
                        )
                        .textSelection(.enabled)

                        if selection.isVerified {
                            Label("Verified", systemImage: "checkmark.circle.fill")
                                .font(.callout.weight(.medium))
                                .foregroundStyle(DriveTheme.encryptedGreen)
                        }
                    }
                    .padding(18)
                }

                Divider()

                VStack(spacing: 8) {
                    Button {
                        guard PasteboardHelper.copyString(safetyNumber.formatted) else { return }
                        copiedSafetyNumber = true
                        copyResetToken += 1
                    } label: {
                        Label(
                            copiedSafetyNumber ? "Copied" : "Copy Safety Number",
                            systemImage: copiedSafetyNumber ? "checkmark" : "doc.on.doc"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .foregroundStyle(copiedSafetyNumber ? DriveTheme.encryptedGreen : .primary)
                    .task(id: copyResetToken) {
                        guard copyResetToken > 0 else { return }
                        try? await Task.sleep(for: .seconds(1.8))
                        if !Task.isCancelled {
                            copiedSafetyNumber = false
                        }
                    }

                    Button {
                        model.onConfirmSharedCollaboratorVerification?(selection.did)
                    } label: {
                        Label(
                            selection.isVerified ? "Verified" : "Mark as Verified",
                            systemImage: "checkmark.circle"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(selection.isVerified)
                }
                .padding(18)
            }
            .background(DriveTheme.chromeFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))
        } else {
            VStack(spacing: 10) {
                LabyrinthVaultEmblem(
                    systemImage: "checkmark.shield.fill",
                    accent: .indigo,
                    size: 40
                )
                Text("Safety Number Verification")
                    .font(.headline)
                Text("Select a collaborator in the roster to inspect and verify their 60-digit symmetric safety number.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)
            .background(DriveTheme.chromeFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))
        }
    }
}
