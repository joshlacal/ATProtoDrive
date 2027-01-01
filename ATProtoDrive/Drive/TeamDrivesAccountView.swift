import Petrel
import SwiftUI
import DriveCore

/// Summarizes Finder File Provider mount and sync readiness for a Team Shared Drive.
enum TeamDriveFinderReadiness: Equatable, Sendable {
    case unavailable
    case mounting
    case notMounted
    case mountedUpToDate
    case syncing
    case pendingUpload(Int)
    case vaultLocked
    case paused
    case needsAttention(String)

    nonisolated static func evaluate(
        isControllerDisabled: Bool,
        isMounted: Bool,
        isBusy: Bool,
        syncStatus: DriveDomainSyncStatus?
    ) -> TeamDriveFinderReadiness {
        guard !isControllerDisabled else { return .unavailable }
        if isBusy { return .mounting }
        guard isMounted else { return .notMounted }
        guard let syncStatus else { return .mountedUpToDate }
        switch syncStatus.state {
        case .upToDate:
            return .mountedUpToDate
        case .syncing:
            return .syncing
        case .pendingUpload:
            return .pendingUpload(syncStatus.pendingChangesCount)
        case .vaultLocked:
            return .vaultLocked
        case .paused:
            return .paused
        case .offline:
            return .needsAttention("Offline")
        case .limited:
            return .needsAttention("Waiting for server")
        case .conflict:
            return .needsAttention("Sync conflict")
        case .authRequired:
            return .needsAttention("Sign-in required")
        case .error:
            return .needsAttention("Sync error")
        }
    }

    var label: String {
        switch self {
        case .unavailable: "Finder Disabled"
        case .mounting: "Updating Finder…"
        case .notMounted: "Not in Finder"
        case .mountedUpToDate: "Ready in Finder"
        case .syncing: "Syncing in Finder"
        case .pendingUpload(let count):
            count > 0 ? "Finder · \(count) pending" : "Finder · Pending"
        case .vaultLocked: "Finder · Vault Locked"
        case .paused: "Finder · Paused"
        case .needsAttention(let detail): "Finder · \(detail)"
        }
    }

    var systemImage: String {
        switch self {
        case .unavailable: "folder.badge.minus"
        case .mounting, .syncing: "arrow.triangle.2.circlepath"
        case .notMounted: "folder.badge.plus"
        case .mountedUpToDate: "checkmark.circle.fill"
        case .pendingUpload: "icloud.and.arrow.up"
        case .vaultLocked: "lock.fill"
        case .paused: "pause.circle"
        case .needsAttention: "exclamationmark.triangle.fill"
        }
    }
}

/// Distinct semantic permission pill for `org.atgrp.policy` role grants.
struct TeamDriveRoleBadge: View {
    let grant: SpaceGroupRoleGrant

    private enum RoleTier {
        case ownerOrAdmin
        case editor
        case viewer
    }

    private var tier: RoleTier {
        let lower = grant.role.lowercased()
        if lower == "owner" || lower == "admin" || lower == "administrator" {
            return .ownerOrAdmin
        }
        if grant.write {
            return .editor
        }
        return .viewer
    }

    private var accessSuffix: String {
        switch (grant.read, grant.write) {
        case (true, true): "R/W"
        case (true, false): "Read"
        case (false, true): "Write"
        case (false, false): grant.permissions.joined(separator: ",")
        }
    }

    private var tint: Color {
        switch tier {
        case .ownerOrAdmin: .indigo
        case .editor: DriveTheme.systemAccent
        case .viewer: .secondary
        }
    }

