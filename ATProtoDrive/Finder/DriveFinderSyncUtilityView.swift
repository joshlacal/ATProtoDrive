import AppKit
import ServiceManagement
import SwiftUI

// MARK: - Pure Projection & Formatting Helpers

struct DriveFinderUtilityDomainRow: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case local
        case personal(accountDID: String, handle: String, isDisconnected: Bool)
        case team(record: DrivePersistedTeamDriveRecord)
    }

    let id: String
    let kind: Kind
    let title: String
    let subtitle: String?
    let isMounted: Bool
    let needsSystemEnablement: Bool
    let isPaused: Bool
    let effectiveState: DriveSyncHealthState
    let pendingChangesCount: Int
    let isBusy: Bool
    let status: DriveDomainSyncStatus?

    var supportsCloudSync: Bool {
        switch kind {
        case .local: false
        case .personal, .team: true
        }
    }

    var accountDID: String? {
        switch kind {
        case .local: nil
        case .personal(let did, _, _): did
        case .team(let record): record.accountDID
        }
    }

    var teamSpaceURI: String? {
        if case .team(let record) = kind {
            return record.spaceURI
        }
        return nil
    }

    var syncStateSummary: String {
        guard isMounted else { return "Unmounted" }
        if needsSystemEnablement { return "Approval needed" }
        if !supportsCloudSync { return "In Finder" }
        switch effectiveState {
        case .upToDate:
            return "In Finder"
        case .syncing:
            return pendingChangesCount > 0 ? "Syncing \(pendingChangesCount) pending" : "Syncing"
        case .pendingUpload:
            return pendingChangesCount > 0 ? "Syncing \(pendingChangesCount) pending" : "Changes pending"
        case .paused:
            return "Sync paused"
        case .offline:
            return "Offline"
        case .limited:
            return "Waiting for server"
        case .conflict:
            return "Conflict"
        case .vaultLocked:
            return "Unlock required"
        case .authRequired:
            return "Sign in required"
        case .error:
            return "Sync error"
        }
    }

    var revisionSummary: String? {
        guard let rev = status?.remoteRevision else { return nil }
        if let gen = status?.localGeneration {
            return "Remote r\(rev) · Local g\(gen)"
        }
        return "Remote r\(rev)"
    }
}

enum DriveFinderUtilityProjection {
    static func rows(
        config: DriveFinderConfig,
        accounts: [SidebarAccountSummary],
        statuses: [String: DriveDomainSyncStatus],
        registeredDomainIDs: Set<String>,
        userEnabledDomainIDs: Set<String>,
        busyDomainIDs: Set<String>
    ) -> [DriveFinderUtilityDomainRow] {
        var result: [DriveFinderUtilityDomainRow] = []
        var seenAccountDIDs = Set<String>()

        let sortedAccounts = accounts.sorted { lhs, rhs in
            let lhsName = lhs.handle.isEmpty ? lhs.did : lhs.handle
            let rhsName = rhs.handle.isEmpty ? rhs.did : rhs.handle
            return lhsName.localizedStandardCompare(rhsName) == .orderedAscending
        }

        for account in sortedAccounts where seenAccountDIDs.insert(account.did).inserted {
            let domainID = DriveDomainDescriptor.domainRawID(forAccountDID: account.did)
            let mounted = registeredDomainIDs.contains(domainID) || config.enabledAccountDIDs.contains(account.did)
            let needsEnable = mounted && registeredDomainIDs.contains(domainID) && !userEnabledDomainIDs.contains(domainID)
            let paused = config.isPaused(accountDID: account.did)
            let status = statuses[domainID]
            let state: DriveSyncHealthState = account.isDisconnected
                ? .authRequired
                : (paused ? .paused : (status?.state ?? .upToDate))
            let displayHandle = account.handle.isEmpty ? account.did : account.handle
            result.append(DriveFinderUtilityDomainRow(
                id: domainID,
                kind: .personal(accountDID: account.did, handle: displayHandle, isDisconnected: account.isDisconnected),
                title: displayHandle,
                subtitle: account.isDisconnected ? "Disconnected account" : nil,
                isMounted: mounted,
                needsSystemEnablement: needsEnable,
                isPaused: paused,
                effectiveState: state,
                pendingChangesCount: status?.pendingChangesCount ?? 0,
                isBusy: busyDomainIDs.contains(domainID),
                status: status
            ))
        }

        let sortedTeams = config.enabledTeamDrives.sorted {
            $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }
        for team in sortedTeams {
            let domainID = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: team.spaceURI)
            let mounted = registeredDomainIDs.contains(domainID)
                || config.enabledTeamDrives.contains { $0.spaceURI == team.spaceURI }
            let needsEnable = mounted && registeredDomainIDs.contains(domainID) && !userEnabledDomainIDs.contains(domainID)
            let paused = config.isPaused(accountDID: team.accountDID)
            let status = statuses[domainID]
            let state: DriveSyncHealthState = paused ? .paused : (status?.state ?? .upToDate)
            let ownerHandle = config.accountHandles[team.accountDID]
            result.append(DriveFinderUtilityDomainRow(
                id: domainID,
                kind: .team(record: team),
                title: team.displayName,
                subtitle: ownerHandle.map { "Team Drive · \($0)" } ?? "Team Drive",
                isMounted: mounted,
                needsSystemEnablement: needsEnable,
                isPaused: paused,
                effectiveState: state,
                pendingChangesCount: status?.pendingChangesCount ?? 0,
                isBusy: busyDomainIDs.contains(domainID),
                status: status
            ))
        }

