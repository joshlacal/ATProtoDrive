//
//  ServerAndAccountView.swift
//  ATProtoDrive
//

import AppKit
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

public struct ServerAndAccountView: View {
    public let accountDID: String
    public let refreshToken: Int
    public let onReconnect: @MainActor (String) async throws -> Void
    public let onRemoveAccount: @MainActor (String) async throws -> Void

    @Environment(AccountStore.self) private var accountStore
    @Environment(DriveFinderController.self) private var finderController: DriveFinderController?
    @Environment(TransferQueue.self) private var transferQueue: TransferQueue?
    @Environment(DriveLibrary.self) private var driveLibrary: DriveLibrary?
    @State private var statusModel: AccountStatusModel
    @State private var isReconnecting = false
    @State private var isRemoving = false
    @State private var showingRemoveConfirmation = false
    @State private var actionFeedbackMessage: String?
    @State private var actionErrorMessage: String?
    @State private var copiedDID = false
    @State private var isExportingBundle = false

    /// Strictly closed list of actions exposed by this surface (verified by tests).
    nonisolated public static var exposedControlActions: [AccountControlAction] {
        AccountControlCatalog.actions.map(\.action)
    }

    nonisolated public static func removeConfirmationMessage(for handleOrDID: String) -> String {
        let formatted = (handleOrDID.hasPrefix("did:") || handleOrDID.hasPrefix("@") || handleOrDID.isEmpty)
            ? (handleOrDID.isEmpty ? "this account" : handleOrDID)
            : "@\(handleOrDID)"
        return "This removes local credentials, cached data, Space credentials, and saved sources for \(formatted) from this Mac. Your remote account, server records, blobs, Spaces, memberships, and local backups are not affected. Any offline copy of My Drive, including unsynced edits, stays on this Mac. Reconnect this account to open it. Your provider may retain other sessions."
    }

    public init(
        accountDID: String,
        refreshToken: Int = 0,
        statusModel: AccountStatusModel? = nil,
        onReconnect: @escaping @MainActor (String) async throws -> Void,
        onRemoveAccount: @escaping @MainActor (String) async throws -> Void
    ) {
        self.accountDID = accountDID
        self.refreshToken = refreshToken
        self._statusModel = State(initialValue: statusModel ?? AccountStatusModel())
        self.onReconnect = onReconnect
        self.onRemoveAccount = onRemoveAccount
    }

    private var activeOAuthAttemptForAccount: (startedAt: Date, authorizationURL: URL)? {
        if case .awaitingCallback(let targetDID, let startedAt, let authorizationURL, _) = accountStore.oauthAttemptState,
           targetDID == accountDID {
            return (startedAt, authorizationURL)
        }
        return nil
    }

    private var isAwaitingOAuth: Bool {
        isReconnecting || accountStore.isAwaitingOAuth(for: accountDID)
    }

