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
    @State private var showDiagnostics: Bool
    @State private var cachedBytes: Int64?
    @State private var maintenanceNotice: String?
    @State private var copiedPath = false

    init(
        model: DriveBrowser,
        initiallyExpandedDiagnostics: Bool = false,
        onOpenDeepLink: (@MainActor (URL) -> Bool)? = nil,
        dismissPopover: @escaping () -> Void
    ) {
        self.model = model
        self.onOpenDeepLink = onOpenDeepLink
        self.dismissPopover = dismissPopover
        _showDiagnostics = State(initialValue: initiallyExpandedDiagnostics)
    }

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

    private var localStoragePath: String? {
        guard let url = finderController.domainRootURLs[domainID] else { return nil }
        return (url.path as NSString).abbreviatingWithTildeInPath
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

                if isMounted {
                    Divider()
                    transferQueueSection

                    Divider()
                    diagnosticsSection
                }
            }
        }
        .frame(width: 372)
        .foregroundStyle(.primary)
        .labelStyle(.titleAndIcon)
        .task {
            await finderController.refresh()
            await refreshCacheFootprint()
        }
        .task(id: finderController.needsApprovalAttention) {
            guard finderController.needsApprovalAttention else { return }
            await finderController.pollForApprovalWhilePending()
        }
        .onDisappear {
            recoveryCode = ""
            unlockError = nil
            maintenanceNotice = nil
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

                if finderController.needsLoginItemsApproval {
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
                                await refreshCacheFootprint()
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
            HStack(spacing: 6) {
                Label("Enable ATProtoDrive in System Settings", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                Spacer()
                if finderController.isPollingForApproval {
                    Text("Checking…")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Text("Turn on ATProtoDrive under System Settings → General → Login Items & Extensions → File Providers. This banner updates automatically once enabled.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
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
        .background(Color.orange.opacity(0.06))
    }

    private var attentionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if effectiveState == .vaultLocked {
                HStack(spacing: 6) {
                    Image(systemName: "lock.shield.fill")
                        .foregroundStyle(.indigo.gradient)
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
                        model.openOfflineConflicts()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            } else if effectiveState == .authRequired, let account = model.account {
                HStack(spacing: 8) {
                    Label("Reconnect account to sync", systemImage: "person.crop.circle.badge.exclamationmark")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("Sign In…") {
                        dismissPopover()
                        let url = DriveDeepLink.reconnectURL(accountDID: account.id)
                        if let onOpenDeepLink, onOpenDeepLink(url) {
                            return
                        }
                        if let appCoordinator,
                           appCoordinator.handleInProcessURL(url, openSettings: openSettings, openWindow: openWindow) {
                            return
                        }
                        _ = finderController.openAppDeepLink(url)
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
                    if effectiveState == .limited, let resumes = status?.resumesAt, resumes > Date() {
                        Text("Resumes \(resumes, format: .relative(presentation: .named))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    } else if let synced = status?.lastSyncedAt {
                        Text(synced, format: .relative(presentation: .named))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    private var diagnosticsSection: some View {
        DisclosureGroup(isExpanded: $showDiagnostics) {
            VStack(alignment: .leading, spacing: 9) {
                if let path = localStoragePath {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Finder Location")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        HStack(spacing: 6) {
                            Text(path)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                                .help(path)
                            Spacer(minLength: 4)
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(
                                    finderController.domainRootURLs[domainID]?.path ?? path,
                                    forType: .string
                                )
                                copiedPath = true
                                Task {
                                    try? await Task.sleep(for: .seconds(1.5))
                                    copiedPath = false
                                }
                            } label: {
                                Image(systemName: copiedPath ? "checkmark" : "doc.on.doc")
                                    .font(.caption2)
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(copiedPath ? .green : .secondary)
                            .help("Copy CloudStorage path")
                            .accessibilityLabel(copiedPath ? "Copied CloudStorage path" : "Copy CloudStorage path")
                        }
                    }
                }

                if model.account != nil {
                    HStack {
                        Text("Local Cache")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(
                            cachedBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
                                ?? "Calculating…"
                        )
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    }
                }

                HStack {
                    Text("Extension & Helper")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(extensionAndHelperSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                if let rev = status?.remoteRevision {
                    HStack {
                        Text("Revision")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("Remote r\(rev)\(status?.localGeneration.map { " · Local g\($0)" } ?? "")")
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 6) {
                    Button("Re-index Finder", systemImage: "arrow.clockwise") {
                        performReindex()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isBusy)

                    if model.account != nil {
                        Button("Evict Copies", systemImage: "icloud.and.arrow.down") {
                            performEvictCopies()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isBusy)
                        .help("Remove locally cached copies of unpinned synced cloud files while keeping pinned files and unsynced edits")
                    }
                }

                if !finderController.staleDomainIDs.isEmpty {
                    let count = finderController.staleDomainIDs.count
                    HStack(spacing: 6) {
                        Text("\(count) stale Finder \(count == 1 ? "domain" : "domains") detected")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("Clean Up") {
                            performStaleCleanup()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .disabled(isBusy)
                    }
                }

                if let maintenanceNotice, !maintenanceNotice.isEmpty {
                    Text(maintenanceNotice)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .padding(.top, 8)
        } label: {
            Text("Storage & Diagnostics")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var extensionAndHelperSummary: String {
        let extState = needsSystemEnablement ? "Needs approval" : (isMounted ? "Active" : "Unmounted")
        guard model.account != nil else { return extState }
        let helperState: String
        switch finderController.agentStatus {
        case .enabled: helperState = "Helper on"
        case .requiresApproval: helperState = "Helper approval needed"
        default: helperState = finderController.config.backgroundSyncEnabled ? "Helper unregistered" : "Helper off"
        }
        return "\(extState) · \(helperState)"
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
            .accessibilityLabel("Reveal \(item.filename) in Finder")
        }
    }

    private func refreshCacheFootprint() async {
        if let teamURI = model.teamDrive?.spaceURI {
            cachedBytes = await finderController.cachedFootprintBytes(forTeamSpaceURI: teamURI)
        } else if let accountID = model.account?.id {
            cachedBytes = await finderController.cachedFootprintBytes(forAccountID: accountID)
        } else {
            cachedBytes = nil
        }
    }

    private func performReindex() {
        working = true
        maintenanceNotice = nil
        Task {
            defer { working = false }
            await finderController.reindexDomain(domainID: domainID)
            maintenanceNotice = "Signaled Finder to re-index this drive."
        }
    }

    private func performEvictCopies() {
        working = true
        maintenanceNotice = nil
        Task {
            defer { working = false }
            let result: DriveEvictionResult
            if let teamURI = model.teamDrive?.spaceURI {
                result = await finderController.evictDownloadedCopies(teamSpaceURI: teamURI)
            } else if let accountID = model.account?.id {
                result = await finderController.evictDownloadedCopies(accountID: accountID)
            } else {
                return
            }
            await refreshCacheFootprint()
            if result.evictedItemCount == 0 && result.skippedPendingCount == 0 && result.skippedPinnedCount == 0 {
                maintenanceNotice = "No downloaded cloud copies needed eviction."
            } else {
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
                maintenanceNotice = parts.joined(separator: " · ")
            }
        }
    }

    private func performStaleCleanup() {
        working = true
        maintenanceNotice = nil
        Task {
            defer { working = false }
            let removed = await finderController.cleanupStaleDomains()
            maintenanceNotice = removed > 0
                ? "Removed \(removed) stale Finder \(removed == 1 ? "domain" : "domains")."
                : "No stale Finder domains found."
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
            await refreshCacheFootprint()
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
