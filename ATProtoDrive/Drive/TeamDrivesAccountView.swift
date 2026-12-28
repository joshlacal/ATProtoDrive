import Petrel
import SwiftUI

struct TeamDrivesAccountView: View {
    let account: AccountStore.Account
    let session: BrowserSession
    let refreshToken: Int
    let library: DriveLibrary
    let queue: TransferQueue

    @Environment(AccountStore.self) private var accounts
    @Environment(DriveFinderController.self) private var finderController: DriveFinderController?
    @State private var model = TeamDrivesModel()
    @State private var customAddress = ""
    @State private var customError: String?
    @State private var showingCreateSheet = false
    @State private var showingHostConfig = false

    private var source: BrowserSource { .account(did: account.id, destination: .teamDrives) }

    private var openedSpaceURI: String? {
        guard session.path?.source == source else { return nil }
        return session.path?.driveTeamSpaceURI
    }

    var body: some View {
        content
            .task(id: refreshToken) {
                let spaceList = accounts.spaceModel(for: account.id)
                if spaceList.spaces.isEmpty && !spaceList.isLoading {
                    await spaceList.load(account: account)
                }
                await model.load(account: account, knownSpaces: spaceList.spaces)
            }
            .sheet(isPresented: $showingCreateSheet) {
                CreateTeamDriveSheet(
                    account: account,
                    model: model
                ) { created in
                    showingCreateSheet = false
                    open(spaceURI: created.spaceURI)
                }
            }
    }

    @ViewBuilder
    private var content: some View {
        if let uri = openedSpaceURI,
           let drive = resolvedMetadata(for: uri),
           let storage = try? model.makeStorage(for: drive, account: account) {
            VStack(spacing: 0) {
                openedHeader(for: drive)
                Divider()
                DriveWorkspace(
                    session: session,
                    refreshToken: refreshToken,
                    storage: storage,
                    library: library,
                    queue: queue,
                    account: account,
                    readOnly: !drive.canWrite,
                    teamDrive: drive
                )
                .id(uri)
            }
        } else {
            overviewList
        }
    }

