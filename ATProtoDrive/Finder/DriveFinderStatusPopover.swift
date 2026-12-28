import AppKit
import ServiceManagement
import SwiftUI

struct DriveFinderStatusPopover: View {
    @Bindable var model: DriveBrowser
    var dismissPopover: () -> Void
    @Environment(DriveFinderController.self) private var finderController

    @State private var working = false
    @State private var recoveryCode = ""
    @State private var unlocking = false
    @State private var unlockError: String?

    private var domainID: String {
        if let teamURI = model.teamDrive?.spaceURI {
            return finderController.domainID(forTeamSpaceURI: teamURI)
        }
        return finderController.domainID(for: model.account?.id)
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
                controlsSection

                if needsSystemEnablement {
                    Divider()
                    enablementSection
                }

                if model.account != nil && (effectiveState == .vaultLocked || effectiveState == .conflict) {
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

                if isMounted {
                    Divider()
                    transferQueueSection
                }
            }
        }
        .frame(width: 360)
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

    private var controlsSection: some View {
        VStack(alignment: .leading, spacing: 11) {
            Toggle(isOn: Binding(
                get: { isMounted },
                set: { enabled in toggleMount(enabled) }
            )) {
                Text("Show in Finder")
                    .font(.callout.weight(.medium))
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(isBusy)

            if let account = model.account {
                Toggle(isOn: Binding(
                    get: { finderController.config.backgroundSyncEnabled },
                    set: { enabled in Task { await finderController.setBackgroundSyncEnabled(enabled) } }
                )) {
                    Text("Sync when ATProtoDrive is closed")
                        .font(.callout.weight(.medium))
                }
                .toggleStyle(.switch)
                .controlSize(.small)

                if finderController.agentStatus == .requiresApproval {
                    HStack(spacing: 8) {
                        Label("Login Items approval needed", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("Open Settings…") {
                            finderController.openLoginItemsSettings()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                } else if finderController.needsHelperRegistration {
                    HStack(spacing: 8) {
                        Label(
                            finderController.agentStatus == .notFound
                                ? "Background helper unavailable"
                                : "Background helper not registered",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)
                        Spacer()
                        Button("Register Helper") {
                            Task { await finderController.retryRegisterBackgroundAgent() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }

                HStack {
                    Text("Sync interval")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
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
                    .frame(width: 148)
                }

                Toggle(isOn: Binding(
                    get: { finderController.showMenuBarExtra },
                    set: { finderController.showMenuBarExtra = $0 }
                )) {
                    Text("Show in menu bar")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .toggleStyle(.switch)
                .controlSize(.small)

                if isMounted {
                    HStack(spacing: 6) {
                        Button(isDrivePaused ? "Resume" : "Pause", systemImage: isDrivePaused ? "play.fill" : "pause") {
                            Task { await finderController.setAccountSyncPaused(!isDrivePaused, did: account.id) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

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

                        Spacer()

                        if isBusy {
                            ProgressView()
                                .controlSize(.small)
                        }

                        Button("Open in Finder", systemImage: "arrow.up.forward.square") {
                            Task { await finderController.openInFinder(domainID: domainID) }
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .help("Open in Finder")
                    }
                    .padding(.top, 2)
                }
            } else if isMounted {
                HStack {
                    Button("Open in Finder", systemImage: "folder") {
                        Task { await finderController.openInFinder(domainID: domainID) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Spacer()
                    if isBusy {
                        ProgressView().controlSize(.small)
                    }
                }
            }
        }
        .padding(14)
    }

    private var enablementSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Enable ATProtoDrive in System Settings", systemImage: "exclamationmark.triangle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.orange)
            Text("Turn on ATProtoDrive under System Settings → General → Login Items & Extensions → File Providers.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Button("Open Extensions Settings…") {
                    finderController.openExtensionsSettings()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                Button("Refresh Status") {
                    Task { await finderController.refresh() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(14)
    }

    private var attentionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if effectiveState == .vaultLocked {
                HStack(spacing: 6) {
                    Image(systemName: "lock.shield.fill")
                        .foregroundStyle(.orange)
                    Text("Unlock required")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.orange)
                }
                Text("Enter your 40-character Labyrinth recovery code to resume Finder sync.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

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
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            } else if effectiveState == .conflict {
                HStack(spacing: 8) {
                    Label("Conflicting changes need review", systemImage: "exclamationmark.icloud")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("Resolve Changes…") {
                        dismissPopover()
                        model.dialog = .offline
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
        }
        .padding(14)
    }

    private var transferQueueSection: some View {
        let items = status?.transferItems ?? []
        return Group {
            if !items.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(items) { item in
                            transferItemRow(item)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
                .frame(maxHeight: 164)
            } else {
                HStack(spacing: 6) {
                    Image(systemName: effectiveState.systemImage)
                        .font(.caption)
                        .foregroundStyle(statusColor(for: effectiveState))
                    Text(effectiveState.displayLabel)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(statusColor(for: effectiveState))
                    Spacer()
                    if let synced = status?.lastSyncedAt {
                        Text(synced, format: .relative(presentation: .named))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    private func transferItemRow(_ item: DriveDomainTransferItem) -> some View {
        let isSynced = item.state == .synced
        return HStack(spacing: 8) {
            Text(item.filename)
                .font(.caption)
                .foregroundStyle(isSynced ? .secondary : .primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(item.errorMessage ?? item.relativePath)

            Spacer(minLength: 6)

            switch item.state {
            case .synced:
                Text("Synced")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.green)
            case .conflict:
                Text("Conflict")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.orange)
            case .failed:
                Text("Failed")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.red)
            case .pending, .transferring:
                Text(ByteCountFormatter.string(fromByteCount: item.byteSize, countStyle: .file))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            Button {
                Task { await finderController.revealItemInFinder(domainID: domainID, itemID: item.itemID) }
            } label: {
                Image(systemName: "folder")
                    .font(.caption2)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help("Reveal in Finder")
        }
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
        case .upToDate: .green
        case .syncing, .pendingUpload: .accentColor
        case .offline, .limited, .paused: .secondary
        case .conflict, .vaultLocked, .authRequired: .orange
        case .error: .red
        }
    }
}