    public var body: some View {
        Group {
            if let account = accountStore.account(for: accountDID) {
                let snapshot = statusModel.snapshot(for: account.id)
                let isLoading = statusModel.isLoading(for: account.id)
                let isProbingAny = statusModel.isProbingAny(for: account.id)

                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        identitySection(account: account, snapshot: snapshot, isLoading: isLoading)
                        didDocumentSection(
                            account: account,
                            snapshot: snapshot,
                            isLoading: isLoading,
                            isProbingAny: isProbingAny
                        )
                        oauthAndScopesSection(account: account, snapshot: snapshot)
                        finderAndSyncSection(account: account)
                        accountControlsSection(account: account)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 18)
                    .frame(maxWidth: 920, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .center)
                }
                .background(Color(NSColor.windowBackgroundColor))
                .navigationTitle("Server & Account")
                .task(id: "\(account.id)-\(refreshToken)") {
                    await statusModel.load(account: account)
                    await finderController?.refresh()
                }
                .confirmationDialog(
                    "Remove from ATProtoDrive",
                    isPresented: $showingRemoveConfirmation
                ) {
                    Button("Remove from ATProtoDrive", role: .destructive) {
                        performRemove(did: account.id, handle: account.handle, authMode: account.authMode)
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text(Self.removeConfirmationMessage(
                        for: account.handle.isEmpty ? account.id : account.handle
                    ))
                }
            } else if let reconnectAccount = accountStore.reconnectRequiredAccount(for: accountDID) {
                reconnectRequiredView(account: reconnectAccount)
                    .confirmationDialog(
                        "Remove from ATProtoDrive",
                        isPresented: $showingRemoveConfirmation
                    ) {
                        Button("Remove from ATProtoDrive", role: .destructive) {
                            performRemove(
                                did: reconnectAccount.id,
                                handle: reconnectAccount.handle,
                                authMode: reconnectAccount.authMode
                            )
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text(Self.removeConfirmationMessage(
                            for: reconnectAccount.handle.isEmpty ? reconnectAccount.id : reconnectAccount.handle
                        ))
                    }
            } else {
                ContentUnavailableView(
                    "Account Disconnected",
                    systemImage: "person.crop.circle.badge.exclamationmark",
                    description: Text("This account is no longer connected to ATProtoDrive.")
                )
                .navigationTitle("Server & Account")
            }
        }
        .onChange(of: accountStore.oauthAttemptState) { _, newState in
            switch newState {
            case .awaitingCallback(let targetDID, _, _, _) where targetDID == accountDID:
                actionErrorMessage = nil
                actionFeedbackMessage = nil
            case .succeeded(let succeededDID) where succeededDID == accountDID:
                isReconnecting = false
                actionErrorMessage = nil
                if let updatedAccount = accountStore.account(for: accountDID) {
                    let displayName = formattedHandle(updatedAccount.handle.isEmpty ? updatedAccount.id : updatedAccount.handle)
                    actionFeedbackMessage = "Reconnected \(displayName)."
                    Task {
                        await statusModel.load(account: updatedAccount)
                    }
                }
            case .failed(let targetDID, let message) where targetDID == accountDID:
                isReconnecting = false
                actionFeedbackMessage = nil
                actionErrorMessage = message
                if let currentAccount = accountStore.account(for: accountDID) {
                    Task {
                        await statusModel.load(account: currentAccount)
                    }
                }
            default:
                break
            }
        }
    }

    // MARK: - Identity & Connection Verification

