import AppKit
import ServiceManagement
import SwiftUI

struct DriveMenuBarView: View {
    @Environment(DriveFinderController.self) private var finderController
    @Environment(AccountStore.self) private var accountStore
    @Environment(\.openWindow) private var openWindow

    @State private var recoveryCodes: [String: String] = [:]
    @State private var unlockingDomainIDs: Set<String> = []
    @State private var unlockErrors: [String: String] = [:]

    private var enabledDIDs: [String] {
        finderController.config.enabledAccountDIDs.sorted()
    }

    private var enabledTeams: [DrivePersistedTeamDriveRecord] {
        finderController.config.enabledTeamDrives.sorted { $0.displayName < $1.displayName }
    }

    private var allPaused: Bool {
        finderController.config.syncPaused ||
            (!enabledDIDs.isEmpty && enabledDIDs.allSatisfy { finderController.config.pausedAccountDIDs.contains($0) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerSection

            if finderController.hasDisabledMountedDomains || finderController.agentStatus == .requiresApproval {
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
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
            }

            Divider()
            footerSection
        }
        .frame(width: 340)
        .task {
            await finderController.refresh()
        }
        .onDisappear {
            recoveryCodes.removeAll()
            unlockErrors.removeAll()
        }
    }

    private var headerSection: some View {
        let health = finderController.aggregateHealthState
        let transferItems = finderController.aggregateTransferItems
        let pendingItems = transferItems.filter { $0.item.state != .synced }
        let syncedItems = transferItems.filter { $0.item.state == .synced }
        let totalFiles = pendingItems.count + syncedItems.count
        let showProgress = health == .syncing || !pendingItems.isEmpty || finderController.totalPendingCount > 0

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("ATProtoDrive · \(health.displayLabel)")
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                Image(systemName: health.systemImage)
                    .font(.callout)
                    .foregroundStyle(statusColor(for: health))
            }

            if showProgress {
                let completed = Double(syncedItems.count)
                let total = Double(max(totalFiles, max(finderController.totalPendingCount, 1)))
                ProgressView(value: min(completed, total), total: total)
                    .progressViewStyle(.linear)
                    .tint(.accentColor)
                    .controlSize(.small)
            }

            HStack(alignment: .center, spacing: 8) {
                Text(progressSubtitle(
                    pendingCount: max(pendingItems.count, finderController.totalPendingCount),
                    syncedCount: syncedItems.count,
                    remainingBytes: finderController.totalRemainingBytes
                ))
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
                    .disabled(enabledDIDs.isEmpty && enabledTeams.isEmpty)

                    Button("Sync Now") {
                        Task { await finderController.syncAllNow(accounts: accountStore.accounts) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(enabledDIDs.isEmpty && enabledTeams.isEmpty)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var systemAttentionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if finderController.hasDisabledMountedDomains {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.caption)
                    Text("Enable ATProtoDrive in Extensions Settings")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Button("Settings…") {
                        finderController.openExtensionsSettings()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    Button {
                        Task { await finderController.refresh() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .help("Refresh Status")
                }
            }

            if finderController.agentStatus == .requiresApproval {
                HStack(spacing: 8) {
                    Image(systemName: "person.badge.clock")
                        .foregroundStyle(.orange)
                        .font(.caption)
                    Text("Background helper needs Login Items approval")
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
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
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
                Text("No drives mounted in Finder")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 6)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    private var localDomainRow: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(DriveDomainDescriptor.localDisplayName)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Text("Mounted")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                Task { await finderController.openInFinder(domainID: DriveDomainDescriptor.localDomainRawID) }
            } label: {
                Image(systemName: "arrow.up.forward.square")
                    .font(.callout)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help("Open On My Mac in Finder")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
    }

    private func teamDomainRow(for team: DrivePersistedTeamDriveRecord) -> some View {
        let domainID = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: team.spaceURI)
        let account = accountStore.account(for: team.accountDID)
        let isPaused = finderController.isPaused(accountDID: team.accountDID)
        let status = finderController.statuses[domainID]
        let effectiveState: DriveSyncHealthState = isPaused ? .paused : (status?.state ?? .upToDate)
        let isBusy = finderController.busyDomainIDs.contains(domainID) || unlockingDomainIDs.contains(domainID)
        let target = DriveRecoveryRequest.Target.teamDrive(accountDID: team.accountDID, spaceURI: team.spaceURI)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(team.displayName)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(domainSubtitle(state: effectiveState, pendingCount: status?.pendingChangesCount ?? 0))
                        .font(.caption)
                        .foregroundStyle(statusColor(for: effectiveState))
                        .monospacedDigit()
                }
                Spacer(minLength: 4)

                if effectiveState == .vaultLocked {
                    Image(systemName: "lock.shield.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .accessibilityLabel("Vault locked")
                } else {
                    HStack(spacing: 6) {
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
                    }
                }
            }

            if effectiveState == .vaultLocked {
                vaultUnlockInlineView(domainID: domainID, account: account, isBusy: isBusy) {
                    performTeamInlineUnlock(domainID: domainID, team: team, account: account)
                }
            } else {
                domainRecoveryBanner(state: effectiveState, status: status, target: target)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, effectiveState == .vaultLocked ? 8 : 5)
        .background(
            effectiveState == .vaultLocked ? Color.secondary.opacity(0.08) : Color.clear,
            in: RoundedRectangle(cornerRadius: 8)
        )
    }

    private func accountDomainRow(for did: String) -> some View {
        let domainID = DriveDomainDescriptor.domainRawID(forAccountDID: did)
        let account = accountStore.account(for: did)
        let handle = account?.handle
            ?? finderController.config.accountHandles[did]
            ?? String(did.suffix(8))
        let isPaused = finderController.isPaused(accountDID: did)
        let status = finderController.statuses[domainID]
        let effectiveState: DriveSyncHealthState = isPaused ? .paused : (status?.state ?? .upToDate)
        let isBusy = finderController.busyDomainIDs.contains(domainID) || unlockingDomainIDs.contains(domainID)
        let target = DriveRecoveryRequest.Target.personalDrive(accountDID: did)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(handle)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(domainSubtitle(state: effectiveState, pendingCount: status?.pendingChangesCount ?? 0))
                        .font(.caption)
                        .foregroundStyle(statusColor(for: effectiveState))
                        .monospacedDigit()
                }
                Spacer(minLength: 4)

                if effectiveState == .vaultLocked {
                    Image(systemName: "lock.shield.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .accessibilityLabel("Vault locked")
                } else {
                    HStack(spacing: 6) {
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
                    }
                }
            }

            if effectiveState == .vaultLocked {
                vaultUnlockInlineView(domainID: domainID, account: account, isBusy: isBusy) {
                    performInlineUnlock(domainID: domainID, account: account)
                }
            } else {
                domainRecoveryBanner(state: effectiveState, status: status, target: target)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, effectiveState == .vaultLocked ? 8 : 5)
        .background(
            effectiveState == .vaultLocked ? Color.secondary.opacity(0.08) : Color.clear,
            in: RoundedRectangle(cornerRadius: 8)
        )
    }

    @ViewBuilder
    private func domainRecoveryBanner(
        state: DriveSyncHealthState,
        status: DriveDomainSyncStatus?,
        target: DriveRecoveryRequest.Target
    ) -> some View {
        switch state {
        case .conflict:
            HStack {
                Text("Conflicting changes need review in ATProtoDrive.")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Spacer()
                Button("Resolve…") {
                    routeRecovery(target: target, action: .resolveConflict)
                }
                .buttonStyle(.link)
                .font(.caption)
            }
        case .authRequired:
            HStack {
                Text("Sign in again to resume Finder sync.")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Spacer()
                Button("Sign In…") {
                    routeRecovery(target: target, action: .authenticate)
                }
                .buttonStyle(.link)
                .font(.caption)
            }
        case .error:
            HStack(alignment: .firstTextBaseline) {
                Text(status?.lastError ?? "Sync encountered an error.")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
                Spacer()
                Button("Open in App…") {
                    routeRecovery(target: target, action: .openDrive)
                }
                .buttonStyle(.link)
                .font(.caption)
            }
        default:
            EmptyView()
        }
    }

    private func vaultUnlockInlineView(
        domainID: String,
        account: AccountStore.Account?,
        isBusy: Bool,
        onUnlock: @escaping @MainActor () -> Void
    ) -> some View {
        let codeBinding = Binding<String>(
            get: { recoveryCodes[domainID] ?? "" },
            set: { recoveryCodes[domainID] = $0 }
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
                        onUnlock()
                    }

                Button("Unlock") {
                    onUnlock()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(trimmed.isEmpty || isBusy || account == nil)
            }

            if let error = unlockErrors[domainID], !error.isEmpty {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
        }
    }

    private var transferQueueSection: some View {
        let entries = finderController.aggregateTransferItems
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(entries) { entry in
                    transferRow(entry)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .frame(maxHeight: 168)
    }

    private func transferRow(_ entry: DriveFinderController.AggregateTransferEntry) -> some View {
        let item = entry.item
        let account = entry.accountDID.flatMap { accountStore.account(for: $0) }
        let isSynced = item.state == .synced
        let summaryText = transferSummaryText(for: item)

        return HStack(spacing: 6) {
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

                if !isSynced {
                    Button {
                        guard let account else { return }
                        Task { await finderController.syncNow(account: account) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption)
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .disabled(account == nil || finderController.busyDomainIDs.contains(entry.domainID))
                    .help("Retry sync")
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
    }

    private var footerSection: some View {
        HStack {
            Button("Open ATProtoDrive") {
                activateMainWindow()
            }
            .buttonStyle(.plain)
            .font(.callout)
            .foregroundStyle(.secondary)

            Spacer()

            Button("Quit") {
                NSApplication.shared.terminate(nil)
            }
            .buttonStyle(.plain)
            .font(.callout)
            .foregroundStyle(.secondary)
            .keyboardShortcut("q")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func performInlineUnlock(domainID: String, account: AccountStore.Account?) {
        guard let account else { return }
        let code = (recoveryCodes[domainID] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return }

        unlockingDomainIDs.insert(domainID)
        unlockErrors.removeValue(forKey: domainID)

        Task {
            defer { unlockingDomainIDs.remove(domainID) }
            do {
                try await finderController.unlockVault(for: account, recoveryCode: code)
                recoveryCodes.removeValue(forKey: domainID)
            } catch {
                unlockErrors[domainID] = DriveBrowser.describe(error)
            }
        }
    }

    private func performTeamInlineUnlock(
        domainID: String,
        team: DrivePersistedTeamDriveRecord,
        account: AccountStore.Account?
    ) {
        guard let account else { return }
        let code = (recoveryCodes[domainID] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return }

        unlockingDomainIDs.insert(domainID)
        unlockErrors.removeValue(forKey: domainID)

        Task {
            defer { unlockingDomainIDs.remove(domainID) }
            do {
                try await finderController.unlockVault(forTeamDrive: team, account: account, recoveryCode: code)
                recoveryCodes.removeValue(forKey: domainID)
            } catch {
                unlockErrors[domainID] = DriveBrowser.describe(error)
            }
        }
    }

    private func routeRecovery(target: DriveRecoveryRequest.Target, action: DriveRecoveryRequest.Action) {
        finderController.requestRecovery(target: target, action: action)
        activateMainWindow()
    }

    private func activateMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if let window = NSApp.windows.first(where: { $0.canBecomeMain && $0.isVisible }) {
            window.makeKeyAndOrderFront(nil)
        } else {
            openWindow(id: "main")
        }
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
        return agentSubtitle
    }

    private func domainSubtitle(state: DriveSyncHealthState, pendingCount: Int) -> String {
        if (state == .syncing || state == .pendingUpload) && pendingCount > 0 {
            return "\(state.displayLabel) · \(pendingCount) pending"
        }
        return state.displayLabel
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
        switch finderController.agentStatus {
        case .enabled: "Background sync active"
        case .requiresApproval: "Background helper needs approval"
        default: finderController.config.backgroundSyncEnabled ? "Background sync ready" : "Background sync off"
        }
    }
}
