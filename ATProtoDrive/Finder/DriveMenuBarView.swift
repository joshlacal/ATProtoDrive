import AppKit
import ServiceManagement
import SwiftUI

struct DriveMenuBarView: View {
    var onOpenDeepLink: (@MainActor (URL) -> Bool)?
    @Environment(DriveFinderController.self) private var finderController
    @Environment(AccountStore.self) private var accountStore
    @Environment(DriveAppCoordinator.self) private var appCoordinator: DriveAppCoordinator?
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow

    @State private var recoveryCodes: [String: String] = [:]
    @State private var unlockingDIDs: Set<String> = []
    @State private var unlockErrors: [String: String] = [:]
    @State private var retryingRestoreDIDs: Set<String> = []

    private var enabledDIDs: [String] {
        finderController.config.enabledAccountDIDs.sorted()
    }

    private var enabledTeams: [DrivePersistedTeamDriveRecord] {
        finderController.config.enabledTeamDrives.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    private var hasCloudDrives: Bool {
        !enabledDIDs.isEmpty || !enabledTeams.isEmpty
    }

    private var allPaused: Bool {
        if finderController.config.syncPaused { return true }
        guard hasCloudDrives else { return false }
        let allAccountsPaused = enabledDIDs.allSatisfy { finderController.config.pausedAccountDIDs.contains($0) }
        let allTeamsPaused = enabledTeams.allSatisfy { finderController.config.pausedAccountDIDs.contains($0.accountDID) }
        return allAccountsPaused && allTeamsPaused
    }

    private var isAnyCloudDomainBusy: Bool {
        finderController.busyDomainIDs.contains { $0 != DriveDomainDescriptor.localDomainRawID }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerSection

            if finderController.hasDisabledMountedDomains
                || finderController.needsLoginItemsApproval
                || finderController.needsHelperRegistration {
                Divider()
                systemAttentionSection
            }

            Divider()
            domainsSection

            if !finderController.aggregateTransferItems.isEmpty {
                Divider()
                transferQueueSection
            }

            if let error = finderController.lastError, !error.isEmpty {
                Divider()
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }

            Divider()
            footerSection
        }
        .frame(width: 356)
        .task {
            await finderController.refresh()
        }
        .task(id: finderController.needsApprovalAttention) {
            guard finderController.needsApprovalAttention else { return }
            await finderController.pollForApprovalWhilePending()
        }
        .onDisappear {
            recoveryCodes.removeAll()
            unlockErrors.removeAll()
        }
    }

    private var headerSection: some View {
        let badge = finderController.menuBarBadgeState
        let transferItems = finderController.aggregateTransferItems
        let pendingItems = transferItems.filter { $0.item.state != .synced }
        let syncedItems = transferItems.filter { $0.item.state == .synced }
        let totalFiles = pendingItems.count + syncedItems.count
        let isActivelySyncing = badge == .syncing || isAnyCloudDomainBusy
        let hasPending = !pendingItems.isEmpty || finderController.totalPendingCount > 0

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: badge.systemImage)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(badgeColor(for: badge))
                    .frame(width: 18)

                VStack(alignment: .leading, spacing: 1) {
                    Text("ATProtoDrive · \(badge.displayLabel)")
                        .font(.headline)
                        .lineLimit(1)
                    headerStatusMetadata
                }

                Spacer(minLength: 4)

