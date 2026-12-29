//
//  ServerAndAccountView.swift
//  ATProtoDrive
//

import AppKit
import SwiftUI

public struct ServerAndAccountView: View {
    public let accountDID: String
    public let refreshToken: Int
    public let onReconnect: @MainActor (String) async throws -> Void
    public let onRemoveAccount: @MainActor (String) async throws -> Void

    @Environment(AccountStore.self) private var accountStore
    @State private var statusModel: AccountStatusModel
    @State private var isReconnecting = false
    @State private var isRemoving = false
    @State private var showingRemoveConfirmation = false
    @State private var actionFeedbackMessage: String?
    @State private var actionErrorMessage: String?
    @State private var copiedField: String?
    @State private var showAdvancedProtocolChecks = false
    @State private var showAdvancedPermissions = false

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

    /// Formats a secret-free plain-text account diagnostics report suitable for copying to support or issue reports.
    nonisolated public static func formatDiagnosticSummary(
        accountDID: String,
        handle: String,
        authMode: AccountStore.AuthModeType,
        snapshot: AccountDiagnosticsSnapshot?
    ) -> String {
        let modeText = authMode == .cab ? "CAB Confidential" : "Public OAuth"
        let requested = snapshot?.requestedScopes ?? AccountStatusModel.parseScopes(from: AccountStore.scope)
        let granted = snapshot?.grantedScopes ?? []
        let diff = AccountStatusModel.diffScopes(requested: requested, granted: granted)
        var lines: [String] = [
            "ATProtoDrive Account Diagnostics",
            "Account DID: \(accountDID)",
            "Handle: \(handle.isEmpty ? "Unavailable" : handle)",
            "OAuth Mode: \(modeText)",
            "Status: \((snapshot?.status ?? .connected).displayTitle)",
            "PDS (#atproto_pds): \(snapshot?.resolvedPDSURL?.absoluteString ?? "Missing")",
            "KEM Key (#atproto_kem): \((snapshot?.hasSpaceKEMKey == true) ? "Published" : "Not Published")",
            "Space Host (#atproto_space_host): \(snapshot?.spaceHostURL?.absoluteString ?? "Not Published")",
            "Spaces Ready: \((snapshot?.supportsSpaces == true) ? "Yes" : "No")",
            "OAuth Scopes: \(diff.matchedCount) matched, \(diff.missingCount) missing, \(diff.extraCount) extra",
        ]
        if let note = snapshot?.diagnosticNote, !note.isEmpty {
            lines.append("Note: \(note)")
        }
        return lines.joined(separator: "\n")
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
                        accountControlsSection(account: account)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 18)
                    .frame(maxWidth: 920, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .center)
                }
                .background(DriveTheme.workspaceCanvas)
                .navigationTitle("Server & Account")
                .task(id: "\(account.id)-\(refreshToken)") {
                    await statusModel.load(account: account)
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
        let diagnosticsCopied = copiedField == "diagnostics"

        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                Text("Account & Identity")
                    .font(.headline)

                Spacer()

                if let checkedAt = snapshot?.checkedAt {
                    Text("Verified \(checkedAt.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                } else if isLoading {
                    Text("Checking account…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Button {
                    let summary = Self.formatDiagnosticSummary(
                        accountDID: account.id,
                        handle: account.handle,
                        authMode: account.authMode,
                        snapshot: snapshot
                    )
                    copyToClipboard(summary, field: "diagnostics")
                } label: {
                    Label(
                        diagnosticsCopied ? "Copied" : "Copy Diagnostics",
                        systemImage: diagnosticsCopied ? "checkmark" : "doc.on.doc"
                    )
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .foregroundStyle(diagnosticsCopied ? DriveTheme.encryptedGreen : .secondary)
                .help("Copy secret-free account diagnostic summary")

                Button {
                    Task {
                        actionErrorMessage = nil
                        actionFeedbackMessage = nil
                        await statusModel.load(account: account)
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

            keyValueRow(label: "Account DID") {
                copyableMonospaceValue(account.id, field: "did", helpText: "Copy Account DID")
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

                keyValueRow(label: "Verification") {
                    if snapshot.status == .connected && snapshot.did == account.id {
                        Text("Verified")
                            .font(.body.weight(.medium))
                            .foregroundStyle(DriveTheme.encryptedGreen)
                    } else if snapshot.status == .connectedNoSpaces && snapshot.did == account.id {
                        Text("Verified (Cloud Drive unavailable)")
                            .font(.body.weight(.medium))
                            .foregroundStyle(DriveTheme.conflictAmber)
                    } else if snapshot.status == .reconnecting {
                        Text("Reconnecting…")
                            .font(.body.weight(.medium))
                            .foregroundStyle(Color.accentColor)
                    } else {
                        Text("Needs attention")
                            .font(.body.weight(.medium))
                            .foregroundStyle(DriveTheme.conflictAmber)
                    }
                }

                if let note = snapshot.diagnosticNote, !note.isEmpty {
                    Divider()
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: snapshot.status == .needsAttention ? "exclamationmark.triangle" : "info.circle")
                            .font(.caption)
                            .foregroundStyle(snapshot.status == .needsAttention ? DriveTheme.conflictAmber : Color.secondary)
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(snapshot.status == .needsAttention ? DriveTheme.conflictAmber : Color.secondary)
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
        let driveSupportText: String = {
            if isLoading && snapshot == nil { return "Checking…" }
            switch snapshot?.status {
            case .connected:
                return "Available"
            case .connectedNoSpaces:
                return "Not enabled on server"
            case .reconnecting:
                return "Reconnecting…"
            case .needsAttention:
                return "Needs attention"
            case .disconnected:
                return "Disconnected"
            case nil:
                return "Checking…"
            }
        }()
        let driveSupportColor: Color = {
            if isLoading && snapshot == nil { return .secondary }
            return statusColor(snapshot?.status ?? .connected)
        }()

        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                Text("Server & Storage Status")
                    .font(.headline)

                Spacer()
            }
            .padding(.bottom, 8)

            Divider()

            keyValueRow(label: "Server") {
                if let pdsURL = snapshot?.resolvedPDSURL {
                    copyableMonospaceValue(pdsURL.absoluteString, field: "pds", helpText: "Copy PDS Endpoint")
                } else if isLoading {
                    Text("Resolving…")
                        .foregroundStyle(.secondary)
                } else {
                    Text("Unavailable")
                        .foregroundStyle(DriveTheme.conflictAmber)
                }
            }

            if let spaceHostURL = snapshot?.spaceHostURL {
                Divider()

                keyValueRow(label: "Space Host Endpoint") {
                    copyableMonospaceValue(spaceHostURL.absoluteString, field: "spaceHost", helpText: "Copy Space Host Endpoint")
                }
            }

            Divider()

            keyValueRow(label: "Cloud Drive Support") {
                Text(driveSupportText)
                    .font(.body.weight(.medium))
                    .foregroundStyle(driveSupportColor)
            }

            Divider()

            DisclosureGroup("Advanced protocol checks", isExpanded: $showAdvancedProtocolChecks) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .center, spacing: 12) {
                        Text("DID Service & Key Probes")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)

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
                    .padding(.vertical, 8)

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
                .padding(.top, 4)
            }
            .font(.subheadline.weight(.medium))
            .padding(.vertical, 10)

            Divider()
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
                Text("Session & Permissions")
                    .font(.headline)

                Spacer()

                Text(
                    scopeDiff.hasMissingGrants
                        ? "\(scopeDiff.missingCount) missing"
                        : "All active"
                )
                .font(.caption.weight(.medium))
                .foregroundStyle(scopeDiff.hasMissingGrants ? DriveTheme.conflictAmber : DriveTheme.encryptedGreen)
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
                    .help("Re-authorize missing permissions for this account")
                }
            }
            .padding(.bottom, 8)

            Divider()

            keyValueRow(label: "Sign-In") {
                VStack(alignment: .leading, spacing: 2) {
                    Text(account.authMode == .cab ? "Confidential Sign-In" : "Standard Sign-In")
                        .font(.body.weight(.medium))
                    Text(
                        account.authMode == .cab
                            ? "Signed in through a confidential client session"
                            : "Signed in directly from this Mac"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            Divider()

            DisclosureGroup("Advanced permission details", isExpanded: $showAdvancedPermissions) {
                VStack(alignment: .leading, spacing: 0) {
                    if !scopeDiff.grantedScopesReported {
                        HStack(spacing: 8) {
                            Image(systemName: "info.circle")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("Granted scopes were not reported by this sign-in session. Requested scopes below are marked missing until verified via Re-Consent.")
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
                .padding(.top, 4)
            }
            .font(.subheadline.weight(.medium))
            .padding(.vertical, 10)

            Divider()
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
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(isAwaitingOAuth ? DriveTheme.systemAccent : DriveTheme.conflictAmber)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                (isAwaitingOAuth ? DriveTheme.systemAccent : DriveTheme.conflictAmber).opacity(0.14),
                                in: Capsule()
                            )
                    }
                    .padding(.bottom, 8)

                    Divider()

                    keyValueRow(label: "Account") {
                        HStack(spacing: 10) {
                            Text(formattedHandle(account.handle.isEmpty ? account.id : account.handle))
                                .font(.body.weight(.medium))
                            Text(isAwaitingOAuth ? "Reconnecting…" : "Reconnect Required")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(isAwaitingOAuth ? Color.accentColor : DriveTheme.conflictAmber)
                        }
                    }

                    Divider()

                    keyValueRow(label: "Account DID") {
                        copyableMonospaceValue(account.id, field: "reconnect-did", helpText: "Copy Account DID")
                    }

                    Divider()

                    keyValueRow(label: "Sign-In") {
                        Text(account.authMode == .cab ? "Confidential Sign-In" : "Standard Sign-In")
                            .font(.body.weight(.medium))
                    }

                    Divider()

                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(DriveTheme.conflictAmber)
                        Text(account.reason)
                            .font(.caption)
                            .foregroundStyle(DriveTheme.conflictAmber)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
                    .padding(.vertical, 6)

                    Divider()
                }

                accountControlsSection(
                    emphasizeReconnect: true,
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
        .background(DriveTheme.workspaceCanvas)
        .navigationTitle("Server & Account")
    }

    // MARK: - Strictly Two-Action Account Controls

    @ViewBuilder
    private func accountControlsSection(account: AccountStore.Account) -> some View {
        accountControlsSection(emphasizeReconnect: false, onReconnectTapped: {
            performReconnect(account: account)
        })
    }

    @ViewBuilder
    private func accountControlsSection(
        emphasizeReconnect: Bool,
        onReconnectTapped: @escaping () -> Void
    ) -> some View {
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
                        reconnectControlButton(
                            descriptor: descriptor,
                            prominent: emphasizeReconnect,
                            action: onReconnectTapped
                        )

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
                    .foregroundStyle(DriveTheme.encryptedGreen)
                    .padding(.top, 8)
            }

            if let actionErrorMessage {
                Label(actionErrorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(DriveTheme.destructiveRed)
                    .padding(.top, 8)
            }

            Text("ATProtoDrive only manages local sessions on this Mac.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.top, 8)
        }
    }

    @ViewBuilder
    private func reconnectControlButton(
        descriptor: AccountControlDescriptor,
        prominent: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let label = Group {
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
        if prominent {
            Button(action: action) { label }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isAwaitingOAuth || isRemoving)
        } else {
            Button(action: action) { label }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isAwaitingOAuth || isRemoving)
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
    private func copyableMonospaceValue(_ value: String, field: String, helpText: String) -> some View {
        let isCopied = copiedField == field
        HStack(spacing: 6) {
            Text(value)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)

            Button {
                copyToClipboard(value, field: field)
            } label: {
                Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                    .font(.caption)
                    .foregroundStyle(isCopied ? DriveTheme.encryptedGreen : .secondary)
            }
            .buttonStyle(.borderless)
            .help(isCopied ? "Copied" : helpText)
        }
    }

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
                    return DriveTheme.encryptedGreen
                case .missing:
                    return target.isRequired ? DriveTheme.conflictAmber : .secondary
                case .unreachable:
                    return DriveTheme.conflictAmber
                }
            }
            if isLoading && snapshot == nil { return .secondary }
            if isPresent { return DriveTheme.encryptedGreen }
            return target.isRequired ? DriveTheme.conflictAmber : .secondary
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
                    ?? "Not published in DID document"
            }
        }()

        let hintText = isLoading && snapshot == nil
            ? nil
            : AccountOverviewView.actionableReadinessHint(for: target, isPresent: isPresent, probeResult: probeResult)

        VStack(alignment: .leading, spacing: 5) {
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
                        .foregroundStyle((!isPresent && target.isRequired && probeResult == nil) ? DriveTheme.conflictAmber : Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }

                Spacer(minLength: 12)

                Text(stateText)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(stateColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(stateColor.opacity(0.13), in: Capsule())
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

            if let hintText {
                Text(hintText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control))
            }
        }
        .frame(minHeight: 38)
        .padding(.vertical, 7)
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
                .foregroundStyle(entry.isGranted ? DriveTheme.encryptedGreen : DriveTheme.conflictAmber)
                .frame(width: 72, alignment: .center)

            HStack(spacing: 8) {
                switch entry.status {
                case .matched:
                    Text("Matched")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(DriveTheme.encryptedGreen)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(DriveTheme.encryptedGreen.opacity(0.13), in: Capsule())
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
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(DriveTheme.subtleSurfaceFill, in: Capsule())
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
        case .connected: DriveTheme.encryptedGreen
        case .connectedNoSpaces: DriveTheme.conflictAmber
        case .reconnecting: DriveTheme.systemAccent
        case .needsAttention: DriveTheme.conflictAmber
        case .disconnected: .secondary
        }
    }

    private func formattedHandle(_ raw: String) -> String {
        if raw.hasPrefix("did:") || raw.hasPrefix("@") {
            return raw
        }
        return "@\(raw)"
    }

    private func copyToClipboard(_ value: String, field: String) {
        guard PasteboardHelper.copyString(value) else { return }
        copiedField = field
        Task {
            try? await Task.sleep(for: .seconds(1.8))
            if copiedField == field {
                copiedField = nil
            }
        }
    }
}