    @ViewBuilder
    private func identitySection(
        account: AccountStore.Account,
        snapshot: AccountDiagnosticsSnapshot?,
        isLoading: Bool
    ) -> some View {
        let status: AccountConnectionStatus = isAwaitingOAuth
            ? .reconnecting
            : (snapshot?.status ?? .connected)

        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                Text("Identity & Exact-DID Verification")
                    .font(.headline)

                Spacer()

                if let checkedAt = snapshot?.checkedAt {
                    Text("Verified \(checkedAt.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                } else if isLoading {
                    Text("Checking DID document…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Button {
                    Task {
                        actionErrorMessage = nil
                        actionFeedbackMessage = nil
                        await statusModel.load(account: account)
                        await finderController?.refresh()
                    }
                } label: {
                    if isLoading {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .foregroundStyle(Color.accentColor)
                .disabled(isLoading || isAwaitingOAuth || isRemoving)

                Button {
                    exportSupportBundle(account: account, snapshot: snapshot)
                } label: {
                    if isExportingBundle {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Label("Export Support Bundle…", systemImage: "square.and.arrow.up")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isExportingBundle || isAwaitingOAuth || isRemoving)
                .help("Save a redacted diagnostics archive without tokens, recovery codes, or file names")
            }
            .padding(.bottom, 8)

            Divider()

            keyValueRow(label: "Account") {
                HStack(spacing: 10) {
                    Text(formattedHandle(account.handle.isEmpty ? account.id : account.handle))
                        .font(.body.weight(.medium))
                    Label(status.displayTitle, systemImage: status.symbolName)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(statusColor(status))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(statusColor(status).opacity(0.14), in: Capsule())
                }
            }

            Divider()

            keyValueRow(label: "Exact Account DID") {
                HStack(spacing: 6) {
                    Text(account.id)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Button {
                        copyToClipboard(account.id)
                        copiedDID = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.5))
                            copiedDID = false
                        }
                    } label: {
                        Image(systemName: copiedDID ? "checkmark" : "doc.on.doc")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Copy DID")
                }
            }

            Divider()

            keyValueRow(label: "Session Handle") {
                Text(account.handle.isEmpty ? "Unavailable" : account.handle)
                    .textSelection(.enabled)
            }

            if let snapshot {
                Divider()

                keyValueRow(label: "DID Document Handle") {
                    Text(snapshot.declaredHandle ?? "Not declared in alsoKnownAs")
                        .foregroundStyle(snapshot.declaredHandle == nil ? .secondary : .primary)
                        .textSelection(.enabled)
                }

                Divider()

                keyValueRow(label: "Identity Verification") {
                    if snapshot.status == .connected && snapshot.did == account.id {
                        Text("Exact DID verified")
                            .font(.body.weight(.medium))
                            .foregroundStyle(.green)
                    } else if snapshot.status == .connectedNoSpaces && snapshot.did == account.id {
                        Text("Exact DID verified (No Spaces)")
                            .font(.body.weight(.medium))
                            .foregroundStyle(.orange)
                    } else if snapshot.status == .reconnecting {
                        Text("Reconnecting…")
                            .font(.body.weight(.medium))
                            .foregroundStyle(Color.accentColor)
                    } else {
                        Text("Needs attention")
                            .font(.body.weight(.medium))
                            .foregroundStyle(.orange)
                    }
                }

                if let note = snapshot.diagnosticNote, !note.isEmpty {
                    Divider()
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: snapshot.status == .needsAttention ? "exclamationmark.triangle" : "info.circle")
                            .font(.caption)
                            .foregroundStyle(snapshot.status == .needsAttention ? Color.orange : Color.secondary)
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(snapshot.status == .needsAttention ? Color.orange : Color.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
                    .padding(.vertical, 6)
                }
            }

            Divider()
        }
    }

    // MARK: - PDS & DID Document Live Probes

    @ViewBuilder
    private func didDocumentSection(
        account: AccountStore.Account,
        snapshot: AccountDiagnosticsSnapshot?,
        isLoading: Bool,
        isProbingAny: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                Text("PDS & DID Document Probes")
                    .font(.headline)

                Spacer()

                Button("Probe All") {
                    Task {
                        await statusModel.probeAll(for: account)
                    }
                }
                .buttonStyle(.borderless)
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.accentColor)
                .disabled(isProbingAny || isLoading)
            }
            .padding(.bottom, 8)

            Divider()

            keyValueRow(label: "PDS Endpoint") {
                if let pdsURL = snapshot?.resolvedPDSURL {
                    Text(pdsURL.absoluteString)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                } else if isLoading {
                    Text("Resolving…")
                        .foregroundStyle(.secondary)
                } else {
                    Text("Unavailable")
                        .foregroundStyle(.orange)
                }
            }

            Divider()