    private var symbolName: String {
        switch tier {
        case .ownerOrAdmin: "shield.fill"
        case .editor: "pencil"
        case .viewer: "eye"
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbolName)
                .font(.system(size: 9, weight: .semibold))
            Text(grant.role)
                .font(.caption2.weight(.semibold))
            if !accessSuffix.isEmpty {
                Text(accessSuffix)
                    .font(.caption2)
                    .foregroundStyle(tint.opacity(0.85))
            }
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(tint.opacity(0.13), in: Capsule())
    }
}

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
    @State private var preselectedGroupDID: String?
    @State private var showingHostConfig = false
    @State private var copiedURI: String?
    @State private var copyResetToken = UUID()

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
                    model: model,
                    initialGroupDID: preselectedGroupDID
                ) { created in
                    showingCreateSheet = false
                    preselectedGroupDID = nil
                    open(spaceURI: created.spaceURI)
                }
            }
            .task(id: copyResetToken) {
                guard copiedURI != nil else { return }
                do { try await Task.sleep(for: .seconds(1.8)) } catch { return }
                copiedURI = nil
            }
    }

    @ViewBuilder
    private var content: some View {
        if let uri = openedSpaceURI,
           let drive = resolvedMetadata(for: uri),
           let storage = try? model.makeStorage(for: drive, account: account, library: library) {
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

    private func readiness(for spaceURI: String) -> TeamDriveFinderReadiness {
        guard let finderController else { return .unavailable }
        let domainID = finderController.domainID(forTeamSpaceURI: spaceURI)
        return TeamDriveFinderReadiness.evaluate(
            isControllerDisabled: finderController.isDisabled,
            isMounted: finderController.isMounted(forTeamSpaceURI: spaceURI),
            isBusy: finderController.busyDomainIDs.contains(domainID),
            syncStatus: finderController.status(forTeamSpaceURI: spaceURI)
        )
    }

    private func readinessTint(_ state: TeamDriveFinderReadiness) -> Color {
        switch state {
        case .mountedUpToDate: DriveTheme.encryptedGreen
        case .mounting, .syncing: DriveTheme.systemAccent
        case .pendingUpload, .needsAttention: DriveTheme.conflictAmber
        case .vaultLocked: .indigo
        case .paused, .notMounted, .unavailable: .secondary
        }
    }

    private func openedHeader(for drive: TeamDriveMetadata) -> some View {
        let finderState = readiness(for: drive.spaceURI)
        let isCopied = copiedURI == drive.spaceURI

        return HStack(spacing: 12) {
            Button("Team Drives", systemImage: "chevron.left") {
                session.navigate(to: BrowserPath(source: source))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(drive.displayTitle)
                        .font(.headline)
                        .lineLimit(1)
                    Label("Labyrinth E2EE", systemImage: "lock.shield.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(DriveTheme.encryptedGreen)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(DriveTheme.encryptedGreen.opacity(0.12), in: Capsule())
                    if !drive.canWrite {
                        Label("Read-only", systemImage: "eye")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(.secondary.opacity(0.12), in: Capsule())
                    }
                    if finderState != .unavailable && finderState != .notMounted {
                        Label(finderState.label, systemImage: finderState.systemImage)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(readinessTint(finderState))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(readinessTint(finderState).opacity(0.12), in: Capsule())
                    }
                }
                HStack(spacing: 6) {
                    Text("Authority: \(drive.groupDID)")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    if !drive.roleGrants.isEmpty {
                        ForEach(Array(drive.roleGrants.prefix(3).enumerated()), id: \.offset) { _, grant in
                            TeamDriveRoleBadge(grant: grant)
                        }
                    }
                }
            }

            Spacer(minLength: 8)

            Button(
                isCopied ? "Copied" : "Copy URI",
                systemImage: isCopied ? "checkmark" : "doc.on.doc"
            ) {
                copySpaceURI(drive.spaceURI)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .foregroundStyle(isCopied ? DriveTheme.encryptedGreen : .primary)
            .help("Copy Team Drive Space URI")

            if let finderController, !finderController.isDisabled {
                let mounted = finderController.isMounted(forTeamSpaceURI: drive.spaceURI)
                let domainID = finderController.domainID(forTeamSpaceURI: drive.spaceURI)
                let isBusy = finderController.busyDomainIDs.contains(domainID)
                Button {
                    Task {
                        if mounted {
                            await finderController.openInFinder(domainID: domainID)
                        } else {
                            await finderController.mountTeamDrive(
                                drive: drive,
                                accountDID: account.id,
                                handle: account.handle
                            )
                        }
                    }
                } label: {
                    if isBusy {
                        HStack(spacing: 5) {
                            ProgressView().controlSize(.mini)
                            Text("Mounting…")
                        }
                    } else {
                        Label(
                            mounted ? "Open in Finder" : "Mount in Finder",
                            systemImage: mounted ? "folder" : "folder.badge.plus"
                        )
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isBusy)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(DriveTheme.workspaceCanvas)
    }

    private var overviewList: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Team Shared Drives")
                        .font(.title2.bold())
                    Text("End-to-end encrypted drives governed by Atmosphere Groups (`org.atgrp.policy`).")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Group Host…", systemImage: "server.rack") {
                    showingHostConfig.toggle()
                }
                .popover(isPresented: $showingHostConfig, arrowEdge: .bottom) {
                    groupHostPopover
                }
                Button("New Team Drive…", systemImage: "plus") {
                    preselectedGroupDID = nil
                    showingCreateSheet = true
                }
                .buttonStyle(.borderedProminent)
            }

            HStack(spacing: 8) {
                TextField("Open Team Drive Space URI (at:space/…/blue.catbird.drive.team/…)", text: $customAddress)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .onSubmit { openCustomAddress() }
                Button("Open") { openCustomAddress() }
                    .disabled(customAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let customError {
                Label(customError, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(DriveTheme.destructiveRed)
                    .textSelection(.enabled)
            }
            if let finderError = finderController?.lastError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(DriveTheme.conflictAmber)
                    Text("Finder: \(finderError)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(DriveTheme.conflictAmber.opacity(0.09), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                .overlay(RoundedRectangle(cornerRadius: DriveTheme.Radius.card).strokeBorder(DriveTheme.conflictAmber.opacity(0.3), lineWidth: 1))
            }

            Divider()

            if model.isLoading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Discovering Atmosphere Groups and Team Shared Drives…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            if let error = model.error {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(DriveTheme.conflictAmber)
                        .padding(.top, 1)
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                .overlay(RoundedRectangle(cornerRadius: DriveTheme.Radius.card).strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1))
            }

            if model.drives.isEmpty && !model.isLoading {
                emptyTeamDrivesState
            } else if !model.drives.isEmpty {
                List(model.drives) { drive in
                    teamDriveRow(drive)
                }
                .listStyle(.inset)
            }
        }
        .padding(20)
        .background(DriveTheme.workspaceCanvas)
        .navigationTitle("Team Drives")
        .navigationSubtitle(account.handle)
    }

    private var groupHostPopover: some View {
        let hostValid = TeamDrivesModel.normalizedGroupHostURL(from: model.groupHostOrigin) != nil
        return VStack(alignment: .leading, spacing: 10) {
            Text("Atmosphere Group Host")
                .font(.headline)
            Text("ATProtoDrive discovers your Atmosphere Groups and Team Drive Spaces from this host.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 290, alignment: .leading)
            TextField(TeamDrivesModel.defaultGroupHostOrigin, text: $model.groupHostOrigin)
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
                .frame(width: 290)
            if !hostValid {
                Label("Enter a valid https:// host URL.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(DriveTheme.conflictAmber)
            }
            HStack {
                if model.groupHostOrigin != TeamDrivesModel.defaultGroupHostOrigin {
                    Button("Reset Default") {
                        model.groupHostOrigin = TeamDrivesModel.defaultGroupHostOrigin
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Reload") {
                    showingHostConfig = false
                    Task {
                        let spaceList = accounts.spaceModel(for: account.id)
                        await model.load(account: account, knownSpaces: spaceList.spaces)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!hostValid)
            }
        }
        .padding(14)
    }

    private var emptyTeamDrivesState: some View {
        VStack(spacing: 16) {
            ContentUnavailableView {
                Label("No Team Shared Drives", systemImage: "person.3")
            } description: {
                Text(model.groups.isEmpty
                     ? "No Atmosphere Groups with Team Shared Drives were found on \(model.groupHostOrigin). Create a new Team Drive or paste a `blue.catbird.drive.team` Space URI above."
                     : "Found \(model.groups.count) Atmosphere \(model.groups.count == 1 ? "Group" : "Groups") ready for an encrypted Team Shared Drive.")
            } actions: {
                Button("New Team Drive…") {
                    preselectedGroupDID = nil
                    showingCreateSheet = true
                }
                .buttonStyle(.borderedProminent)
            }

            if !model.groups.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Discovered Atmosphere Groups")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(model.groups.prefix(5)) { group in
                        HStack(spacing: 10) {
                            Image(systemName: "person.3.fill")
                                .foregroundStyle(DriveTheme.vaultIndigoGradient)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(group.displayName)
                                    .font(.callout.weight(.medium))
                                Text(group.handle ?? group.did)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer()
                            Button("Create Drive…") {
                                preselectedGroupDID = group.did
                                showingCreateSheet = true
                            }
                            .controlSize(.small)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                        .overlay(RoundedRectangle(cornerRadius: DriveTheme.Radius.card).strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1))
                    }
                }
                .frame(maxWidth: 520)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func teamDriveRow(_ drive: DiscoveredTeamDriveSpace) -> some View {
        let isValid = drive.inspectionStatus.isValid
        let isRetrying = model.retryingSpaceURIs.contains(drive.spaceURI)
        let finderState = readiness(for: drive.spaceURI)
        let isCopied = copiedURI == drive.spaceURI
        let iconStyle: AnyShapeStyle = switch drive.inspectionStatus {
        case .valid: AnyShapeStyle(DriveTheme.vaultIndigoGradient)
        case .policyInvalid: AnyShapeStyle(DriveTheme.conflictAmber)
        case .fetchFailed: AnyShapeStyle(DriveTheme.destructiveRed)
        }

        return HStack(spacing: 12) {
            Button {
                open(spaceURI: drive.spaceURI)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "person.3.fill")
                        .font(.title2)
                        .foregroundStyle(iconStyle)
                        .frame(width: 28)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(drive.driveName)
                                .fontWeight(.semibold)
                                .lineLimit(1)
                            Label("Labyrinth E2EE", systemImage: "lock.shield.fill")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(DriveTheme.encryptedGreen)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(DriveTheme.encryptedGreen.opacity(0.12), in: Capsule())
                            switch drive.inspectionStatus {
                            case .valid:
                                if !drive.canWrite {
                                    Label("Read-only", systemImage: "eye")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(.secondary.opacity(0.12), in: Capsule())
                                }
                                if finderState != .unavailable && finderState != .notMounted {
                                    Label(finderState.label, systemImage: finderState.systemImage)
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(readinessTint(finderState))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(readinessTint(finderState).opacity(0.12), in: Capsule())
                                }
                            case .policyInvalid:
                                Label("Policy Invalid", systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(DriveTheme.conflictAmber)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(DriveTheme.conflictAmber.opacity(0.14), in: Capsule())
                            case .fetchFailed:
                                Label("Unavailable", systemImage: "exclamationmark.icloud.fill")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(DriveTheme.destructiveRed)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(DriveTheme.destructiveRed.opacity(0.14), in: Capsule())
                            }
                        }
                        Text("\(drive.groupDisplayName) · \(drive.groupDID)")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        switch drive.inspectionStatus {
                        case .valid:
                            if !drive.roleGrants.isEmpty {
                                HStack(spacing: 5) {
                                    ForEach(Array(drive.roleGrants.prefix(4).enumerated()), id: \.offset) { _, grant in
                                        TeamDriveRoleBadge(grant: grant)
                                    }
                                    if drive.roleGrants.count > 4 {
                                        Text("+\(drive.roleGrants.count - 4)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        case .policyInvalid(let reason):
                            Text(reason)
                                .font(.caption)
                                .foregroundStyle(DriveTheme.conflictAmber)
                                .lineLimit(2)
                        case .fetchFailed(let message):
                            Text(message)
                                .font(.caption)
                                .foregroundStyle(DriveTheme.destructiveRed)
                                .lineLimit(2)
                        }
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(!isValid)

            Spacer(minLength: 8)

            Button(
                isCopied ? "Copied" : "Copy URI",
                systemImage: isCopied ? "checkmark" : "doc.on.doc"
            ) {
                copySpaceURI(drive.spaceURI)
            }
            .labelStyle(.iconOnly)
            .controlSize(.small)
            .foregroundStyle(isCopied ? DriveTheme.encryptedGreen : .secondary)
            .help(isCopied ? "Copied Space URI" : "Copy Team Drive Space URI")

            if let finderController, !finderController.isDisabled, isValid {
                let mounted = finderController.isMounted(forTeamSpaceURI: drive.spaceURI)
                let domainID = finderController.domainID(forTeamSpaceURI: drive.spaceURI)
                let isBusy = finderController.busyDomainIDs.contains(domainID)
                Button {
                    Task {
                        if mounted {
                            await finderController.openInFinder(domainID: domainID)
                        } else {
                            await finderController.mountTeamDrive(
                                drive: drive.metadata,
                                accountDID: account.id,
                                handle: account.handle
                            )
                        }
                    }
                } label: {
                    if isBusy {
                        HStack(spacing: 5) {
                            ProgressView().controlSize(.mini)
                            Text("Mounting…")
                        }
                    } else {
                        Label(
                            mounted ? "Open in Finder" : "Mount in Finder",
                            systemImage: mounted ? "folder" : "folder.badge.plus"
                        )
                    }
                }
                .controlSize(.small)
                .disabled(isBusy)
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
                    .controlSize(.small)
                }
            } else {
                Button("Open") {
                    open(spaceURI: drive.spaceURI)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!isValid)
            }
        }
        .padding(.vertical, 6)
    }

    private func copySpaceURI(_ uri: String) {
        guard PasteboardHelper.copyString(uri) else { return }
        copiedURI = uri
        copyResetToken = UUID()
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
        initialGroupDID: String? = nil,
        onCreated: @escaping (DiscoveredTeamDriveSpace) -> Void
    ) {
        self.account = account
        self.model = model
        self.onCreated = onCreated
        _selectedGroupDID = State(initialValue: initialGroupDID ?? model.groups.first?.did ?? account.id)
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

    private var roleValidationError: String? {
        TeamDriveRoleGrantDraft.validationError(for: roleDrafts)
    }

    private var plannedSpaceURI: String? {
        Self.plannedTeamDriveSpaceURI(groupDID: selectedGroupDID, skey: skey)
    }

    private var canSubmit: Bool {
        guard let pendingChallenge, pendingCode != nil else { return false }
        return !isCreating
            && trimmedGroupDID.hasPrefix("did:")
            && signingAccount != nil
            && !skey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && roleValidationError == nil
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
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                LabyrinthVaultEmblem(
                    systemImage: "person.3.fill",
                    accent: .indigo,
                    size: 42
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text("New Team Shared Drive")
                        .font(.title2.bold())
                    Text("Private Labyrinth Storage v3 Space governed by Atmosphere Group roles.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 22)
            .padding(.top, 20)
            .padding(.bottom, 14)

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
                                .font(.system(.body, design: .monospaced))
                        }

                        TextField("Display Name", text: $driveName, prompt: Text("Engineering Docs"))
                        TextField("Space Key (skey)", text: $skey)
                            .font(.system(.body, design: .monospaced))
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
                        .foregroundStyle(DriveTheme.conflictAmber)
                        .fixedSize(horizontal: false, vertical: true)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Text("Role Grants (org.atgrp.policy)")
                                .font(.headline)
                            Spacer()
                            if !roleDrafts.contains(where: { $0.role.lowercased() == "viewer" }) {
                                Button("+ Viewer") {
                                    roleDrafts.append(TeamDriveRoleGrantDraft(role: "viewer", read: true, write: false))
                                }
                                .controlSize(.small)
                            }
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

                        if let roleValidationError {
                            Label(roleValidationError, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(DriveTheme.conflictAmber)
                        }
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 6) {
                            Image(systemName: "lock.shield.fill")
                                .foregroundStyle(DriveTheme.vaultIndigoGradient)
                            Text("Labyrinth Encryption Vault")
                                .font(.headline)
                                .foregroundStyle(.primary)
                        }
                        if let pendingCode, let pendingChallenge {
                            Text("Save this 40-character recovery code and share it with authorized team members through a separate secure channel. It is never uploaded to the group host.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            LabyrinthRecoveryCardView(
                                code: pendingCode,
                                challenge: pendingChallenge,
                                accountHandle: selectedGroup?.handle ?? account.handle,
                                spaceURI: plannedSpaceURI,
                                firstAnswer: $pendingFirstAnswer,
                                secondAnswer: $pendingSecondAnswer,
                                hasRecordedCard: $pendingHasRecordedCard,
                                disabled: isCreating
                            )
                        } else {
                            Text("Generate a 40-character Labyrinth recovery code on this Mac before creating the Team Drive.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            Button("Generate Labyrinth Recovery Code…", systemImage: "key.fill") {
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
                            .buttonStyle(.bordered)
                        }
                    }

                    if let error {
                        Text(error)
                            .font(.callout)
                            .foregroundStyle(DriveTheme.destructiveRed)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 16)
            }
            .frame(minHeight: pendingCode != nil ? 440 : 360, maxHeight: 580)
            .scrollBounceBehavior(.basedOnSize)

            Divider()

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
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
        }
        .frame(width: 560)
        .background(DriveTheme.workspaceCanvas)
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
        let targetDID = trimmedGroupDID
        let groupHandle = selectedGroup?.handle ?? (targetDID == account.id ? account.handle : nil)
        let groupName = selectedGroup?.displayName ?? groupHandle ?? targetDID
        let availableAccounts = accounts.accounts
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
                    account: account,
                    availableAccounts: availableAccounts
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