        let localDomainID = DriveDomainDescriptor.localDomainRawID
        let localMounted = registeredDomainIDs.contains(localDomainID) || config.localDriveEnabled
        let localNeedsEnable = localMounted
            && registeredDomainIDs.contains(localDomainID)
            && !userEnabledDomainIDs.contains(localDomainID)
        result.append(DriveFinderUtilityDomainRow(
            id: localDomainID,
            kind: .local,
            title: DriveDomainDescriptor.localDisplayName,
            subtitle: "Local library on this Mac",
            isMounted: localMounted,
            needsSystemEnablement: localNeedsEnable,
            isPaused: false,
            effectiveState: .upToDate,
            pendingChangesCount: 0,
            isBusy: busyDomainIDs.contains(localDomainID),
            status: statuses[localDomainID]
        ))

        return result
    }

    static func evictionFeedback(for result: DriveEvictionResult) -> String {
        if result.evictedItemCount == 0 && result.skippedPendingCount == 0 && result.skippedPinnedCount == 0 {
            return "No downloaded cloud copies needed eviction."
        }
        var parts: [String] = []
        if result.evictedItemCount > 0 {
            let word = result.evictedItemCount == 1 ? "file" : "files"
            parts.append("Evicted \(result.evictedItemCount) \(word)")
        }
        if result.reclaimedBytes > 0 {
            parts.append("Freed \(ByteCountFormatter.string(fromByteCount: result.reclaimedBytes, countStyle: .file))")
        }
        if result.skippedPinnedCount > 0 {
            parts.append("Kept \(result.skippedPinnedCount) pinned")
        }
        if result.skippedPendingCount > 0 {
            let word = result.skippedPendingCount == 1 ? "pending edit" : "pending edits"
            parts.append("Kept \(result.skippedPendingCount) \(word)")
        }
        return parts.joined(separator: " · ")
    }

    static func staleCleanupFeedback(removedCount: Int) -> String {
        removedCount > 0
            ? "Removed \(removedCount) stale Finder \(removedCount == 1 ? "domain" : "domains")."
            : "No stale Finder domains found."
    }
}

// MARK: - Anchored 3-Pane Finder & Sync Utility View

struct DriveFinderSyncUtilityView: View {
    @Bindable var session: BrowserSession
    @Environment(AccountStore.self) private var accountStore
    @Environment(DriveFinderController.self) private var environmentFinderController: DriveFinderController?
    @Environment(DriveAppCoordinator.self) private var appCoordinator: DriveAppCoordinator?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow

    @State private var selectedDomainID: String?
    @State private var cachedFootprints: [String: Int64] = [:]
    @State private var isSyncingAll = false
    @State private var isRunningMaintenance = false
    @State private var maintenanceNotice: String?
    @State private var copiedPath = false
    @State private var recoveryCode = ""
    @State private var isUnlocking = false
    @State private var unlockError: String?

    private var accountSummaries: [SidebarAccountSummary] {
        let connected = accountStore.accounts.map {
            SidebarAccountSummary(did: $0.id, handle: $0.handle)
        }
        let connectedIDs = Set(connected.map(\.did))
        let disconnected = accountStore.disconnectedAccounts
            .filter { !connectedIDs.contains($0.id) }
            .map {
                SidebarAccountSummary(
                    did: $0.id,
                    handle: $0.handle,
                    isDisconnected: true,
                    disconnectSummary: $0.reason.summaryTitle,
                    needsReconnect: true
                )
            }
        return connected + disconnected
    }

    private func domainRows(using finderController: DriveFinderController) -> [DriveFinderUtilityDomainRow] {
        DriveFinderUtilityProjection.rows(
            config: finderController.config,
            accounts: accountSummaries,
            statuses: finderController.statuses,
            registeredDomainIDs: finderController.registeredDomainIDs,
            userEnabledDomainIDs: finderController.userEnabledDomainIDs,
            busyDomainIDs: finderController.busyDomainIDs
        )
    }

    private func activeSelectedRow(in rows: [DriveFinderUtilityDomainRow]) -> DriveFinderUtilityDomainRow? {
        if let selectedDomainID, let matched = rows.first(where: { $0.id == selectedDomainID }) {
            return matched
        }
        return rows.first
    }

    private func hasCloudDrives(in finderController: DriveFinderController) -> Bool {
        !finderController.config.enabledAccountDIDs.isEmpty || !finderController.config.enabledTeamDrives.isEmpty
    }

    private func allPaused(in finderController: DriveFinderController) -> Bool {
        if finderController.config.syncPaused { return true }
        guard hasCloudDrives(in: finderController) else { return false }
        let allAccountsPaused = finderController.config.enabledAccountDIDs.allSatisfy {
            finderController.config.pausedAccountDIDs.contains($0)
        }
        let allTeamsPaused = finderController.config.enabledTeamDrives.allSatisfy {
            finderController.config.pausedAccountDIDs.contains($0.accountDID)
        }
        return allAccountsPaused && allTeamsPaused
    }