    private func openedHeader(for drive: TeamDriveMetadata) -> some View {
        HStack(spacing: 12) {
            Button("Team Drives", systemImage: "chevron.left") {
                session.navigate(to: BrowserPath(source: source))
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(drive.displayTitle)
                        .font(.headline)
                        .lineLimit(1)
                    Label("Labyrinth E2EE", systemImage: "lock.shield.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.green.opacity(0.12), in: .capsule)
                    if !drive.canWrite {
                        Label("Read-only", systemImage: "eye")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.secondary.opacity(0.12), in: .capsule)
                    }
                }
                HStack(spacing: 8) {
                    Text("Authority: \(drive.groupDID)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    if !drive.roleGrants.isEmpty {
                        Text("·")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                        Text(roleSummaryText(drive.roleGrants))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }
            Spacer(minLength: 8)
            if let finderController, !finderController.isDisabled {
                let mounted = finderController.isMounted(forTeamSpaceURI: drive.spaceURI)
                Button {
                    Task {
                        if mounted {
                            await finderController.openInFinder(
                                domainID: finderController.domainID(forTeamSpaceURI: drive.spaceURI)
                            )
                        } else {
                            await finderController.mountTeamDrive(
                                drive: drive,
                                accountDID: account.id,
                                handle: account.handle
                            )
                        }
                    }
                } label: {
                    Label(
                        mounted ? "Open in Finder" : "Mount in Finder",
                        systemImage: mounted ? "folder" : "folder.badge.plus"
                    )
                }
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var overviewList: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Team Shared Drives")
                        .font(.title2.bold())
                    Text("End-to-end encrypted drives governed by Atmosphere Groups (`org.atgrp.policy`).")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Group Host…", systemImage: "server.rack") {
                    showingHostConfig.toggle()
                }
                .popover(isPresented: $showingHostConfig, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Atmosphere Group Host")
                            .font(.headline)
                        TextField("https://groups.tidder.online", text: $model.groupHostOrigin)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 280)
                        HStack {
                            Spacer()
                            Button("Reload") {
                                showingHostConfig = false
                                Task {
                                    let spaceList = accounts.spaceModel(for: account.id)
                                    await model.load(account: account, knownSpaces: spaceList.spaces)
                                }
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    .padding(14)
                }
                Button("New Team Drive…", systemImage: "plus") {
                    showingCreateSheet = true
                }
                .buttonStyle(.borderedProminent)
            }

            HStack {
                TextField("Open Team Drive Space URI (at:space/…/blue.catbird.drive.team/…)", text: $customAddress)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { openCustomAddress() }
                Button("Open") { openCustomAddress() }
                    .disabled(customAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let customError {
                Text(customError)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }

            Divider()

            if model.isLoading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Discovering Atmosphere Groups and Team Shared Drives…")
                        .foregroundStyle(.secondary)
                }
            }
            if let error = model.error {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            if model.drives.isEmpty && !model.isLoading {
                ContentUnavailableView {
                    Label("No Team Shared Drives", systemImage: "person.3")
                } description: {
                    Text(model.groups.isEmpty
                         ? "No Atmosphere Groups with Team Shared Drives were found on \(model.groupHostOrigin). Create a new Team Drive or paste a `blue.catbird.drive.team` Space URI above."
                         : "Found \(model.groups.count) Atmosphere \(model.groups.count == 1 ? "Group" : "Groups") without a Team Shared Drive Space yet.")
                } actions: {
                    Button("New Team Drive…") {
                        showingCreateSheet = true
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                List(model.drives) { drive in
                    teamDriveRow(drive)
                }
                .listStyle(.inset)
            }
        }
        .padding(20)
        .navigationTitle("Team Drives")
        .navigationSubtitle(account.handle)
    }

    private func teamDriveRow(_ drive: DiscoveredTeamDriveSpace) -> some View {
        let isValid = drive.inspectionStatus.isValid
        let isRetrying = model.retryingSpaceURIs.contains(drive.spaceURI)
        let iconColor: Color = switch drive.inspectionStatus {
        case .valid: .accentColor
        case .policyInvalid: .orange
        case .fetchFailed: .red
        }

        return HStack(spacing: 12) {
            Button {
                open(spaceURI: drive.spaceURI)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "person.3.fill")
                        .font(.title2)
                        .foregroundStyle(iconColor)
                        .frame(width: 28)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(drive.driveName)
                                .fontWeight(.medium)
                                .lineLimit(1)
                            Label("Labyrinth E2EE", systemImage: "lock.shield.fill")
                                .font(.caption2)
                                .foregroundStyle(.green)
                            switch drive.inspectionStatus {
                            case .valid:
                                if !drive.canWrite {
                                    Label("Read-only", systemImage: "eye")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            case .policyInvalid:
                                Label("Policy invalid", systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            case .fetchFailed:
                                Label("Unavailable", systemImage: "exclamationmark.icloud.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.red)
                            }
                        }
                        Text("\(drive.groupDisplayName) · \(drive.groupDID)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        switch drive.inspectionStatus {
                        case .valid:
                            if !drive.roleGrants.isEmpty {
                                Text("Roles: \(roleSummaryText(drive.roleGrants))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        case .policyInvalid(let reason):
                            Text(reason)
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .lineLimit(2)
                        case .fetchFailed(let message):
                            Text(message)
                                .font(.caption)
                                .foregroundStyle(.red)
                                .lineLimit(2)
                        }
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(!isValid)

            Spacer(minLength: 8)

            if let finderController, !finderController.isDisabled, isValid {
                let mounted = finderController.isMounted(forTeamSpaceURI: drive.spaceURI)
                Button(mounted ? "In Finder" : "Mount in Finder", systemImage: mounted ? "checkmark.circle.fill" : "folder.badge.plus") {
                    Task {
                        if mounted {
                            await finderController.openInFinder(
                                domainID: finderController.domainID(forTeamSpaceURI: drive.spaceURI)
                            )
                        } else {
                            await finderController.mountTeamDrive(
                                drive: drive.metadata,
                                accountDID: account.id,
                                handle: account.handle
                            )
                        }
                    }
                }
                .controlSize(.small)
            }

            if case .fetchFailed = drive.inspectionStatus {
                if isRetrying {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Button("Retry") {
                        Task {
                            await model.retryInspection(for: drive.spaceURI, account: account)
                        }
                    }
                }
            } else {
                Button("Open") {
                    open(spaceURI: drive.spaceURI)
                }
                .disabled(!isValid)
            }
        }
        .padding(.vertical, 4)
    }

    private func resolvedMetadata(for spaceURI: String) -> TeamDriveMetadata? {
        if let found = model.drive(for: spaceURI) {
            return found.metadata
        }
        let normalized = TeamDriveLocalStore.normalizedSpaceURI(spaceURI)
        guard let ref = try? SpaceRef(uriString: normalized),
              ref.spaceType == DriveV3GroupHost.teamDriveSpaceType
        else { return nil }
        let savedName = TeamDriveLocalStore.resolvedDisplayName(
            for: ref,
            accountDID: account.id,
            userDefaults: model.userDefaults
        )
        return TeamDriveMetadata(
            spaceURI: ref.uriString(),
            groupDID: ref.spaceDID,
            groupHandle: nil,
            groupDisplayName: ref.spaceDID,
            driveName: savedName,
            roleGrants: [],
            publicRead: false,
            unlisted: true,
            canWrite: false
        )
    }

    private func open(spaceURI: String) {
        var path = BrowserPath(source: source)
        path.driveTeamSpaceURI = spaceURI
        session.navigate(to: path)
    }

    private func openCustomAddress() {
        let candidate = customAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { return }
        customError = nil
        Task {
            do {
                let drive = try await model.openCustomSpace(uri: candidate, account: account)
                customAddress = ""
                open(spaceURI: drive.spaceURI)
            } catch {
                customError = DriveBrowser.describe(error)
            }
        }
    }

    private func roleSummaryText(_ grants: [SpaceGroupRoleGrant]) -> String {
        grants.map { grant in
            let access: String
            switch (grant.read, grant.write) {
            case (true, true): access = "R/W"
            case (true, false): access = "R"
            case (false, true): access = "W"
            case (false, false): access = grant.permissions.joined(separator: ",")
            }
            return "\(grant.role) (\(access))"
        }
        .joined(separator: ", ")
    }
}

/// Creation sheet that invokes `DriveV3TeamDriveBridge.createTeamDriveSpace` with private
/// `org.atgrp.policy` grants, rejects empty role lists, and guides Labyrinth vault initialization.
struct CreateTeamDriveSheet: View {
    let account: AccountStore.Account
    let model: TeamDrivesModel
    let onCreated: (DiscoveredTeamDriveSpace) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(AccountStore.self) private var accounts
    @State private var selectedGroupDID: String
    @State private var driveName = ""
    @State private var skey = UUID().uuidString.lowercased()
    @State private var roleDrafts = TeamDriveRoleGrantDraft.defaultDrafts
    @State private var unlisted = true
    @State private var recoveryCode: String?
    @State private var confirmedSaved = false
    @State private var isCreating = false
    @State private var error: String?

    init(
        account: AccountStore.Account,
        model: TeamDrivesModel,
        onCreated: @escaping (DiscoveredTeamDriveSpace) -> Void
    ) {
        self.account = account
        self.model = model
        self.onCreated = onCreated
        _selectedGroupDID = State(initialValue: model.groups.first?.did ?? account.id)
    }

    private var selectedGroup: DiscoveredAtmosphereGroup? {
        model.groups.first { $0.did == selectedGroupDID }
    }

    private var trimmedGroupDID: String {
        selectedGroupDID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var signingAccount: AccountStore.Account? {
        TeamDrivesModel.resolveSigningAccount(
            for: trimmedGroupDID,
            currentAccount: account,
            availableAccounts: accounts.accounts
        )
    }

    private var hasValidRoles: Bool {
        (try? TeamDriveRoleGrantDraft.validatedGrants(from: roleDrafts)) != nil
    }

    private var canSubmit: Bool {
        !isCreating
            && trimmedGroupDID.hasPrefix("did:")
            && signingAccount != nil
            && !skey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && hasValidRoles
            && recoveryCode != nil
            && confirmedSaved
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("New Team Shared Drive", systemImage: "person.3.fill")
                .font(.title2.bold())

            Text("Creates a strictly private (`publicRead: false`) `blue.catbird.drive.team` Space governed by `org.atgrp.policy` and initializes its Labyrinth end-to-end encryption vault.")
                .font(.callout)
                .foregroundStyle(.secondary)

            Divider()

            Form {
                if !model.groups.isEmpty {
                    Picker("Atmosphere Group", selection: $selectedGroupDID) {
                        ForEach(model.groups) { group in
                            Text("\(group.displayName) (\(group.did))").tag(group.did)
                        }
                        if !model.groups.contains(where: { $0.did == account.id }) {
                            Text("Current Account (\(account.id))").tag(account.id)
                        }
                    }
                } else {
                    TextField("Group Authority DID", text: $selectedGroupDID)
                        .font(.body.monospaced())
                }

                TextField("Display Name", text: $driveName, prompt: Text("Engineering Docs"))
                TextField("Space Key (skey)", text: $skey)
                    .font(.body.monospaced())
                Toggle("Unlisted Space", isOn: $unlisted)
            }
            .formStyle(.columns)

            Divider()

            if trimmedGroupDID.hasPrefix("did:"), signingAccount == nil {
                Label(
                    "Creating a Space under \(trimmedGroupDID) requires signing into that group authority account in ATProtoDrive.",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.callout)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Role Grants (org.atgrp.policy)")
                        .font(.headline)
                    Spacer()
                    Button("Add Role", systemImage: "plus") {
                        roleDrafts.append(TeamDriveRoleGrantDraft(role: "", read: true, write: false))
                    }
                    .controlSize(.small)
                }

                ForEach($roleDrafts) { $draft in
                    HStack(spacing: 10) {
                        TextField("Role name", text: $draft.role)
                            .textFieldStyle(.roundedBorder)
                        Toggle("Read", isOn: $draft.read)
                            .toggleStyle(.checkbox)
                        Toggle("Write", isOn: $draft.write)
                            .toggleStyle(.checkbox)
                        Button("Remove", systemImage: "minus.circle") {
                            roleDrafts.removeAll { $0.id == draft.id }
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                    }
                }

                if !hasValidRoles {
                    Label("Add at least one unique role with Read or Write access. Empty role lists are rejected.", systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Label("Labyrinth Encryption Vault", systemImage: "lock.shield.fill")
                    .font(.headline)
                if let recoveryCode {
                    Text("Save this 40-character recovery code and share it with authorized team members through a separate secure channel. It is never uploaded to the group host.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Text(recoveryCode)
                        .font(.body.monospaced())
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
                        .textSelection(.enabled)
                    HStack {
                        Button("Copy Code", systemImage: "doc.on.doc") {
                            _ = DriveWorkspace.copyRecoveryCode(recoveryCode)
                        }
                        Spacer()
                    }
                    Toggle("I have saved this 40-character Labyrinth recovery code", isOn: $confirmedSaved)
                } else {
                    Button("Generate Labyrinth Recovery Code…") {
                        do {
                            recoveryCode = try DriveSpaceCipher.generateRecoveryCode()
                            confirmedSaved = false
                            error = nil
                        } catch {
                            self.error = DriveBrowser.describe(error)
                        }
                    }
                }
            }

            if let error {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }

            HStack {
                if isCreating {
                    ProgressView("Creating encrypted Team Drive…")
                        .controlSize(.small)
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isCreating)
                Button("Create Encrypted Team Drive") {
                    createDrive()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!canSubmit)
            }
        }
        .padding(22)
        .frame(width: 540)
        .interactiveDismissDisabled(isCreating)
        .onDisappear { recoveryCode = nil }
    }

    private func createDrive() {
        guard let recoveryCode else { return }
        isCreating = true
        error = nil
        let targetDID = selectedGroupDID.trimmingCharacters(in: .whitespacesAndNewlines)
        let groupHandle = selectedGroup?.handle ?? (targetDID == account.id ? account.handle : nil)
        let groupName = selectedGroup?.displayName ?? groupHandle ?? targetDID
        Task {
            do {
                let created = try await model.createTeamDrive(
                    groupDID: targetDID,
                    groupHandle: groupHandle,
                    groupDisplayName: groupName,
                    driveName: driveName,
                    skey: skey,
                    drafts: roleDrafts,
                    unlisted: unlisted,
                    recoveryCode: recoveryCode,
                    account: account,
                    availableAccounts: accounts.accounts
                )
                isCreating = false
                onCreated(created)
            } catch {
                isCreating = false
                self.error = DriveBrowser.describe(error)
            }
        }
    }
}
