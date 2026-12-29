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
                    readOnly: false,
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
        HStack(spacing: 12) {
            Button {
                open(spaceURI: drive.spaceURI)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "person.3.fill")
                        .font(.title2)
                        .foregroundStyle(drive.policyValid ? Color.accentColor : Color.orange)
                        .frame(width: 28)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(drive.driveName)
                                .fontWeight(.medium)
                                .lineLimit(1)
                            Label("Labyrinth E2EE", systemImage: "lock.shield.fill")
                                .font(.caption2)
                                .foregroundStyle(.green)
                            if !drive.policyValid {
                                Label("Policy invalid", systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            }
                        }
                        Text("\(drive.groupDisplayName) · \(drive.groupDID)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if !drive.roleGrants.isEmpty {
                            Text("Roles: \(roleSummaryText(drive.roleGrants))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(!drive.policyValid)

            Spacer(minLength: 8)

            if let finderController, !finderController.isDisabled, drive.policyValid {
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

            Button("Open") {
                open(spaceURI: drive.spaceURI)
            }
            .disabled(!drive.policyValid)
        }
        .padding(.vertical, 4)
    }

    private func resolvedMetadata(for spaceURI: String) -> TeamDriveMetadata? {
        if let found = model.drive(for: spaceURI) {
            return found.metadata
        }
        guard let ref = try? SpaceRef(uriString: spaceURI),
              ref.spaceType == DriveV3GroupHost.teamDriveSpaceType
        else { return nil }
        return TeamDriveMetadata(
            spaceURI: ref.uriString(),
            groupDID: ref.spaceDID,
            groupHandle: nil,
            groupDisplayName: ref.spaceDID,
            driveName: "Team Drive · \(ref.skey.prefix(8))",
            roleGrants: [],
            publicRead: false,
            unlisted: true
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
    @State private var selectedGroupDID: String
    @State private var driveName = ""
    @State private var skey = UUID().uuidString.lowercased()
    @State private var roleDrafts = TeamDriveRoleGrantDraft.defaultDrafts
    @State private var unlisted = true
    @State private var pendingCode: LabyrinthRecoveryCode?
    @State private var pendingChallenge: LabyrinthRecoveryVerificationChallenge?
    @State private var pendingFirstAnswer = ""
    @State private var pendingSecondAnswer = ""
    @State private var pendingHasRecordedCard = false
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

    private var hasValidRoles: Bool {
        (try? TeamDriveRoleGrantDraft.validatedGrants(from: roleDrafts)) != nil
    }

    private var plannedSpaceURI: String? {
        Self.plannedTeamDriveSpaceURI(groupDID: selectedGroupDID, skey: skey)
    }

    private var canSubmit: Bool {
        guard let pendingChallenge, pendingCode != nil else { return false }
        return !isCreating
            && selectedGroupDID.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("did:")
            && !skey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && hasValidRoles
            && pendingHasRecordedCard
            && pendingChallenge.isSatisfied(first: pendingFirstAnswer, second: pendingSecondAnswer)
    }

    nonisolated static func plannedTeamDriveSpaceURI(groupDID: String, skey: String) -> String? {
        let trimmedDID = groupDID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedKey = skey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedDID.hasPrefix("did:"), !trimmedKey.isEmpty else { return nil }
        return try? SpaceRef(
            spaceDID: trimmedDID,
            spaceType: DriveV3GroupHost.teamDriveSpaceType,
            skey: trimmedKey
        ).uriString()
    }

    nonisolated static func prepareRecoveryCeremony(
        from raw: String
    ) -> (code: LabyrinthRecoveryCode, challenge: LabyrinthRecoveryVerificationChallenge)? {
        guard let parsed = LabyrinthRecoveryCode.parse(raw),
              let challenge = LabyrinthRecoveryVerificationChallenge(code: parsed)
        else { return nil }
        return (parsed, challenge)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("New Team Shared Drive", systemImage: "person.3.fill")
                .font(.title2.bold())

            Text("Creates a strictly private (`publicRead: false`) `blue.catbird.drive.team` Space governed by `org.atgrp.policy` and initializes its Labyrinth end-to-end encryption vault.")
                .font(.callout)
                .foregroundStyle(.secondary)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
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
                        if let pendingCode, let pendingChallenge {
                            Text("Save this 40-character recovery code and share it with authorized team members through a separate secure channel. It is never uploaded to the group host.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            LabyrinthRecoveryCardView(
                                code: pendingCode,
                                challenge: pendingChallenge,
                                accountHandle: account.handle,
                                spaceURI: plannedSpaceURI,
                                firstAnswer: $pendingFirstAnswer,
                                secondAnswer: $pendingSecondAnswer,
                                hasRecordedCard: $pendingHasRecordedCard,
                                disabled: isCreating
                            )
                        } else {
                            Button("Generate Labyrinth Recovery Code…") {
                                do {
                                    let raw = try DriveSpaceCipher.generateRecoveryCode()
                                    guard let prepared = Self.prepareRecoveryCeremony(from: raw) else {
                                        self.error = DriveBrowser.describe(DriveError.invalidCode)
                                        return
                                    }
                                    pendingCode = prepared.code
                                    pendingChallenge = prepared.challenge
                                    pendingFirstAnswer = ""
                                    pendingSecondAnswer = ""
                                    pendingHasRecordedCard = false
                                    error = nil
                                } catch {
                                    self.error = DriveBrowser.describe(error)
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 2)
            }
            .scrollBounceBehavior(.basedOnSize)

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
        .frame(
            minHeight: pendingCode != nil ? 620 : 480,
            idealHeight: pendingCode != nil ? 680 : 520,
            maxHeight: 760
        )
        .interactiveDismissDisabled(isCreating)
        .onDisappear { clearPendingRecoveryBuffers() }
    }

    private func clearPendingRecoveryBuffers() {
        pendingCode = nil
        pendingChallenge = nil
        pendingFirstAnswer = ""
        pendingSecondAnswer = ""
        pendingHasRecordedCard = false
    }

    private func createDrive() {
        guard let pendingCode else { return }
        let canonicalCode = pendingCode.canonicalV2Code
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
                    recoveryCode: canonicalCode,
                    account: account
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