                if isActivelySyncing {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            if isActivelySyncing || hasPending {
                VStack(alignment: .leading, spacing: 4) {
                    if totalFiles > 0 && !syncedItems.isEmpty {
                        let completed = Double(syncedItems.count)
                        let total = Double(max(totalFiles, max(finderController.totalPendingCount, 1)))
                        ProgressView(value: min(completed, total), total: total)
                            .progressViewStyle(.linear)
                            .tint(.accentColor)
                            .controlSize(.small)
                    } else if isActivelySyncing {
                        ProgressView()
                            .progressViewStyle(.linear)
                            .tint(.accentColor)
                            .controlSize(.small)
                    }

                    Text(progressSubtitle(
                        pendingCount: max(pendingItems.count, finderController.totalPendingCount),
                        syncedCount: syncedItems.count,
                        remainingBytes: finderController.totalRemainingBytes
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                }
            }

            HStack(alignment: .center, spacing: 8) {
                Text(mountedCountSubtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)

                Spacer(minLength: 4)

                HStack(spacing: 6) {
                    Button(allPaused ? "Resume All" : "Pause All") {
                        Task { await finderController.setSyncPaused(!allPaused) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!hasCloudDrives)

                    Button("Sync All Now") {
                        Task { await finderController.syncAllNow(accounts: accountStore.accounts) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!hasCloudDrives || isAnyCloudDomainBusy)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var headerStatusMetadata: some View {
        HStack(spacing: 4) {
            Text(agentSubtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if let synced = finderController.mostRecentSyncDate, !allPaused {
                Text("·")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Text(synced, format: .relative(presentation: .named))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private var systemAttentionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if finderController.hasDisabledMountedDomains {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.caption)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Enable ATProtoDrive in File Providers")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(finderController.isPollingForApproval ? "Checking System Settings automatically…" : "Turn on under Login Items & Extensions")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Button("Settings…") {
                        finderController.openExtensionsSettings()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    Button {
                        Task { await finderController.refresh() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Refresh Finder extension status")
                    .accessibilityLabel("Refresh Finder extension status")
                }
            }

            if finderController.needsLoginItemsApproval {
                HStack(spacing: 8) {
                    Image(systemName: "person.badge.clock")
                        .foregroundStyle(.orange)
                        .font(.caption)
                    Text("Allow background sync helper in Login Items")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Button("Login Items…") {
                        finderController.openLoginItemsSettings()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            } else if finderController.needsHelperRegistration {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.caption)
                    Text(
                        finderController.agentStatus == .notFound
                            ? "Background sync helper is unavailable"
                            : "Background sync helper is not registered"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    Spacer(minLength: 4)
                    Button("Register Helper") {
                        Task { await finderController.retryRegisterBackgroundAgent() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Color.orange.opacity(0.06))
    }

    private var domainsSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            if finderController.config.localDriveEnabled {
                localDomainRow
            }

            ForEach(enabledDIDs, id: \.self) { did in
                accountDomainRow(for: did)
            }

            ForEach(enabledTeams) { team in
                teamDomainRow(for: team)
            }

            if !finderController.config.localDriveEnabled && enabledDIDs.isEmpty && enabledTeams.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("No drives mounted in Finder")
                        .font(.callout.weight(.medium))
                    Text("Mount On My Mac or a My Drive account to browse encrypted files directly in Finder.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Finder Sync Settings…") {
                        openFinderSettings()
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                    .padding(.top, 2)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 8)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    private var localDomainRow: some View {
        let domainID = DriveDomainDescriptor.localDomainRawID
        let needsApproval = finderController.registeredDomainIDs.contains(domainID)
            && !finderController.isUserEnabled(for: nil)

        return HStack(spacing: 8) {
            Image(systemName: "folder.fill")
                .font(.callout)
                .foregroundStyle(.cyan.gradient)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 1) {
                Text(DriveDomainDescriptor.localDisplayName)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Text(needsApproval ? "Waiting for File Provider approval" : "Mounted in Finder")
                    .font(.caption)
                    .foregroundStyle(needsApproval ? .orange : .secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if needsApproval {
                Button("Enable…") {
                    finderController.openExtensionsSettings()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            } else {
                Button {
                    if let url = DriveFinderController.deepLinkURL(action: "reveal", domainID: domainID) {
                        openAppRoute(url)
                    } else {
                        activateMainWindow()
                    }
                } label: {
                    Image(systemName: "macwindow")
                        .font(.caption)
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Open On My Mac in ATProtoDrive")
                .accessibilityLabel("Open On My Mac in ATProtoDrive")

                Button {
                    Task { await finderController.openInFinder(domainID: domainID) }
                } label: {
                    Image(systemName: "arrow.up.forward.square")
                        .font(.caption)
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Open On My Mac in Finder")
                .accessibilityLabel("Open On My Mac in Finder")
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
    }

    private func teamDomainRow(for team: DrivePersistedTeamDriveRecord) -> some View {
        let domainID = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: team.spaceURI)
        let account = accountStore.account(for: team.accountDID)
        let disconnected = account == nil ? accountStore.disconnectedAccount(for: team.accountDID) : nil
        let isPaused = finderController.isPaused(accountDID: team.accountDID)
        let status = finderController.statuses[domainID]
        let effectiveState: DriveSyncHealthState
        if isPaused {
            effectiveState = .paused
        } else if disconnected != nil && status?.state != .vaultLocked && status?.state != .conflict {
            effectiveState = .authRequired
        } else {
            effectiveState = status?.state ?? .upToDate
        }
        let pendingCount = status?.pendingChangesCount ?? 0
        let isBusy = finderController.busyDomainIDs.contains(domainID) || retryingRestoreDIDs.contains(team.accountDID)
        let needsApproval = finderController.registeredDomainIDs.contains(domainID)
            && !finderController.isUserEnabled(forTeamSpaceURI: team.spaceURI)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: effectiveState == .vaultLocked ? "lock.shield.fill" : "person.2.fill")
                    .font(.callout)
                    .foregroundStyle(effectiveState == .vaultLocked ? Color.indigo : statusColor(for: effectiveState))
                    .frame(width: 18)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(team.displayName)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if pendingCount > 0 {
                            pendingBadge(count: pendingCount)
                        }
                    }
                    domainSubtitleView(
                        state: effectiveState,
                        status: status,
                        needsApproval: needsApproval
                    )
                }

                Spacer(minLength: 4)

                HStack(spacing: 4) {
                    Button {
                        Task { await finderController.setAccountSyncPaused(!isPaused, did: team.accountDID) }
                    } label: {
                        Image(systemName: isPaused ? "play.fill" : "pause")
                            .font(.caption)
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help(isPaused ? "Resume \(team.displayName)" : "Pause \(team.displayName)")
                    .accessibilityLabel(isPaused ? "Resume \(team.displayName)" : "Pause \(team.displayName)")
                    .accessibilityValue(isPaused ? "Paused" : "Active")

                    Button {
                        guard let account else { return }
                        Task { await finderController.syncNow(teamRecord: team, account: account) }
                    } label: {
                        if isBusy {
                            ProgressView()
                                .controlSize(.mini)
                                .frame(width: 18, height: 18)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.caption)
                                .frame(width: 18, height: 18)
                        }
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .disabled(account == nil || isBusy)
                    .help("Sync \(team.displayName) Now")
                    .accessibilityLabel(isBusy ? "Syncing \(team.displayName)" : "Sync \(team.displayName) Now")

                    Button {
                        Task { await finderController.openInFinder(domainID: domainID) }
                    } label: {
                        Image(systemName: "arrow.up.forward.square")
                            .font(.caption)
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Open \(team.displayName) in Finder")
                    .accessibilityLabel("Open \(team.displayName) in Finder")
                }
            }

            if effectiveState == .conflict {
                inlineAttentionCTA(
                    message: "Conflicting changes need review in ATProtoDrive.",
                    buttonTitle: "Resolve…",
                    tint: .orange
                ) {
                    if let url = DriveFinderController.deepLinkURL(
                        action: "conflicts",
                        domainID: domainID,
                        accountDID: team.accountDID,
                        teamSpaceURI: team.spaceURI
                    ) {
                        openAppRoute(url)
                    } else {
                        activateMainWindow()
                    }
                }
            } else if effectiveState == .authRequired {
                disconnectedOrAuthAttentionCTA(
                    accountDID: team.accountDID,
                    disconnected: disconnected,
                    defaultMessage: "Reconnect account to resume Team Drive sync.",
                    defaultButtonTitle: "Sign In…"
                )
            } else if effectiveState == .vaultLocked {
                inlineAttentionCTA(
                    message: "Unlock this Team Drive in ATProtoDrive to resume sync.",
                    buttonTitle: "Unlock…",
                    tint: .orange
                ) {
                    if let url = DriveFinderController.deepLinkURL(
                        action: "unlock",
                        domainID: domainID,
                        accountDID: team.accountDID,
                        teamSpaceURI: team.spaceURI
                    ) {
                        openAppRoute(url)
                    } else {
                        activateMainWindow()
                    }
                }
            } else if effectiveState == .error, let error = status?.lastError, !error.isEmpty {
                if let account {
                    inlineAttentionCTA(
                        message: error,
                        buttonTitle: "Retry",
                        tint: .red
                    ) {
                        Task { await finderController.syncNow(teamRecord: team, account: account) }
                    }
                } else {
                    inlineAttentionCTA(
                        message: error,
                        buttonTitle: "Sign In…",
                        tint: .red
                    ) {
                        if let url = DriveFinderController.deepLinkURL(action: "reconnect", accountDID: team.accountDID) {
                            openAppRoute(url)
                        } else {
                            activateMainWindow()
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
    }

    private func accountDomainRow(for did: String) -> some View {
        let domainID = DriveDomainDescriptor.domainRawID(forAccountDID: did)
        let account = accountStore.account(for: did)
        let disconnected = account == nil ? accountStore.disconnectedAccount(for: did) : nil
        let handle = account?.handle
            ?? disconnected?.handle
            ?? finderController.config.accountHandles[did]
            ?? String(did.suffix(8))
        let isPaused = finderController.isPaused(accountDID: did)
        let status = finderController.statuses[domainID]
        let effectiveState: DriveSyncHealthState
        if isPaused {
            effectiveState = .paused
        } else if disconnected != nil && status?.state != .vaultLocked && status?.state != .conflict {
            effectiveState = .authRequired
        } else {
            effectiveState = status?.state ?? .upToDate
        }
        let pendingCount = status?.pendingChangesCount ?? 0
        let isBusy = finderController.busyDomainIDs.contains(domainID)
            || unlockingDIDs.contains(did)
            || retryingRestoreDIDs.contains(did)
        let needsApproval = finderController.registeredDomainIDs.contains(domainID)
            && !finderController.isUserEnabled(for: did)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: effectiveState == .vaultLocked ? "lock.shield.fill" : effectiveState.systemImage)
                    .font(.callout)
                    .foregroundStyle(effectiveState == .vaultLocked ? Color.indigo : statusColor(for: effectiveState))
                    .frame(width: 18)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(handle)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if pendingCount > 0 {
                            pendingBadge(count: pendingCount)
                        }
                    }
                    domainSubtitleView(
                        state: effectiveState,
                        status: status,
                        needsApproval: needsApproval
                    )
                }

                Spacer(minLength: 4)

                if effectiveState == .vaultLocked {
                    Image(systemName: "lock.shield.fill")
                        .font(.callout)
                        .foregroundStyle(.indigo.gradient)
                        .accessibilityLabel("Vault locked")
                } else {
                    HStack(spacing: 4) {
                        Button {
                            Task { await finderController.setAccountSyncPaused(!isPaused, did: did) }
                        } label: {
                            Image(systemName: isPaused ? "play.fill" : "pause")
                                .font(.caption)
                                .frame(width: 18, height: 18)
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .help(isPaused ? "Resume \(handle)" : "Pause \(handle)")
                        .accessibilityLabel(isPaused ? "Resume \(handle)" : "Pause \(handle)")
                        .accessibilityValue(isPaused ? "Paused" : "Active")

                        Button {
                            guard let account else { return }
                            Task { await finderController.syncNow(account: account) }
                        } label: {
                            if isBusy {
                                ProgressView()
                                    .controlSize(.mini)
                                    .frame(width: 18, height: 18)
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                    .font(.caption)
                                    .frame(width: 18, height: 18)
                            }
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .disabled(account == nil || isBusy)
                        .help("Sync \(handle) Now")
                        .accessibilityLabel(isBusy ? "Syncing \(handle)" : "Sync \(handle) Now")

                        Button {
                            Task { await finderController.openInFinder(domainID: domainID) }
                        } label: {
                            Image(systemName: "arrow.up.forward.square")
                                .font(.caption)
                                .frame(width: 18, height: 18)
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .help("Open \(handle) in Finder")
                        .accessibilityLabel("Open \(handle) in Finder")
                    }
                }
            }

            if effectiveState == .vaultLocked {
                vaultUnlockInlineView(did: did, account: account, isBusy: isBusy)
            } else if effectiveState == .conflict {
                inlineAttentionCTA(
                    message: "Conflicting changes need review in ATProtoDrive.",
                    buttonTitle: "Resolve…",
                    tint: .orange
                ) {
                    if let url = DriveFinderController.deepLinkURL(
                        action: "conflicts",
                        domainID: domainID,
                        accountDID: did
                    ) {
                        openAppRoute(url)
                    } else {
                        activateMainWindow()
                    }
                }
            } else if effectiveState == .authRequired {
                disconnectedOrAuthAttentionCTA(
                    accountDID: did,
                    disconnected: disconnected,
                    defaultMessage: "Session expired or upload permissions needed.",
                    defaultButtonTitle: "Sign In…"
                )
            } else if needsApproval {
                inlineAttentionCTA(
                    message: "Waiting for File Provider approval in System Settings.",
                    buttonTitle: "Enable…",
                    tint: .orange
                ) {
                    finderController.openExtensionsSettings()
                }
            } else if effectiveState == .error, let error = status?.lastError, !error.isEmpty {
                if let account {
                    inlineAttentionCTA(
                        message: error,
                        buttonTitle: "Retry",
                        tint: .red
                    ) {
                        Task { await finderController.syncNow(account: account) }
                    }
                } else {
                    inlineAttentionCTA(
                        message: error,
                        buttonTitle: "Sign In…",
                        tint: .red
                    ) {
                        if let url = DriveFinderController.deepLinkURL(action: "reconnect", accountDID: did) {
                            openAppRoute(url)
                        } else {
                            activateMainWindow()
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, effectiveState == .vaultLocked ? 8 : 5)
        .background(
            effectiveState == .vaultLocked ? Color.secondary.opacity(0.08) : Color.clear,
            in: RoundedRectangle(cornerRadius: 8)
        )
    }

    private func pendingBadge(count: Int) -> some View {
        Text("\(count)")
            .font(.caption2.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Color.accentColor, in: Capsule())
            .accessibilityLabel("\(count) pending changes")
    }

    @ViewBuilder
    private func domainSubtitleView(
        state: DriveSyncHealthState,
        status: DriveDomainSyncStatus?,
        needsApproval: Bool
    ) -> some View {
        if needsApproval {
            Text("Needs approval in System Settings")
                .font(.caption)
                .foregroundStyle(.orange)
                .lineLimit(1)
        } else {
            HStack(spacing: 4) {
                Text(state.displayLabel)
                    .font(.caption)
                    .foregroundStyle(statusColor(for: state))
                    .lineLimit(1)

                if state == .limited, let resumes = status?.resumesAt, resumes > Date() {
                    Text("·")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Text(resumes, format: .relative(presentation: .named))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                } else if let synced = status?.lastSyncedAt, state != .syncing {
                    Text("·")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Text(synced, format: .relative(presentation: .named))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }
        }
    }

    @ViewBuilder
    private func disconnectedOrAuthAttentionCTA(
        accountDID: String,
        disconnected: AccountStore.DisconnectedAccount?,
        defaultMessage: String,
        defaultButtonTitle: String
    ) -> some View {
        if let disconnected {
            let isRetrying = retryingRestoreDIDs.contains(accountDID)
            HStack(spacing: 6) {
                Text(
                    disconnected.reason.isPotentiallyTransient
                        ? "\(disconnected.reason.summaryTitle). Retry restore or reconnect."
                        : "Reconnect this account in ATProtoDrive to resume syncing."
                )
                .font(.caption)
                .foregroundStyle(.orange)
                .lineLimit(2)
                Spacer(minLength: 4)
                if disconnected.reason.isPotentiallyTransient {
                    Button(isRetrying ? "Retrying…" : "Retry") {
                        performRetryRestore(did: accountDID)
                    }
                    .buttonStyle(.link)
                    .font(.caption.weight(.medium))
                    .disabled(isRetrying)
                }
                Button("Reconnect…") {
                    if let url = DriveFinderController.deepLinkURL(action: "reconnect", accountDID: accountDID) {
                        openAppRoute(url)
                    } else {
                        activateMainWindow()
                    }
                }
                .buttonStyle(.link)
                .font(.caption.weight(.medium))
                .disabled(isRetrying)
            }
        } else {
            inlineAttentionCTA(
                message: defaultMessage,
                buttonTitle: defaultButtonTitle,
                tint: .orange
            ) {
                if let url = DriveFinderController.deepLinkURL(action: "reconnect", accountDID: accountDID) {
                    openAppRoute(url)
                } else {
                    activateMainWindow()
                }
            }
        }
    }

    private func performRetryRestore(did: String) {
        guard !retryingRestoreDIDs.contains(did) else { return }
        retryingRestoreDIDs.insert(did)
        Task {
            defer { retryingRestoreDIDs.remove(did) }
            _ = await accountStore.retryRestore(did: did)
        }
    }

    private func inlineAttentionCTA(
        message: String,
        buttonTitle: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 6) {
            Text(message)
                .font(.caption)
                .foregroundStyle(tint)
                .lineLimit(2)
            Spacer(minLength: 4)
            Button(buttonTitle, action: action)
                .buttonStyle(.link)
                .font(.caption.weight(.medium))
        }
    }

    private func vaultUnlockInlineView(did: String, account: AccountStore.Account?, isBusy: Bool) -> some View {
        let codeBinding = Binding<String>(
            get: { recoveryCodes[did] ?? "" },
            set: { recoveryCodes[did] = $0 }
        )
        let trimmed = codeBinding.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                SecureField("40-character recovery code", text: codeBinding)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.caption, design: .monospaced))
                    .autocorrectionDisabled(true)
                    .privacySensitive()
                    .disabled(isBusy || account == nil)
                    .onSubmit {
                        performInlineUnlock(did: did, account: account)
                    }

                Button("Unlock") {
                    performInlineUnlock(did: did, account: account)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(trimmed.isEmpty || isBusy || account == nil)
            }

            if let error = unlockErrors[did], !error.isEmpty {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
        }
    }

    private var transferQueueSection: some View {
        let entries = finderController.aggregateTransferItems
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Recent Activity")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(entries.count)")
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 4)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(entries) { entry in
                        transferRow(entry)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 6)
            }
            .frame(maxHeight: 168)
        }
    }

    private func transferRow(_ entry: DriveFinderController.AggregateTransferEntry) -> some View {
        let item = entry.item
        let account = entry.accountDID.flatMap { accountStore.account(for: $0) }
        let matchingTeam = entry.teamSpaceURI.flatMap { uri in
            finderController.config.enabledTeamDrives.first { $0.spaceURI == uri }
        }
        let isSynced = item.state == .synced
        let summaryText = transferSummaryText(for: item)

        return HStack(spacing: 6) {
            Image(systemName: transferIcon(for: item))
                .font(.caption)
                .foregroundStyle(transferColor(for: item))
                .frame(width: 14)

            Text(summaryText)
                .font(.caption)
                .foregroundStyle(isSynced ? .secondary : .primary)
                .monospacedDigit()
                .lineLimit(1)
                .truncationMode(.middle)
                .help(item.errorMessage ?? item.relativePath)

            Spacer(minLength: 4)

            HStack(spacing: 4) {
                Button {
                    Task { await finderController.revealItemInFinder(domainID: entry.domainID, itemID: item.itemID) }
                } label: {
                    Image(systemName: "folder")
                        .font(.caption)
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Reveal in Finder")
                .accessibilityLabel("Reveal \(item.filename) in Finder")

                if !isSynced {
                    Button {
                        guard let account else { return }
                        Task {
                            if let matchingTeam {
                                await finderController.syncNow(teamRecord: matchingTeam, account: account)
                            } else {
                                await finderController.syncNow(account: account)
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption)
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .disabled(account == nil || finderController.busyDomainIDs.contains(entry.domainID))
                    .help("Retry sync")
                    .accessibilityLabel("Retry sync for \(item.filename)")
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
    }

    private var footerSection: some View {
        HStack(spacing: 12) {
            Button("Open ATProtoDrive") {
                if let url = DriveFinderController.deepLinkURL(action: "open") {
                    openAppRoute(url)
                } else {
                    activateMainWindow()
                }
            }
            .buttonStyle(.plain)
            .font(.callout)
            .foregroundStyle(.secondary)
            .lineLimit(1)

            Button("Finder Sync Settings…") {
                openFinderSettings()
            }
            .buttonStyle(.plain)
            .font(.callout)
            .foregroundStyle(.secondary)
            .lineLimit(1)

            Spacer()

            Button("Quit") {
                NSApplication.shared.terminate(nil)
            }
            .buttonStyle(.plain)
            .font(.callout)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .keyboardShortcut("q")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func performInlineUnlock(did: String, account: AccountStore.Account?) {
        guard let account else { return }
        let code = (recoveryCodes[did] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return }

        unlockingDIDs.insert(did)
        unlockErrors.removeValue(forKey: did)

        Task {
            defer { unlockingDIDs.remove(did) }
            do {
                try await finderController.unlockVault(for: account, recoveryCode: code)
                recoveryCodes.removeValue(forKey: did)
            } catch {
                unlockErrors[did] = DriveBrowser.describe(error)
            }
        }
    }

    private func openFinderSettings() {
        if let url = DriveFinderController.deepLinkURL(action: "settings", path: "finder") {
            openAppRoute(url, fallbackOpenSettings: true)
        } else {
            openSettingsFallback()
        }
    }

    private func openAppRoute(_ url: URL, fallbackOpenSettings: Bool = false) {
        NSApp.activate(ignoringOtherApps: true)
        if let onOpenDeepLink, onOpenDeepLink(url) {
            return
        }
        if let appCoordinator,
           appCoordinator.handleInProcessURL(url, openSettings: openSettings, openWindow: openWindow) {
            return
        }
        if finderController.openAppDeepLink(url) {
            return
        }
        if fallbackOpenSettings {
            openSettingsFallback()
            return
        }
        activateMainWindow()
    }

    private func openSettingsFallback() {
        NSApp.activate(ignoringOtherApps: true)
        if let appCoordinator {
            appCoordinator.prepareSettings(tab: .finder)
            openSettings()
            return
        }
        if NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil) {
            return
        }
        activateMainWindow()
    }

    private func activateMainWindow() {
        DriveAppCoordinator.activateMainWindow(openWindow: openWindow)
    }

    private var mountedCountSubtitle: String {
        if !finderController.hasAnyMountedDrive {
            return "Ready to mount in Finder"
        }
        let mountedCount = (finderController.config.localDriveEnabled ? 1 : 0) + enabledDIDs.count + enabledTeams.count
        return "\(mountedCount) \(mountedCount == 1 ? "drive" : "drives") mounted"
    }

    private func progressSubtitle(pendingCount: Int, syncedCount: Int, remainingBytes: Int64) -> String {
        if pendingCount > 0 {
            let total = pendingCount + syncedCount
            let fileWord = total == 1 ? "file" : "files"
            let sizeText = remainingBytes > 0
                ? " · \(ByteCountFormatter.string(fromByteCount: remainingBytes, countStyle: .file)) remaining"
                : ""
            if syncedCount > 0 {
                return "\(syncedCount) of \(total) \(fileWord)\(sizeText)"
            }
            return "\(pendingCount) pending \(pendingCount == 1 ? "file" : "files")\(sizeText)"
        }
        return "Checking for remote changes…"
    }

    private func transferSummaryText(for item: DriveDomainTransferItem) -> String {
        switch item.state {
        case .synced:
            return "\(item.filename) · Synced"
        case .conflict:
            return "\(item.filename) · Conflict"
        case .failed:
            return "\(item.filename) · Failed"
        case .pending, .transferring:
            let size = ByteCountFormatter.string(fromByteCount: item.byteSize, countStyle: .file)
            return "\(item.filename) · \(size)"
        }
    }

    private func transferIcon(for item: DriveDomainTransferItem) -> String {
        switch item.state {
        case .synced: "checkmark.circle.fill"
        case .conflict: "exclamationmark.triangle.fill"
        case .failed: "xmark.circle.fill"
        case .pending, .transferring:
            item.direction == .download ? "arrow.down.circle" : "arrow.up.circle"
        }
    }

    private func transferColor(for item: DriveDomainTransferItem) -> Color {
        switch item.state {
        case .synced: .green
        case .conflict: .orange
        case .failed: .red
        case .pending, .transferring: .accentColor
        }
    }

    private func badgeColor(for badge: DriveMenuBarBadgeState) -> Color {
        switch badge {
        case .upToDate: .green
        case .syncing, .pendingUpload: .accentColor
        case .unmounted, .offline, .limited, .paused: .secondary
        case .needsApproval, .conflict, .vaultLocked, .authRequired: .orange
        case .error: .red
        }
    }

    private func statusColor(for state: DriveSyncHealthState) -> Color {
        switch state {
        case .upToDate: .green
        case .syncing, .pendingUpload: .accentColor
        case .offline, .limited, .paused: .secondary
        case .conflict, .vaultLocked, .authRequired: .orange
        case .error: .red
        }
    }

    private var agentSubtitle: String {
        DriveFinderController.agentStatusSubtitle(
            for: finderController.agentStatus,
            backgroundSyncEnabled: finderController.config.backgroundSyncEnabled
        )
    }
}