            keyValueRow(label: "Space Protocol Profile") {
                HStack(spacing: 8) {
                    Text(AccountDiagnosticsSnapshot.currentSpaceProtocolDisplayName)
                    Text(snapshot?.spaceProtocolProfile ?? AccountDiagnosticsSnapshot.currentSpaceProtocolProfile)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            ForEach(AccountDiagnosticProbeTarget.allCases) { target in
                diagnosticProbeRow(
                    account: account,
                    target: target,
                    snapshot: snapshot,
                    isLoading: isLoading
                )
                Divider()
            }

            Text("Permissioned Spaces are access-controlled repositories evaluated against your DID document and OAuth session.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.top, 8)
        }
    }

    // MARK: - Unified OAuth Scope Diff & Targeted Re-Consent

    @ViewBuilder
    private func oauthAndScopesSection(
        account: AccountStore.Account,
        snapshot: AccountDiagnosticsSnapshot?
    ) -> some View {
        let requestedScopes = snapshot?.requestedScopes ?? AccountStatusModel.parseScopes(from: AccountStore.scope)
        let grantedScopes = snapshot?.grantedScopes ?? []
        let scopeDiff = AccountStatusModel.diffScopes(requested: requestedScopes, granted: grantedScopes)

        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                Text("OAuth Session & Scope Diff")
                    .font(.headline)

                Spacer()

                Text("\(scopeDiff.matchedCount) matched · \(scopeDiff.missingCount) missing\(scopeDiff.extraCount > 0 ? " · \(scopeDiff.extraCount) extra" : "")")
                    .font(.caption)
                    .foregroundStyle(scopeDiff.hasMissingGrants ? Color.orange : Color.secondary)
                    .monospacedDigit()

                if scopeDiff.hasMissingGrants {
                    Button {
                        performReconnect(account: account)
                    } label: {
                        if isAwaitingOAuth {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Text("Re-Consent")
                                .font(.caption.weight(.semibold))
                        }
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(Color.accentColor)
                    .disabled(isAwaitingOAuth || isRemoving)
                    .help("Re-authorize missing OAuth scopes for this account")
                }
            }
            .padding(.bottom, 8)

            Divider()

            keyValueRow(label: "OAuth Mode") {
                VStack(alignment: .leading, spacing: 2) {
                    Text(account.authMode == .cab ? "CAB Confidential" : "Public OAuth")
                        .font(.body.weight(.medium))
                    Text(
                        account.authMode == .cab
                            ? "Client Assertion Backend (confidential OAuth client)"
                            : "Native public OAuth client (PAR + PKCE + DPoP)"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            Divider()

            if !scopeDiff.grantedScopesReported {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Granted scopes were not reported by this OAuth mode. Requested scopes below are marked missing until verified via Re-Consent.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
                .padding(.vertical, 6)

                Divider()
            }

            // Column headers for unified scope diff table
            HStack(spacing: 12) {
                Text("Scope")
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("Requested")
                    .frame(width: 72, alignment: .center)
                Text("Granted")
                    .frame(width: 72, alignment: .center)
                Text("Status")
                    .frame(width: 110, alignment: .trailing)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.vertical, 8)

            Divider()

            ForEach(scopeDiff.entries) { entry in
                scopeDiffRow(entry: entry, account: account)
                Divider()
            }
        }
    }

    // MARK: - Finder & Background Sync Health

    private struct RecentTransferFailureRow: Identifiable {
        let id: String
        let sourceLabel: String
        let kindLabel: String
        let timestamp: Date
        let byteSize: Int64
        let sanitizedError: String
    }

    @ViewBuilder
    private func finderAndSyncSection(account: AccountStore.Account) -> some View {
        let isMounted = finderController?.isMounted(for: account.id) ?? false
        let isUserEnabled = finderController?.isUserEnabled(for: account.id) ?? false
        let domainStatus = finderController?.status(for: account.id)
        let agentStatus = finderController?.agentStatus ?? .notRegistered
        let recentFailures = recentFailedTransfers(accountDID: account.id, domainStatus: domainStatus)

        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                Text("Finder & Background Sync")
                    .font(.headline)

                Spacer()

                if let domainStatus {
                    Text(domainStatus.state.displayLabel)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(syncStateColor(domainStatus.state))
                }
            }
            .padding(.bottom, 8)

            Divider()

            keyValueRow(label: "Finder File Provider") {
                HStack(spacing: 8) {
                    if !isMounted {
                        Text("Not mounted in Finder")
                            .foregroundStyle(.secondary)
                    } else if isUserEnabled {
                        Text("Mounted · Enabled in Finder")
                            .font(.body.weight(.medium))
                            .foregroundStyle(.green)
                    } else {
                        Text("Mounted · Disabled in Finder")
                            .font(.body.weight(.medium))
                            .foregroundStyle(.orange)
                    }
                    if let domainStatus, domainStatus.pendingChangesCount > 0 {
                        Text("· \(domainStatus.pendingChangesCount) pending")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }

            Divider()

            keyValueRow(label: "ATProtoDriveSyncAgent") {
                HStack(spacing: 10) {
                    Text(RedactedSupportBundle.syncAgentStatusLabel(agentStatus))
                        .font(.body.weight(.medium))
                        .foregroundStyle(agentStatusColor(agentStatus))
                    if agentStatus == .requiresApproval {
                        Button("Open Login Items") {
                            SMAppService.openSystemSettingsLoginItems()
                        }
                        .buttonStyle(.borderless)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                    }
                }
            }

            if let domainStatus {
                if let lastSyncedAt = domainStatus.lastSyncedAt {
                    Divider()
                    keyValueRow(label: "Last Synced") {
                        Text(lastSyncedAt.formatted(date: .abbreviated, time: .shortened))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                if let lastError = SupportBundleRedactor.redact(domainStatus.lastError), !lastError.isEmpty {
                    Divider()
                    keyValueRow(label: "Last Sync Error") {
                        Text(lastError)
                            .font(.callout)
                            .foregroundStyle(.orange)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            Divider()

            keyValueRow(label: "Recent Transfer Failures") {
                if recentFailures.isEmpty {
                    Text("None")
                        .foregroundStyle(.secondary)
                } else {
                    Text("\(recentFailures.count) recent \(recentFailures.count == 1 ? "failure" : "failures")")
                        .font(.body.weight(.medium))
                        .foregroundStyle(.orange)
                        .monospacedDigit()
                }
            }

            if !recentFailures.isEmpty {
                Divider()
                ForEach(recentFailures) { failure in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(failure.sourceLabel)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.primary)
                                Text("·")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                                Text(failure.kindLabel)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                if failure.byteSize > 0 {
                                    Text("· \(DriveUsage.formatSize(failure.byteSize))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .monospacedDigit()
                                }
                            }
                            Text(failure.sanitizedError)
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .lineLimit(2)
                                .textSelection(.enabled)
                        }
                        Spacer(minLength: 8)
                        Text(failure.timestamp.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    .frame(minHeight: 38)
                    .padding(.vertical, 6)
                    Divider()
                }
            } else {
                Divider()
            }
        }
    }

    private func recentFailedTransfers(
        accountDID: String,
        domainStatus: DriveDomainSyncStatus?
    ) -> [RecentTransferFailureRow] {
        var rows: [RecentTransferFailureRow] = []
        if let domainStatus {
            for item in domainStatus.transferItems where item.state == .failed || item.state == .conflict {
                let message = SupportBundleRedactor.redact(item.errorMessage) ?? item.state.rawValue
                rows.append(RecentTransferFailureRow(
                    id: "finder-\(item.id)",
                    sourceLabel: "Finder Sync",
                    kindLabel: item.direction == .upload ? "Upload" : "Download",
                    timestamp: item.updatedAt,
                    byteSize: item.byteSize,
                    sanitizedError: message
                ))
            }
        }
        if let transferQueue {
            for job in transferQueue.jobs where job.state == .failed {
                if !job.requiredAccountDIDs.isEmpty && !job.requiredAccountDIDs.contains(accountDID) {
                    continue
                }
                let message = SupportBundleRedactor.redact(job.errorMessage) ?? "Transfer failed"
                rows.append(RecentTransferFailureRow(
                    id: "queue-\(job.id.uuidString)",
                    sourceLabel: "Transfer Queue",
                    kindLabel: job.kind.displayLabel,
                    timestamp: job.updatedAt,
                    byteSize: job.totalBytes ?? job.bytesCompleted,
                    sanitizedError: message
                ))
            }
        }
        rows.sort { $0.timestamp > $1.timestamp }
        return Array(rows.prefix(8))
    }

    private func syncStateColor(_ state: DriveSyncHealthState) -> Color {
        switch state {
        case .upToDate: .green
        case .syncing, .pendingUpload: .accentColor
        case .offline, .paused: .secondary
        case .conflict, .vaultLocked, .authRequired, .limited: .orange
        case .error: .red
        }
    }

    private func agentStatusColor(_ status: SMAppService.Status) -> Color {
        switch status {
        case .enabled: .green
        case .requiresApproval: .orange
        case .notRegistered, .notFound: .secondary
        @unknown default: .secondary
        }
    }

    private func exportSupportBundle(
        account: AccountStore.Account,
        snapshot: AccountDiagnosticsSnapshot?
    ) {
        isExportingBundle = true
        actionErrorMessage = nil
        actionFeedbackMessage = nil

        let libraryRoot = driveLibrary?.disk.root ?? DiskDriveStorage.liveRoot()
        let offlineRoot = driveLibrary?.offlineRoot
        let backupsRoot = driveLibrary?.backups.root
        let isMounted = finderController?.isMounted(for: account.id) ?? false
        let isUserEnabled = finderController?.isUserEnabled(for: account.id) ?? false
        let domainStatus = finderController?.status(for: account.id)
        let agentStatus = finderController?.agentStatus ?? .notRegistered
        let backgroundSyncEnabled = finderController?.config.backgroundSyncEnabled ?? false
        let syncPaused = finderController?.isPaused(accountDID: account.id) ?? false
        let jobs = transferQueue?.jobs ?? []

        Task {
            defer { isExportingBundle = false }
            let footprint = await Task.detached(priority: .userInitiated) {
                DriveLocalFootprint.measure(
                    libraryRoot: libraryRoot,
                    offlineRoot: offlineRoot,
                    backupsRoot: backupsRoot
                )
            }.value
            let bundle = RedactedSupportBundle.build(
                accountDID: account.id,
                authMode: account.authMode,
                snapshot: snapshot,
                finderMounted: isMounted,
                finderUserEnabled: isUserEnabled,
                domainStatus: domainStatus,
                syncAgentStatus: agentStatus,
                backgroundSyncEnabled: backgroundSyncEnabled,
                syncPaused: syncPaused,
                localFootprint: footprint,
                transferJobs: jobs
            )
            do {
                if let url = try RedactedSupportBundle.presentExportSavePanel(bundle: bundle) {
                    actionFeedbackMessage = "Saved redacted support bundle to \(url.lastPathComponent)."
                }
            } catch {
                actionErrorMessage = "Couldn’t export support bundle: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Reconnect Required View

    @ViewBuilder
    private func reconnectRequiredView(account: AccountStore.ReconnectRequiredAccount) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .center, spacing: 12) {
                        Text("Identity & Session Recovery")
                            .font(.headline)
                        Spacer()
                        Text(isAwaitingOAuth ? "Reconnecting…" : "Reconnect Required")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(isAwaitingOAuth ? Color.accentColor : Color.orange)
                    }
                    .padding(.bottom, 8)

                    Divider()

                    keyValueRow(label: "Account") {
                        HStack(spacing: 10) {
                            Text(formattedHandle(account.handle.isEmpty ? account.id : account.handle))
                                .font(.body.weight(.medium))
                            Text(isAwaitingOAuth ? "Reconnecting…" : "Reconnect Required")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(isAwaitingOAuth ? Color.accentColor : Color.orange)
                        }
                    }

                    Divider()

                    keyValueRow(label: "Exact Account DID") {
                        HStack(spacing: 6) {
                            Text(account.id)
                                .font(.system(.body, design: .monospaced))
                                .textSelection(.enabled)
                                .lineLimit(1)
                                .truncationMode(.middle)

                            Button {
                                copyToClipboard(account.id)
                                copiedDID = true
                                Task {
                                    try? await Task.sleep(for: .seconds(1.5))
                                    copiedDID = false
                                }
                            } label: {
                                Image(systemName: copiedDID ? "checkmark" : "doc.on.doc")
                                    .font(.caption)
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                            .help("Copy DID")
                        }
                    }

                    Divider()

                    keyValueRow(label: "OAuth Mode") {
                        Text(account.authMode == .cab ? "CAB Confidential" : "Public OAuth")
                            .font(.body.weight(.medium))
                    }

                    Divider()

                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Text(account.reason)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
                    .padding(.vertical, 6)

                    Divider()
                }

                accountControlsSection(
                    onReconnectTapped: {
                        performReconnect(did: account.id, handle: account.handle)
                    }
                )
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 18)
            .frame(maxWidth: 920, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .background(Color(NSColor.windowBackgroundColor))
        .navigationTitle("Server & Account")
    }

    // MARK: - Strictly Two-Action Account Controls

    @ViewBuilder
    private func accountControlsSection(account: AccountStore.Account) -> some View {
        accountControlsSection(onReconnectTapped: {
            performReconnect(account: account)
        })
    }

    @ViewBuilder
    private func accountControlsSection(onReconnectTapped: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Account Controls")
                .font(.headline)
                .padding(.bottom, 8)

            Divider()

            ForEach(AccountControlCatalog.actions) { descriptor in
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(descriptor.title)
                            .font(.body.weight(.medium))
                        Text(descriptor.subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    switch descriptor.action {
                    case .reconnect:
                        Button {
                            onReconnectTapped()
                        } label: {
                            if isAwaitingOAuth {
                                HStack(spacing: 6) {
                                    ProgressView()
                                        .controlSize(.small)
                                    Text("Reconnecting…")
                                }
                            } else {
                                Label(descriptor.title, systemImage: descriptor.systemImage)
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isAwaitingOAuth || isRemoving)

                    case .removeFromApp:
                        Button(role: .destructive) {
                            showingRemoveConfirmation = true
                        } label: {
                            if isRemoving {
                                HStack(spacing: 6) {
                                    ProgressView()
                                        .controlSize(.small)
                                    Text("Removing…")
                                }
                            } else {
                                Label(descriptor.title, systemImage: descriptor.systemImage)
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isAwaitingOAuth || isRemoving)
                    }
                }
                .frame(minHeight: 38)
                .padding(.vertical, 8)

                Divider()
            }

            if let awaiting = activeOAuthAttemptForAccount {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Waiting for OAuth callback…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Reopen Browser") {
                        NSWorkspace.shared.open(awaiting.authorizationURL)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Button("Cancel") {
                        isReconnecting = false
                        accountStore.cancelActiveOAuthAttempt()
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                }
                .padding(.top, 8)
            }

            if let actionFeedbackMessage {
                Label(actionFeedbackMessage, systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
                    .padding(.top, 8)
            }

            if let actionErrorMessage {
                Label(actionErrorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.top, 8)
            }

            Text("ATProtoDrive only manages local sessions on this Mac.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.top, 8)
        }
    }

    // MARK: - Actions

    private func performReconnect(account: AccountStore.Account) {
        statusModel.markReconnecting(for: account)
        performReconnect(did: account.id, handle: account.handle)
    }

    private func performReconnect(did: String, handle: String) {
        isReconnecting = true
        actionErrorMessage = nil
        actionFeedbackMessage = nil

        Task {
            defer { isReconnecting = false }
            do {
                try await onReconnect(did)
                if let updatedAccount = accountStore.account(for: did) {
                    actionFeedbackMessage = "Reconnected \(formattedHandle(updatedAccount.handle.isEmpty ? updatedAccount.id : updatedAccount.handle))."
                    await statusModel.load(account: updatedAccount)
                } else {
                    actionFeedbackMessage = "Reconnected \(formattedHandle(handle.isEmpty ? did : handle))."
                }
            } catch DriveOAuthError.userCancelled {
                actionErrorMessage = "Reconnect was canceled."
                if let currentAccount = accountStore.account(for: did) {
                    await statusModel.load(account: currentAccount)
                }
            } catch {
                actionErrorMessage = "Reconnect failed: \(AccountStore.userFacingErrorMessage(for: error))"
                if let currentAccount = accountStore.account(for: did) {
                    await statusModel.load(account: currentAccount)
                }
            }
        }
    }

    private func performRemove(did: String, handle: String, authMode: AccountStore.AuthModeType) {
        isRemoving = true
        actionErrorMessage = nil
        actionFeedbackMessage = nil

        Task {
            defer { isRemoving = false }
            do {
                try await onRemoveAccount(did)
                statusModel.markDisconnected(
                    did: did,
                    handle: handle,
                    authMode: authMode
                )
            } catch {
                actionErrorMessage = "Couldn’t remove account locally: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Subview Helpers

    @ViewBuilder
    private func keyValueRow<Value: View>(
        label: String,
        @ViewBuilder value: () -> Value
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Text(label)
                .font(.body)
                .foregroundStyle(.secondary)
                .frame(width: 170, alignment: .leading)

            value()

            Spacer(minLength: 0)
        }
        .frame(minHeight: 38)
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func diagnosticProbeRow(
        account: AccountStore.Account,
        target: AccountDiagnosticProbeTarget,
        snapshot: AccountDiagnosticsSnapshot?,
        isLoading: Bool
    ) -> some View {
        let probeResult = statusModel.probeResult(for: account.id, target: target)
        let isProbing = statusModel.isProbing(did: account.id, target: target)
        let isPresent = isTargetPresent(target, in: snapshot)

        let stateText: String = {
            if let probeResult { return probeResult.outcome.statusSummary }
            if isLoading && snapshot == nil { return "Checking…" }
            if isPresent { return "Verified" }
            return target.isRequired ? "Missing" : "Not Published"
        }()

        let stateColor: Color = {
            if let probeResult {
                switch probeResult.outcome {
                case .reachable, .verifiedKey:
                    return .green
                case .missing:
                    return target.isRequired ? .orange : .secondary
                case .unreachable:
                    return .orange
                }
            }
            if isLoading && snapshot == nil { return .secondary }
            if isPresent { return .green }
            return target.isRequired ? .orange : .secondary
        }()

        let detailText: String = {
            if let probeResult { return probeResult.outcome.detail }
            if isLoading && snapshot == nil { return "Checking DID document…" }
            switch target {
            case .pds:
                return snapshot?.resolvedPDSURL?.absoluteString ?? "Missing or invalid #atproto_pds endpoint"
            case .kem:
                return (snapshot?.hasSpaceKEMKey == true)
                    ? "Published and controlled by this DID"
                    : "Not published in DID document"
            case .spaceHost:
                return snapshot?.spaceHostURL?.absoluteString
                    ?? "Not published (November 12, 2026 alpha uses #atproto_pds)"
            }
        }()

        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(target.rawValue)
                        .font(.system(.body, design: .monospaced).weight(.medium))
                        .textSelection(.enabled)
                    Text(target.label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Text(detailText)
                    .font(.caption)
                    .foregroundStyle((!isPresent && target.isRequired && probeResult == nil) ? Color.orange : Color.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }

            Spacer(minLength: 12)

            Text(stateText)
                .font(.caption.weight(.medium))
                .foregroundStyle(stateColor)
                .fixedSize()

            Text(probeResult?.latencyText ?? "—")
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .frame(width: 58, alignment: .trailing)

            Button {
                Task {
                    _ = await statusModel.probe(target: target, for: account)
                }
            } label: {
                if isProbing {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 44)
                } else {
                    Text("Probe")
                        .font(.caption.weight(.medium))
                        .frame(width: 44, alignment: .trailing)
                }
            }
            .buttonStyle(.borderless)
            .foregroundStyle(Color.accentColor)
            .disabled(isProbing)
            .help("Probe \(target.rawValue)")
        }
        .frame(minHeight: 38)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private func scopeDiffRow(
        entry: ScopeDiffEntry,
        account: AccountStore.Account
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.rawScope)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .lineLimit(2)

                Text("\(entry.summary.category) · \(entry.summary.detail)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text(entry.isRequested ? "Yes" : "—")
                .font(.caption)
                .foregroundStyle(entry.isRequested ? .primary : .tertiary)
                .frame(width: 72, alignment: .center)

            Text(entry.isGranted ? "Yes" : "No")
                .font(.caption)
                .foregroundStyle(entry.isGranted ? Color.green : Color.orange)
                .frame(width: 72, alignment: .center)

            HStack(spacing: 8) {
                switch entry.status {
                case .matched:
                    Text("Matched")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.green)
                case .missing:
                    Button("Re-Consent") {
                        performReconnect(account: account)
                    }
                    .buttonStyle(.borderless)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .disabled(isAwaitingOAuth || isRemoving)
                case .extra:
                    Text("Extra")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 110, alignment: .trailing)
        }
        .frame(minHeight: 38)
        .padding(.vertical, 6)
    }

    private func isTargetPresent(
        _ target: AccountDiagnosticProbeTarget,
        in snapshot: AccountDiagnosticsSnapshot?
    ) -> Bool {
        guard let snapshot else { return false }
        switch target {
        case .pds:
            return snapshot.hasValidPDSService
        case .kem:
            return snapshot.hasSpaceKEMKey
        case .spaceHost:
            return snapshot.hasSpaceHostService
        }
    }

    private func statusColor(_ status: AccountConnectionStatus) -> Color {
        switch status {
        case .connected: .green
        case .connectedNoSpaces: .orange
        case .reconnecting: .accentColor
        case .needsAttention: .orange
        case .disconnected: .secondary
        }
    }

    private func formattedHandle(_ raw: String) -> String {
        if raw.hasPrefix("did:") || raw.hasPrefix("@") {
            return raw
        }
        return "@\(raw)"
    }

    private func copyToClipboard(_ value: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(value, forType: .string)
    }
}
