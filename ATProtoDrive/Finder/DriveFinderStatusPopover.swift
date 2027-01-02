import AppKit
import ServiceManagement
import SwiftUI

struct DriveFinderStatusPopover: View {
    @Bindable var model: DriveBrowser
    var onOpenDeepLink: (@MainActor (URL) -> Bool)?
    var dismissPopover: () -> Void
    @Environment(DriveFinderController.self) private var finderController
    @Environment(DriveAppCoordinator.self) private var appCoordinator: DriveAppCoordinator?
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow

    @State private var working = false
    @State private var recoveryCode = ""
    @State private var unlocking = false
    @State private var unlockError: String?

    init(
        model: DriveBrowser,
        initiallyExpandedDiagnostics: Bool = false,
        onOpenDeepLink: (@MainActor (URL) -> Bool)? = nil,
        dismissPopover: @escaping () -> Void
    ) {
        _ = initiallyExpandedDiagnostics
        self.model = model
        self.onOpenDeepLink = onOpenDeepLink
        self.dismissPopover = dismissPopover
    }

    private var domainID: String {
        if let teamURI = model.teamDrive?.spaceURI {
            return finderController.domainID(forTeamSpaceURI: teamURI)
        }
        return finderController.domainID(for: model.account?.id)
    }

    private var driveDisplayName: String {
        if let team = model.teamDrive {
            return team.displayTitle
        }
        if let account = model.account {
            return account.handle.isEmpty ? account.id : account.handle
        }
        return DriveDomainDescriptor.localDisplayName
    }

    private var isMounted: Bool {
        if let teamURI = model.teamDrive?.spaceURI {
            return finderController.isMounted(forTeamSpaceURI: teamURI)
        }
        return finderController.isMounted(for: model.account?.id)
    }

    private var needsSystemEnablement: Bool {
        let userEnabled = model.teamDrive.map { finderController.isUserEnabled(forTeamSpaceURI: $0.spaceURI) }
            ?? finderController.isUserEnabled(for: model.account?.id)
        return isMounted && finderController.registeredDomainIDs.contains(domainID) && !userEnabled
    }

    private var status: DriveDomainSyncStatus? {
        if let teamURI = model.teamDrive?.spaceURI {
            return finderController.status(forTeamSpaceURI: teamURI)
        }
        return finderController.status(for: model.account?.id)
    }

    private var isDrivePaused: Bool {
        finderController.isPaused(accountDID: model.account?.id)
    }

    private var effectiveState: DriveSyncHealthState {
        if model.account != nil && isDrivePaused {
            return .paused
        }
        return status?.state ?? .upToDate
    }