    var body: some View {
        Group {
            if let finderController = environmentFinderController {
                utilityContent(finderController: finderController)
            } else {
                ContentUnavailableView(
                    "Finder & Sync Unavailable",
                    systemImage: "externaldrive.badge.icloud",
                    description: Text("Finder integration is not available in this window.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(DriveTheme.workspaceCanvas)
            }
        }
        .navigationTitle("Finder & Sync")
    }

    private func utilityContent(finderController: DriveFinderController) -> some View {
        let rows = domainRows(using: finderController)
        let selectedRow = activeSelectedRow(in: rows)

        return HStack(spacing: 0) {
            centerPane(finderController: finderController, rows: rows, selectedRow: selectedRow)
                .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
                .background(DriveTheme.workspaceCanvas)

            DriveHairline(.vertical)

            rightInspectorPane(finderController: finderController, row: selectedRow)
                .frame(width: 350)
                .frame(maxHeight: .infinity)
                .background(DriveTheme.chromeFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))
        }
        .task {
            syncInitialSelection(from: rows)
            await finderController.refresh()
            await refreshAllCacheFootprints(finderController: finderController, rows: domainRows(using: finderController))
        }
        .task(id: finderController.needsApprovalAttention) {
            guard finderController.needsApprovalAttention else { return }
            await finderController.pollForApprovalWhilePending()
        }
        .onChange(of: session.finderUtilitySelectedDomainID) { _, requestedID in
            if let requestedID, !requestedID.isEmpty {
                selectedDomainID = requestedID
                maintenanceNotice = nil
                recoveryCode = ""
                unlockError = nil
            }
        }
        .onChange(of: selectedDomainID) { _, _ in
            copiedPath = false
            recoveryCode = ""
            unlockError = nil
        }
        .onChange(of: accountStore.accounts.map(\.id)) { _, _ in
            Task {
                await refreshAllCacheFootprints(finderController: finderController, rows: domainRows(using: finderController))
            }
        }
        .onChange(of: finderController.config.enabledTeamDrives.map(\.spaceURI)) { _, _ in
            Task {
                await refreshAllCacheFootprints(finderController: finderController, rows: domainRows(using: finderController))
            }
        }
    }

    // MARK: - Center Workspace Pane

    private func centerPane(
        finderController: DriveFinderController,
        rows: [DriveFinderUtilityDomainRow],
        selectedRow: DriveFinderUtilityDomainRow?
    ) -> some View {
        let pausedAll = allPaused(in: finderController)
        let hasCloud = hasCloudDrives(in: finderController)

        return VStack(alignment: .leading, spacing: 0) {
            // Top Header
            HStack(spacing: 12) {
                Text("Finder & Sync")
                    .font(.title2.bold())
                Spacer(minLength: 8)
                Button(pausedAll ? "Resume All" : "Pause All") {
                    Task { await finderController.setSyncPaused(!pausedAll) }
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(finderController.isDisabled || !hasCloud)

                Button(isSyncingAll ? "Syncing…" : "Sync All Now") {
                    isSyncingAll = true
                    Task {
                        defer { isSyncingAll = false }
                        await finderController.syncAllNow(accounts: accountStore.accounts)
                        await refreshAllCacheFootprints(finderController: finderController, rows: domainRows(using: finderController))
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(finderController.isDisabled || !hasCloud || isSyncingAll)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)

            DriveHairline()

            if finderController.isDisabled {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle")
                        .foregroundStyle(DriveTheme.systemAccent)
                    Text("Finder mounting and background sync are unavailable in sample and test sessions.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .background(DriveTheme.chromeFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))

                DriveHairline()
            }

            // Compact Single-Row Sync Cadence & System Strip
            systemStrip(finderController: finderController)

            DriveHairline()

            // Main Scrollable Workspace Content
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let error = finderController.lastError, !error.isEmpty {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle")
                                .foregroundStyle(DriveTheme.destructiveRed)
                            Text(error)
                                .font(.callout)
                                .foregroundStyle(DriveTheme.destructiveRed)
                                .textSelection(.enabled)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(
                            DriveTheme.bannerFill(
                                for: DriveTheme.destructiveRed,
                                colorScheme: colorScheme,
                                contrast: contrast,
                                reduceTransparency: reduceTransparency
                            ),
                            in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                                .strokeBorder(DriveTheme.destructiveRed.opacity(0.3), lineWidth: 1)
                        )
                    }

                    volumeTable(finderController: finderController, rows: rows, selectedID: selectedRow?.id)

                    if !finderController.staleDomainIDs.isEmpty {
                        staleDomainsBanner(finderController: finderController)
                    }

                    connectAccountSection(finderController: finderController)
                }
                .padding(20)
            }
        }
    }

    private func systemStrip(finderController: DriveFinderController) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 16) {
                // File Provider Extension status
                HStack(spacing: 6) {
                    if finderController.isDisabled {
                        Image(systemName: "externaldrive")
                            .foregroundStyle(.secondary)
                        Text("File Provider Paused")
                            .font(.body)
                            .foregroundStyle(.secondary)
                    } else if finderController.hasDisabledMountedDomains {
                        Image(systemName: "exclamationmark.triangle")
                            .foregroundStyle(DriveTheme.conflictAmber)
                        Text("File Provider Approval Needed")
                            .font(.body.weight(.medium))
                            .foregroundStyle(DriveTheme.conflictAmber)
                        Button("Extensions Settings…") {
                            finderController.openExtensionsSettings()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    } else if !finderController.registeredDomainIDs.isEmpty {
                        Image(systemName: "checkmark.circle")
                            .foregroundStyle(DriveTheme.encryptedGreen)
                        Text("File Provider Active")
                            .font(.body)
                            .foregroundStyle(.primary)
                    } else {
                        Image(systemName: "externaldrive")
                            .foregroundStyle(.secondary)
                        Text("No drives mounted")
                            .font(.body)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 8)

                // Authoritative global sync controls
                Toggle(isOn: Binding(
                    get: { finderController.config.backgroundSyncEnabled },
                    set: { enabled in Task { await finderController.setBackgroundSyncEnabled(enabled) } }
                )) {
                    Text("Sync when closed")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(finderController.isDisabled)

                HStack(spacing: 6) {
                    Text("Sync interval")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Picker("Sync interval", selection: Binding(
                        get: { finderController.config.clampedPollIntervalSeconds },
                        set: { value in Task { await finderController.setPollInterval(value) } }
                    )) {
                        Text("Every 30 seconds").tag(30)
                        Text("Every 1 minute").tag(60)
                        Text("Every 5 minutes").tag(300)
                        Text("Every 15 minutes").tag(900)
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 142)
                    .disabled(finderController.isDisabled)
                }

                Toggle(isOn: Binding(
                    get: { finderController.showMenuBarExtra },
                    set: { finderController.showMenuBarExtra = $0 }
                )) {
                    Text("Menu bar")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(finderController.isDisabled)
            }

            if !finderController.isDisabled && (finderController.needsLoginItemsApproval || finderController.needsHelperRegistration) {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(DriveTheme.conflictAmber)
                    if finderController.needsLoginItemsApproval {
                        Text("Background Helper requires approval under System Settings → Login Items.")
                            .font(.caption)
                            .foregroundStyle(DriveTheme.conflictAmber)
                        Spacer(minLength: 8)
                        Button("Open Login Items…") {
                            finderController.openLoginItemsSettings()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    } else {
                        Text(
                            finderController.agentStatus == .notFound
                                ? "Background Helper unavailable in this build."
                                : "Background Helper is not registered."
                        )
                        .font(.caption)
                        .foregroundStyle(DriveTheme.conflictAmber)
                        Spacer(minLength: 8)
                        Button("Register Helper") {
                            Task { await finderController.retryRegisterBackgroundAgent() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(DriveTheme.chromeFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))
    }

    private func volumeTable(
        finderController: DriveFinderController,
        rows: [DriveFinderUtilityDomainRow],
        selectedID: String?
    ) -> some View {
        VStack(spacing: 0) {
            // Table Header
            HStack(spacing: 12) {
                Text("Drive")
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("Sync State")
                    .frame(width: 136, alignment: .leading)
                Text("Local Cache")
                    .frame(width: 92, alignment: .trailing)
                Text("Mount")
                    .frame(width: 56, alignment: .center)
                Text("Actions")
                    .frame(width: 196, alignment: .trailing)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(DriveTheme.chromeFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))

            DriveHairline()

            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                if index > 0 {
                    DriveHairline()
                }
                volumeRow(finderController: finderController, row: row, isSelected: row.id == selectedID)
            }
        }
        .background(DriveTheme.subtleSurfaceFill.opacity(0.6), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
        .clipShape(RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
        )
    }

    private func volumeRow(
        finderController: DriveFinderController,
        row: DriveFinderUtilityDomainRow,
        isSelected: Bool
    ) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text(row.title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(
                        isSelected ? DriveTheme.systemAccent : (row.isMounted ? .primary : .secondary)
                    )
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let subtitle = row.subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text(row.syncStateSummary)
                .font(.callout)
                .foregroundStyle(row.isMounted ? healthColor(for: row.effectiveState, needsEnablement: row.needsSystemEnablement) : .secondary)
                .monospacedDigit()
                .lineLimit(1)
                .frame(width: 136, alignment: .leading)

            Text(cacheFootprintLabel(for: row))
                .font(.system(.callout, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(row.isMounted ? .primary : .secondary)
                .frame(width: 92, alignment: .trailing)

            HStack(spacing: 4) {
                if row.isBusy {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Toggle("", isOn: Binding(
                        get: { row.isMounted },
                        set: { enabled in
                            Task {
                                await toggleMount(enabled, for: row, finderController: finderController)
                            }
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(finderController.isDisabled || row.isBusy || isDisconnectedPersonal(row))
                    .accessibilityLabel("Mount \(row.title) in Finder")
                }
            }
            .frame(width: 56, alignment: .center)

            HStack(spacing: 10) {
                if row.isMounted && !finderController.isDisabled {
                    if row.supportsCloudSync, let did = row.accountDID {
                        Button(row.isPaused ? "Resume" : "Pause") {
                            Task { await finderController.setAccountSyncPaused(!row.isPaused, did: did) }
                        }
                        .buttonStyle(.plain)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .disabled(row.isBusy)

                        Button("Sync") {
                            Task { await syncSingleRow(row, finderController: finderController) }
                        }
                        .buttonStyle(.plain)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .disabled(row.isBusy || accountStore.account(for: did) == nil)
                    }

                    Button("Open in Finder") {
                        Task { await finderController.openInFinder(domainID: row.id) }
                    }
                    .buttonStyle(.plain)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(DriveTheme.systemAccent)
                } else {
                    Text("—")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(width: 196, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: 42)
        .background(isSelected ? DriveTheme.selectionFill : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            selectedDomainID = row.id
            session.finderUtilitySelectedDomainID = row.id
        }
    }

    private func staleDomainsBanner(finderController: DriveFinderController) -> some View {
        let count = finderController.staleDomainIDs.count
        return HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(DriveTheme.conflictAmber)
            Text("\(count) stale Finder \(count == 1 ? "domain" : "domains") detected")
                .font(.body)
                .foregroundStyle(DriveTheme.conflictAmber)
                .monospacedDigit()
            Spacer(minLength: 8)
            Button("Clean Up") {
                performStaleCleanup(finderController: finderController)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(finderController.isDisabled || isRunningMaintenance)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            DriveTheme.bannerFill(
                for: DriveTheme.conflictAmber,
                colorScheme: colorScheme,
                contrast: contrast,
                reduceTransparency: reduceTransparency
            ),
            in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                .strokeBorder(DriveTheme.conflictAmber.opacity(0.35), lineWidth: 1)
        )
    }

    private func connectAccountSection(finderController: DriveFinderController) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                session.isFinderUtilityConnectAccountExpanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: session.isFinderUtilityConnectAccountExpanded ? "chevron.down" : "plus")
                        .font(.caption.weight(.semibold))
                    Text("Connect Account")
                        .font(.callout.weight(.medium))
                }
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)

            if session.isFinderUtilityConnectAccountExpanded {
                DriveInlineConnectAccountPanel(
                    finderController: finderController,
                    onSignedIn: { account in
                        let newDomainID = finderController.domainID(for: account.id)
                        selectedDomainID = newDomainID
                        session.finderUtilitySelectedDomainID = newDomainID
                        session.isFinderUtilityConnectAccountExpanded = false
                        Task {
                            await finderController.syncAccountsManifest(
                                accountStore.accounts,
                                disconnectedAccounts: accountStore.disconnectedAccounts
                            )
                            await finderController.refresh()
                            await refreshCacheFootprint(for: newDomainID, kind: .personal(accountDID: account.id, handle: account.handle, isDisconnected: false), finderController: finderController)
                        }
                    },
                    onCancel: {
                        session.isFinderUtilityConnectAccountExpanded = false
                    }
                )
            }
        }
        .padding(.top, 2)
    }

    // MARK: - Persistent 350pt Right Maintenance Inspector

    private func rightInspectorPane(
        finderController: DriveFinderController,
        row: DriveFinderUtilityDomainRow?
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // Inspector Header
            HStack {
                Text(row?.title ?? "No Drive Selected")
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Text("Inspector")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)

            DriveHairline()

            if let row {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        cloudStoragePathSection(finderController: finderController, row: row)
                        inspectorMetadataSection(finderController: finderController, row: row)

                        if row.supportsCloudSync && row.isMounted && (row.effectiveState == .vaultLocked || row.effectiveState == .conflict || row.effectiveState == .authRequired) {
                            DriveHairline()
                            inspectorAttentionSection(finderController: finderController, row: row)
                        }

                        DriveHairline()
                        maintenanceActionsSection(finderController: finderController, row: row)

                        DriveHairline()
                        recentTransfersSection(finderController: finderController, row: row)
                    }
                    .padding(16)
                }
            } else {
                ContentUnavailableView(
                    "Select a Drive",
                    systemImage: "externaldrive",
                    description: Text("Select a mounted or unmounted drive to inspect its CloudStorage path, cache footprint, and maintenance actions.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func cloudStoragePathSection(
        finderController: DriveFinderController,
        row: DriveFinderUtilityDomainRow
    ) -> some View {
        let fullPath = finderController.domainRootURLs[row.id]?.path
        let displayPath = fullPath.map { ($0 as NSString).abbreviatingWithTildeInPath }
            ?? (row.isMounted ? "Waiting for Finder path…" : "Not mounted in Finder")

        return VStack(alignment: .leading, spacing: 6) {
            Text("CloudStorage Path")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Text(displayPath)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(fullPath != nil ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(displayPath)

                Spacer(minLength: 4)

                if let fullPath {
                    Button {
                        PasteboardHelper.copyString(fullPath)
                        copiedPath = true
                        let targetID = row.id
                        Task {
                            try? await Task.sleep(for: .seconds(1.5))
                            if selectedDomainID == targetID || activeSelectedRow(in: domainRows(using: finderController))?.id == targetID {
                                copiedPath = false
                            }
                        }
                    } label: {
                        Image(systemName: copiedPath ? "checkmark" : "doc.on.doc")
                            .font(.caption)
                            .foregroundStyle(copiedPath ? DriveTheme.encryptedGreen : .secondary)
                    }
                    .buttonStyle(.borderless)
                    .help(copiedPath ? "Copied CloudStorage path" : "Copy CloudStorage path")
                    .accessibilityLabel(copiedPath ? "Copied CloudStorage path" : "Copy CloudStorage path")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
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

    private func inspectorMetadataSection(
        finderController: DriveFinderController,
        row: DriveFinderUtilityDomainRow
    ) -> some View {
        let extensionState: (text: String, color: Color) = {
            if !row.isMounted { return ("Unmounted", .secondary) }
            if row.needsSystemEnablement { return ("Needs approval", DriveTheme.conflictAmber) }
            return ("Active", DriveTheme.encryptedGreen)
        }()

        let helperState: (text: String, color: Color) = {
            guard row.supportsCloudSync else { return ("Not required", .secondary) }
            guard finderController.config.backgroundSyncEnabled else { return ("Off", .secondary) }
            switch finderController.agentStatus {
            case .enabled: return ("Running", .primary)
            case .requiresApproval: return ("Approval needed", DriveTheme.conflictAmber)
            case .notFound: return ("Unavailable", DriveTheme.conflictAmber)
            default: return ("Not registered", DriveTheme.conflictAmber)
            }
        }()

        return VStack(alignment: .leading, spacing: 10) {
            inspectorKeyValueRow(label: "Local Cache") {
                Text(cacheFootprintLabel(for: row))
                    .font(.system(.callout, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
            }

            inspectorKeyValueRow(label: "Extension") {
                Text(extensionState.text)
                    .font(.callout)
                    .foregroundStyle(extensionState.color)
            }

            inspectorKeyValueRow(label: "Background Helper") {
                Text(helperState.text)
                    .font(.callout)
                    .foregroundStyle(helperState.color)
            }

            if let revision = row.revisionSummary {
                inspectorKeyValueRow(label: "Revision") {
                    Text(revision)
                        .font(.system(.caption, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                }
            }
        }
    }

    private func inspectorKeyValueRow<Value: View>(
        label: String,
        @ViewBuilder value: () -> Value
    ) -> some View {
        HStack {
            Text(label)
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            value()
        }
    }

    private func inspectorAttentionSection(
        finderController: DriveFinderController,
        row: DriveFinderUtilityDomainRow
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if row.effectiveState == .vaultLocked {
                HStack(spacing: 6) {
                    Image(systemName: "lock.shield.fill")
                        .foregroundStyle(DriveTheme.vaultIndigoGradient)
                    Text("Labyrinth Vault Locked")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(DriveTheme.conflictAmber)
                }
                Text("Enter your 40-character recovery code to unlock this drive and resume Finder sync.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 6) {
                    SecureField("40-character recovery code", text: $recoveryCode)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.caption, design: .monospaced))
                        .autocorrectionDisabled(true)
                        .privacySensitive()
                        .disabled(isUnlocking)
                        .onSubmit {
                            performInlineUnlock(for: row, finderController: finderController)
                        }

                    Button("Unlock") {
                        performInlineUnlock(for: row, finderController: finderController)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(recoveryCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isUnlocking)
                }

                if let unlockError, !unlockError.isEmpty {
                    Text(unlockError)
                        .font(.caption2)
                        .foregroundStyle(DriveTheme.destructiveRed)
                        .textSelection(.enabled)
                }
            } else if row.effectiveState == .conflict {
                HStack(spacing: 8) {
                    Label("Sync conflicts need review", systemImage: "exclamationmark.icloud")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(DriveTheme.conflictAmber)
                    Spacer()
                    Button("Resolve…") {
                        let url = DriveDeepLink.conflictsURL(
                            domainID: row.id,
                            accountDID: row.accountDID,
                            teamSpaceURI: row.teamSpaceURI
                        )
                        if let appCoordinator {
                            _ = appCoordinator.handleInProcessURL(url, openSettings: openSettings, openWindow: openWindow)
                        } else {
                            _ = finderController.openAppDeepLink(url)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            } else if row.effectiveState == .authRequired, let did = row.accountDID {
                HStack(spacing: 8) {
                    Label("Account needs reconnection", systemImage: "person.crop.circle.badge.exclamationmark")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(DriveTheme.conflictAmber)
                    Spacer()
                    Button("Reconnect…") {
                        Task { try? await accountStore.reconnect(did: did) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
        }
    }

    private func maintenanceActionsSection(
        finderController: DriveFinderController,
        row: DriveFinderUtilityDomainRow
    ) -> some View {
        let disabled = finderController.isDisabled || !row.isMounted || row.isBusy || isRunningMaintenance

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Button("Re-index Finder") {
                    performReindex(for: row, finderController: finderController)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .frame(maxWidth: .infinity)
                .disabled(disabled)

                Button("Evict Copies") {
                    performEvictCopies(for: row, finderController: finderController)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .frame(maxWidth: .infinity)
                .disabled(disabled || !row.supportsCloudSync)
                .help("Remove locally cached copies of synced cloud files while preserving unsynced edits")
            }

            if let maintenanceNotice, !maintenanceNotice.isEmpty {
                Text(maintenanceNotice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func recentTransfersSection(
        finderController: DriveFinderController,
        row: DriveFinderUtilityDomainRow
    ) -> some View {
        let items = row.status?.transferItems ?? []

        return VStack(alignment: .leading, spacing: 10) {
            Text("Recent Transfers")
                .font(.caption)
                .foregroundStyle(.secondary)

            if items.isEmpty {
                Text(row.isMounted ? "No recent Finder transfers for this drive." : "Mount this drive in Finder to track transfers.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(items) { item in
                        transferRow(item, domainID: row.id, finderController: finderController)
                    }
                }
            }
        }
    }

    private func transferRow(
        _ item: DriveDomainTransferItem,
        domainID: String,
        finderController: DriveFinderController
    ) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.filename)
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(item.errorMessage ?? item.relativePath)

                Text(transferSubtitle(for: item))
                    .font(.caption)
                    .foregroundStyle(transferSubtitleColor(for: item.state))
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Text(ByteCountFormatter.string(fromByteCount: item.byteSize, countStyle: .file))
                .font(.system(.caption, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.secondary)

            Button {
                Task { await finderController.revealItemInFinder(domainID: domainID, itemID: item.itemID) }
            } label: {
                Image(systemName: "folder")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help("Reveal in Finder")
            .accessibilityLabel("Reveal \(item.filename) in Finder")
        }
    }

    // MARK: - Actions & Async Helpers

    private func syncInitialSelection(from rows: [DriveFinderUtilityDomainRow]) {
        if let requested = session.finderUtilitySelectedDomainID,
           rows.contains(where: { $0.id == requested }) {
            selectedDomainID = requested
        } else if selectedDomainID == nil {
            selectedDomainID = rows.first?.id
        }
    }

    private func isDisconnectedPersonal(_ row: DriveFinderUtilityDomainRow) -> Bool {
        if case .personal(_, _, let isDisconnected) = row.kind {
            return isDisconnected
        }
        return false
    }

    private func cacheFootprintLabel(for row: DriveFinderUtilityDomainRow) -> String {
        guard row.supportsCloudSync else { return "—" }
        guard row.isMounted else { return "0 KB" }
        if let bytes = cachedFootprints[row.id] {
            return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        }
        return "Calculating…"
    }

    private func refreshAllCacheFootprints(
        finderController: DriveFinderController,
        rows: [DriveFinderUtilityDomainRow]
    ) async {
        for row in rows where row.supportsCloudSync && row.isMounted {
            await refreshCacheFootprint(for: row.id, kind: row.kind, finderController: finderController)
        }
    }

    private func refreshCacheFootprint(
        for domainID: String,
        kind: DriveFinderUtilityDomainRow.Kind,
        finderController: DriveFinderController
    ) async {
        switch kind {
        case .local:
            return
        case .personal(let accountDID, _, _):
            let bytes = await finderController.cachedFootprintBytes(forAccountID: accountDID)
            cachedFootprints[domainID] = bytes
        case .team(let record):
            let bytes = await finderController.cachedFootprintBytes(forTeamSpaceURI: record.spaceURI)
            cachedFootprints[domainID] = bytes
        }
    }

    private func toggleMount(
        _ enabled: Bool,
        for row: DriveFinderUtilityDomainRow,
        finderController: DriveFinderController
    ) async {
        switch row.kind {
        case .local:
            await finderController.setLocalDriveEnabled(enabled)
        case .personal(let accountDID, _, _):
            guard let account = accountStore.account(for: accountDID) else { return }
            await finderController.setAccountFinderEnabled(enabled, account: account)
        case .team(let record):
            let account = accountStore.account(for: record.accountDID)
            await finderController.setTeamDriveFinderEnabled(enabled, teamRecord: record, account: account)
        }
        if enabled {
            await refreshCacheFootprint(for: row.id, kind: row.kind, finderController: finderController)
        } else {
            cachedFootprints.removeValue(forKey: row.id)
        }
    }

    private func syncSingleRow(
        _ row: DriveFinderUtilityDomainRow,
        finderController: DriveFinderController
    ) async {
        switch row.kind {
        case .local:
            await finderController.syncNow(account: nil)
        case .personal(let accountDID, _, _):
            guard let account = accountStore.account(for: accountDID) else { return }
            await finderController.syncNow(account: account)
        case .team(let record):
            guard let account = accountStore.account(for: record.accountDID) else { return }
            await finderController.syncNow(teamRecord: record, account: account)
        }
        await refreshCacheFootprint(for: row.id, kind: row.kind, finderController: finderController)
    }

    private func performReindex(
        for row: DriveFinderUtilityDomainRow,
        finderController: DriveFinderController
    ) {
        isRunningMaintenance = true
        maintenanceNotice = nil
        Task {
            defer { isRunningMaintenance = false }
            await finderController.reindexDomain(domainID: row.id)
            maintenanceNotice = "Signaled Finder to re-index \(row.title)."
        }
    }

    private func performEvictCopies(
        for row: DriveFinderUtilityDomainRow,
        finderController: DriveFinderController
    ) {
        isRunningMaintenance = true
        maintenanceNotice = nil
        Task {
            defer { isRunningMaintenance = false }
            let result: DriveEvictionResult
            switch row.kind {
            case .local:
                return
            case .personal(let accountDID, _, _):
                result = await finderController.evictDownloadedCopies(accountID: accountDID)
            case .team(let record):
                result = await finderController.evictDownloadedCopies(teamSpaceURI: record.spaceURI)
            }
            await refreshCacheFootprint(for: row.id, kind: row.kind, finderController: finderController)
            maintenanceNotice = DriveFinderUtilityProjection.evictionFeedback(for: result)
        }
    }

    private func performStaleCleanup(finderController: DriveFinderController) {
        isRunningMaintenance = true
        maintenanceNotice = nil
        Task {
            defer { isRunningMaintenance = false }
            let removed = await finderController.cleanupStaleDomains()
            maintenanceNotice = DriveFinderUtilityProjection.staleCleanupFeedback(removedCount: removed)
        }
    }

    private func performInlineUnlock(
        for row: DriveFinderUtilityDomainRow,
        finderController: DriveFinderController
    ) {
        let code = recoveryCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return }

        isUnlocking = true
        unlockError = nil

        Task {
            defer { isUnlocking = false }
            do {
                switch row.kind {
                case .local:
                    return
                case .personal(let accountDID, _, _):
                    guard let account = accountStore.account(for: accountDID) else { return }
                    try await finderController.unlockVault(for: account, recoveryCode: code)
                case .team(let record):
                    guard let account = accountStore.account(for: record.accountDID) else { return }
                    try await finderController.unlockTeamVault(teamRecord: record, account: account, recoveryCode: code)
                }
                recoveryCode = ""
                maintenanceNotice = "Unlocked Labyrinth vault for \(row.title)."
                await refreshCacheFootprint(for: row.id, kind: row.kind, finderController: finderController)
            } catch {
                unlockError = DriveBrowser.describe(error)
            }
        }
    }

    private func transferSubtitle(for item: DriveDomainTransferItem) -> String {
        let verb: String
        switch item.state {
        case .synced:
            verb = item.direction == .download ? "Downloaded" : "Uploaded"
        case .pending:
            verb = "Pending"
        case .transferring:
            verb = item.direction == .download ? "Downloading" : "Uploading"
        case .conflict:
            verb = "Conflict"
        case .failed:
            verb = "Failed"
        }
        let relative = item.updatedAt.formatted(.relative(presentation: .named))
        return "\(verb) · \(relative)"
    }

    private func transferSubtitleColor(for state: DriveTransferItemState) -> Color {
        switch state {
        case .synced, .pending: .secondary
        case .transferring: DriveTheme.systemAccent
        case .conflict: DriveTheme.conflictAmber
        case .failed: DriveTheme.destructiveRed
        }
    }

    private func healthColor(for state: DriveSyncHealthState, needsEnablement: Bool) -> Color {
        if needsEnablement { return DriveTheme.conflictAmber }
        switch state {
        case .upToDate: .primary
        case .syncing, .pendingUpload: DriveTheme.systemAccent
        case .offline, .limited, .paused: .secondary
        case .conflict, .vaultLocked, .authRequired: DriveTheme.conflictAmber
        case .error: DriveTheme.destructiveRed
        }
    }
}

// MARK: - Inline Anchored Account Connection Panel (Zero Nested Sheets)

private struct DriveInlineConnectAccountPanel: View {
    private static let waitingTimeoutHintThreshold: TimeInterval = 15

    let finderController: DriveFinderController
    let onSignedIn: @MainActor (AccountStore.Account) -> Void
    let onCancel: () -> Void

    @Environment(AccountStore.self) private var accountStore
    @Environment(\.colorSchemeContrast) private var contrast

    @State private var handle = ""
    @State private var mountInFinderAfterSignIn = true
    @State private var isStartingLogin = false
    @State private var loginTask: Task<Void, Never>?
    @FocusState private var handleFieldFocused: Bool

    private var normalizedHandle: String {
        AccountStore.normalizeHandle(handle)
    }

    private var handleHint: String? {
        AddAccountView.inputHint(for: handle)
    }

    private var awaitingAttempt: (startedAt: Date, authorizationURL: URL)? {
        if case .awaitingCallback(_, let startedAt, let authorizationURL, _) = accountStore.oauthAttemptState {
            return (startedAt, authorizationURL)
        }
        return nil
    }

    private var failedMessage: String? {
        if case .failed(_, let message) = accountStore.oauthAttemptState {
            return message
        }
        return nil
    }

    private var isBusy: Bool {
        isStartingLogin || awaitingAttempt != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Connect an ATProto Account")
                    .font(.headline)
                Spacer()
                Button("Close") {
                    cancelLogin()
                    onCancel()
                }
                .buttonStyle(.plain)
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Text("@")
                        .font(.system(.body, design: .monospaced).weight(.semibold))
                        .foregroundStyle(.secondary)
                    TextField("alice.bsky.social or did:plc:…", text: $handle)
                        .textFieldStyle(.plain)
                        .font(.body)
                        .autocorrectionDisabled(true)
                        .focused($handleFieldFocused)
                        .disabled(isBusy)
                        .onSubmit {
                            startLogin()
                        }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(DriveTheme.inputSurface, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control))
                .driveFocusRing(handleFieldFocused, cornerRadius: DriveTheme.Radius.control)

                Button("Continue in Browser") {
                    startLogin()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(normalizedHandle.isEmpty || isBusy)
            }

            if let handleHint {
                Text(handleHint)
                    .font(.caption)
                    .foregroundStyle(DriveTheme.conflictAmber)
            } else {
                Toggle("Mount in Finder immediately after sign-in", isOn: $mountInFinderAfterSignIn)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .disabled(finderController.isDisabled || isBusy)
            }

            if let awaiting = awaitingAttempt {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Waiting for browser sign-in…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Reopen Browser") {
                        NSWorkspace.shared.open(awaiting.authorizationURL)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                TimelineView(.periodic(from: awaiting.startedAt, by: 1)) { context in
                    if context.date.timeIntervalSince(awaiting.startedAt) >= Self.waitingTimeoutHintThreshold {
                        Text("Taking longer than expected? Reopen the browser to finish signing in, or cancel and try again.")
                            .font(.caption)
                            .foregroundStyle(DriveTheme.conflictAmber)
                    }
                }
            } else if isStartingLogin {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Resolving handle and preparing OAuth session…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else if let failedMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(DriveTheme.destructiveRed)
                    Text(failedMessage)
                        .font(.caption)
                        .foregroundStyle(DriveTheme.destructiveRed)
                        .textSelection(.enabled)
                }
            }
        }
        .padding(14)
        .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
        )
        .onAppear {
            accountStore.resetOAuthAttemptState()
            handleFieldFocused = true
        }
        .onDisappear {
            cancelLogin()
        }
    }

    private func startLogin() {
        let targetHandle = normalizedHandle
        guard !targetHandle.isEmpty, !isBusy else { return }

        loginTask?.cancel()
        accountStore.cancelActiveOAuthAttempt()
        isStartingLogin = true

        loginTask = Task {
            defer {
                isStartingLogin = false
                loginTask = nil
            }
            let account: AccountStore.Account
            do {
                account = try await accountStore.signIn(handle: targetHandle)
            } catch {
                return
            }
            if mountInFinderAfterSignIn && !finderController.isDisabled {
                await finderController.setAccountFinderEnabled(true, account: account)
            }
            handle = ""
            onSignedIn(account)
        }
    }

    private func cancelLogin() {
        loginTask?.cancel()
        loginTask = nil
        isStartingLogin = false
        accountStore.cancelActiveOAuthAttempt()
    }
}