    private var isBusy: Bool {
        working || unlocking || finderController.busyDomainIDs.contains(domainID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if finderController.isDisabled {
                Text("Finder integration is unavailable in sample and test sessions.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(14)
            } else {
                summarySection

                if needsSystemEnablement {
                    Divider()
                    enablementSection
                }

                if model.account != nil && (effectiveState == .vaultLocked || effectiveState == .conflict || effectiveState == .authRequired) {
                    Divider()
                    attentionSection
                }

                if let error = status?.lastError ?? finderController.lastError, !error.isEmpty, effectiveState != .vaultLocked {
                    Divider()
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(effectiveState == .limited ? Color.secondary : Color.red)
                        .textSelection(.enabled)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                }

                Divider()
                footerSection
            }
        }
        .frame(width: 312)
        .foregroundStyle(.primary)
        .labelStyle(.titleAndIcon)
        .task {
            await finderController.refresh()
        }
        .task(id: finderController.needsApprovalAttention) {
            guard finderController.needsApprovalAttention else { return }
            await finderController.pollForApprovalWhilePending()
        }
        .onDisappear {
            recoveryCode = ""
            unlockError = nil
        }
    }

    private var summarySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(driveDisplayName)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(statusSubtitle)
                        .font(.caption)
                        .foregroundStyle(isMounted ? statusColor(for: effectiveState) : .secondary)
                        .monospacedDigit()
                }
                Spacer(minLength: 8)
                if isBusy {
                    ProgressView()
                        .controlSize(.small)
                }
                Toggle("", isOn: Binding(
                    get: { isMounted },
                    set: { enabled in toggleMount(enabled) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(isBusy)
                .accessibilityLabel("Show \(driveDisplayName) in Finder")
            }

            if isMounted {
                HStack(spacing: 8) {
                    Button("Open in Finder", systemImage: "folder") {
                        Task { await finderController.openInFinder(domainID: domainID) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    if let account = model.account {
                        Button("Sync Now", systemImage: "arrow.triangle.2.circlepath") {
                            Task {
                                if let teamDrive = model.teamDrive {
                                    await finderController.syncNow(teamDrive: teamDrive, account: account)
                                } else {
                                    await finderController.syncNow(account: account)
                                }
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isBusy)
                    }

                    Spacer(minLength: 0)
                }
            } else {
                Text("Turn on to mount this drive in Finder’s sidebar.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
    }

    private var statusSubtitle: String {
        guard isMounted else { return "Not mounted in Finder" }
        if needsSystemEnablement { return "Approval needed in System Settings" }
        if model.account == nil { return "Mounted in Finder" }
        let pending = status?.pendingChangesCount ?? 0
        if (effectiveState == .syncing || effectiveState == .pendingUpload) && pending > 0 {
            return "\(effectiveState.displayLabel) · \(pending) pending"
        }
        if effectiveState == .limited, let resumes = status?.resumesAt, resumes > Date() {
            return "Waiting for server"
        }
        if effectiveState == .upToDate, let synced = status?.lastSyncedAt {
            let formatted = synced.formatted(.relative(presentation: .named))
            return "In Finder · Synced \(formatted)"
        }
        return effectiveState.displayLabel
    }

    private var enablementSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Label("Enable ATProtoDrive in System Settings", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(DriveTheme.conflictAmber)
                Spacer()
                if finderController.isPollingForApproval {
                    Text("Checking…")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Text("Turn on ATProtoDrive under System Settings → General → Login Items & Extensions → File Providers.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("Open Extensions Settings…") {
                    finderController.openExtensionsSettings()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                Button("Refresh") {
                    Task { await finderController.refresh() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(14)
        .background(DriveTheme.conflictAmber.opacity(0.06))
    }

    private var attentionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if effectiveState == .vaultLocked {
                HStack(spacing: 6) {
                    Image(systemName: "lock.shield.fill")
                        .foregroundStyle(DriveTheme.vaultIndigoGradient)
                    Text("Unlock required")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(DriveTheme.conflictAmber)
                }
                HStack(spacing: 6) {
                    SecureField("40-character recovery code", text: $recoveryCode)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.caption, design: .monospaced))
                        .autocorrectionDisabled(true)
                        .privacySensitive()
                        .disabled(unlocking)
                        .onSubmit {
                            performInlineUnlock()
                        }

                    Button("Unlock") {
                        performInlineUnlock()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(recoveryCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || unlocking)
                }
                if let unlockError, !unlockError.isEmpty {
                    Text(unlockError)
                        .font(.caption2)
                        .foregroundStyle(DriveTheme.destructiveRed)
                        .textSelection(.enabled)
                }
            } else if effectiveState == .conflict {
                HStack(spacing: 8) {
                    Label("Conflicting changes need review", systemImage: "exclamationmark.icloud")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(DriveTheme.conflictAmber)
                    Spacer()
                    Button("Resolve…") {
                        dismissPopover()
                        model.openOfflineConflicts()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            } else if effectiveState == .authRequired, let account = model.account {
                HStack(spacing: 8) {
                    Label("Reconnect account to sync", systemImage: "person.crop.circle.badge.exclamationmark")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(DriveTheme.conflictAmber)
                    Spacer()
                    Button("Sign In…") {
                        dismissPopover()
                        openRoute(DriveDeepLink.reconnectURL(accountDID: account.id))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
        }
        .padding(14)
    }

    private var footerSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Manage sync schedule, local cache, eviction, and Finder diagnostics in the main workspace.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                let url = DriveDeepLink.finderSyncURL(domainID: domainID)
                dismissPopover()
                openRoute(url)
            } label: {
                HStack {
                    Label("Manage in Finder & Sync…", systemImage: "arrow.triangle.2.circlepath")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(14)
    }

    private func openRoute(_ url: URL) {
        if let onOpenDeepLink, onOpenDeepLink(url) {
            return
        }
        if let appCoordinator,
           appCoordinator.handleInProcessURL(url, openSettings: openSettings, openWindow: openWindow) {
            return
        }
        _ = finderController.openAppDeepLink(url)
    }

    private func performInlineUnlock() {
        guard let account = model.account else { return }
        let code = recoveryCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return }

        unlocking = true
        unlockError = nil

        Task {
            defer { unlocking = false }
            do {
                if let teamDrive = model.teamDrive, let teamStorage = model.teamStorage {
                    try await teamStorage.unlock(with: code)
                    await finderController.handleVaultUnlocked(teamSpaceURI: teamDrive.spaceURI)
                } else {
                    try await finderController.unlockVault(for: account, recoveryCode: code)
                }
                recoveryCode = ""
                await model.load()
            } catch {
                unlockError = DriveBrowser.describe(error)
            }
        }
    }

    private func toggleMount(_ enabled: Bool) {
        working = true
        Task {
            defer { working = false }
            if let teamDrive = model.teamDrive, let account = model.account {
                await finderController.setTeamDriveFinderEnabled(enabled, drive: teamDrive, account: account)
            } else if let account = model.account {
                await finderController.setAccountFinderEnabled(enabled, account: account)
            } else {
                await finderController.setLocalDriveEnabled(enabled)
            }
        }
    }

    private func statusColor(for state: DriveSyncHealthState) -> Color {
        switch state {
        case .upToDate: DriveTheme.encryptedGreen
        case .syncing, .pendingUpload: DriveTheme.systemAccent
        case .offline, .limited, .paused: .secondary
        case .conflict, .vaultLocked, .authRequired: DriveTheme.conflictAmber
        case .error: DriveTheme.destructiveRed
        }
    }
}
