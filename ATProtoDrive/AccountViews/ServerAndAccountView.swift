//
//  ServerAndAccountView.swift
//  ATProtoDrive
//

import AppKit
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Redacted Diagnostics Support Bundle

enum SupportBundleRedactor {
    nonisolated private static let compiledPatterns: [(NSRegularExpression, String)] = {
        let patterns: [(String, String)] = [
            (#"https?://[^\s]+"#, "[redacted-url]"),
            (#"file://[^\s]+"#, "[redacted-path]"),
            (#"(?i)\b(bearer|dpop)\s+[A-Za-z0-9._~+/=-]+"#, "$1 [redacted]"),
            (#"(?i)\b(token|access_token|refresh_token|authorization|secret|password|key|code)\s*[:=]\s*[^\s,&;]+"#, "$1=[redacted]"),
            (#"\beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\b"#, "[redacted-jwt]"),
            (#"\b[A-Z2-7]{5}(?:-[A-Z2-7]{5}){7}\b"#, "[redacted-recovery-code]"),
            (#"\b[A-Z2-7]{4}(?:[ -][A-Z2-7]{4}){9}\b"#, "[redacted-recovery-code]"),
            (#"(?:/Users/|/Volumes/|/private/var/|~/)[A-Za-z0-9._/\-]+"#, "[redacted-path]"),
            (#"\"[^\"]*\.[A-Za-z0-9]{1,12}\""#, "\"[redacted-file]\""),
            (#"“[^”]*\.[A-Za-z0-9]{1,12}”"#, "“[redacted-file]”"),
        ]
        return patterns.compactMap { pattern, replacement in
            guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
            return (regex, replacement)
        }
    }()

    /// Strict text redactor for support bundle diagnostic strings.
    /// Removes URLs, query parameters, OAuth/Bearer tokens, JWTs, 40-character
    /// Labyrinth recovery codes (dash- or space-separated), local filesystem paths,
    /// and quoted user filenames.
    nonisolated static func redact(_ raw: String?, maxLength: Int = 200) -> String? {
        guard let raw else { return nil }
        var text = raw
            .components(separatedBy: .controlCharacters)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        for (regex, replacement) in compiledPatterns {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            text = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: replacement)
        }

        let collapsed = text
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return nil }
        if collapsed.count <= maxLength {
            return collapsed
        }
        return String(collapsed.prefix(max(1, maxLength - 1))) + "…"
    }

    /// Returns only scheme + host (+ optional port) for a URL, dropping path, query, and userinfo.
    nonisolated static func sanitizedOrigin(for url: URL?) -> String? {
        guard let url, let scheme = url.scheme, let host = url.host, !host.isEmpty else {
            return nil
        }
        if let port = url.port {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }
}

/// Strictly allowlist-encoded diagnostics archive for user-initiated export.
/// Never includes OAuth tokens, Keychain items, Labyrinth recovery codes,
/// plaintext file contents, or user file and folder names.
struct RedactedSupportBundle: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    struct AccountSummary: Codable, Equatable, Sendable {
        let did: String
        let authMode: String?
        let connectionStatus: String
        let pdsOrigin: String?
        let hasValidPDSService: Bool
        let hasSpaceKEMKey: Bool
        let hasSpaceHostService: Bool
        let spaceProtocolProfile: String?
        let requestedScopeCount: Int
        let grantedScopeCount: Int
        let missingScopeCount: Int
        let checkedAt: Date?
        let sanitizedDiagnosticNote: String?
    }

    struct FinderSummary: Codable, Equatable, Sendable {
        let isMounted: Bool
        let isUserEnabled: Bool
        let domainSyncState: String?
        let pendingChangesCount: Int
        let lastCheckedAt: Date?
        let lastSyncedAt: Date?
        let sanitizedLastError: String?
        let syncAgentStatus: String
        let backgroundSyncEnabled: Bool
        let syncPaused: Bool
    }

    struct FootprintSummary: Codable, Equatable, Sendable {
        let objectsCacheBytes: Int64
        let offlineReplicaBytes: Int64
        let encryptedBackupsBytes: Int64
        let totalBytes: Int64
    }

    struct TransferErrorSummary: Codable, Equatable, Sendable {
        let source: String
        let kind: String
        let state: String
        let byteSize: Int64
        let timestamp: Date
        let sanitizedError: String
    }

    let schemaVersion: Int
    let generatedAt: Date
    let appVersion: String
    let appBuild: String
    let macOSVersion: String
    let account: AccountSummary?
    let finder: FinderSummary
    let localFootprint: FootprintSummary
    let recentTransferErrors: [TransferErrorSummary]

    nonisolated static func syncAgentStatusLabel(_ status: SMAppService.Status) -> String {
        switch status {
        case .enabled:
            return "Enabled"
        case .requiresApproval:
            return "Requires Approval in System Settings"
        case .notRegistered:
            return "Not Registered"
        case .notFound:
            return "Not Found"
        @unknown default:
            return "Unknown"
        }
    }

    nonisolated static func build(
        generatedAt: Date = Date(),
        appVersion: String = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "Unknown",
        appBuild: String = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "Unknown",
        macOSVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        accountDID: String?,
        authMode: AccountStore.AuthModeType?,
        snapshot: AccountDiagnosticsSnapshot?,
        finderMounted: Bool,
        finderUserEnabled: Bool,
        domainStatus: DriveDomainSyncStatus?,
        syncAgentStatus: SMAppService.Status,
        backgroundSyncEnabled: Bool,
        syncPaused: Bool,
        localFootprint: DriveLocalFootprint,
        transferJobs: [TransferJobRecord]
    ) -> RedactedSupportBundle {
        let accountSummary: AccountSummary?
        if let did = snapshot?.did ?? accountDID {
            let requested = snapshot?.requestedScopes ?? AccountStatusModel.parseScopes(from: AccountStore.scope)
            let granted = snapshot?.grantedScopes ?? []
            let diff = AccountStatusModel.diffScopes(requested: requested, granted: granted)
            accountSummary = AccountSummary(
                did: did,
                authMode: (snapshot?.authMode ?? authMode)?.rawValue,
                connectionStatus: (snapshot?.status ?? .connected).rawValue,
                pdsOrigin: SupportBundleRedactor.sanitizedOrigin(for: snapshot?.resolvedPDSURL),
                hasValidPDSService: snapshot?.hasValidPDSService ?? false,
                hasSpaceKEMKey: snapshot?.hasSpaceKEMKey ?? false,
                hasSpaceHostService: snapshot?.hasSpaceHostService ?? false,
                spaceProtocolProfile: snapshot?.spaceProtocolProfile,
                requestedScopeCount: requested.count,
                grantedScopeCount: granted.count,
                missingScopeCount: diff.missingCount,
                checkedAt: snapshot?.checkedAt,
                sanitizedDiagnosticNote: SupportBundleRedactor.redact(snapshot?.diagnosticNote)
            )
        } else {
            accountSummary = nil
        }

        let finderSummary = FinderSummary(
            isMounted: finderMounted,
            isUserEnabled: finderUserEnabled,
            domainSyncState: domainStatus?.state.rawValue,
            pendingChangesCount: domainStatus?.pendingChangesCount ?? 0,
            lastCheckedAt: domainStatus?.lastCheckedAt,
            lastSyncedAt: domainStatus?.lastSyncedAt,
            sanitizedLastError: SupportBundleRedactor.redact(domainStatus?.lastError),
            syncAgentStatus: syncAgentStatusLabel(syncAgentStatus),
            backgroundSyncEnabled: backgroundSyncEnabled,
            syncPaused: syncPaused
        )

        let footprintSummary = FootprintSummary(
            objectsCacheBytes: localFootprint.objectsCacheBytes,
            offlineReplicaBytes: localFootprint.offlineReplicaBytes,
            encryptedBackupsBytes: localFootprint.encryptedBackupsBytes,
            totalBytes: localFootprint.totalBytes
        )

        var errors: [TransferErrorSummary] = []

        if let domainStatus {
            for item in domainStatus.transferItems where item.state == .failed || item.state == .conflict {
                let message = SupportBundleRedactor.redact(item.errorMessage) ?? item.state.rawValue
                errors.append(TransferErrorSummary(
                    source: "finder",
                    kind: item.direction.rawValue,
                    state: item.state.rawValue,
                    byteSize: item.byteSize,
                    timestamp: item.updatedAt,
                    sanitizedError: message
                ))
            }
        }

        for job in transferJobs where job.state == .failed {
            if let did = accountDID, !job.requiredAccountDIDs.isEmpty, !job.requiredAccountDIDs.contains(did) {
                continue
            }
            let message = SupportBundleRedactor.redact(job.errorMessage) ?? job.state.rawValue
            errors.append(TransferErrorSummary(
                source: "transferQueue",
                kind: job.kind.rawValue,
                state: job.state.rawValue,
                byteSize: job.totalBytes ?? job.bytesCompleted,
                timestamp: job.updatedAt,
                sanitizedError: message
            ))
        }

        errors.sort { $0.timestamp > $1.timestamp }
        let boundedErrors = Array(errors.prefix(25))

        return RedactedSupportBundle(
            schemaVersion: currentSchemaVersion,
            generatedAt: generatedAt,
            appVersion: appVersion,
            appBuild: appBuild,
            macOSVersion: macOSVersion,
            account: accountSummary,
            finder: finderSummary,
            localFootprint: footprintSummary,
            recentTransferErrors: boundedErrors
        )
    }

    nonisolated func encodedJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    nonisolated func write(to url: URL) throws {
        let data = try encodedJSON()
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    @MainActor
    static func presentExportSavePanel(bundle: RedactedSupportBundle) throws -> URL? {
        let panel = NSSavePanel()
        panel.title = "Export Support Bundle"
        panel.message = "This diagnostics file is redacted and excludes OAuth tokens, Keychain items, recovery codes, and file or folder names."
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        let stamp = ISO8601DateFormatter().string(from: bundle.generatedAt)
            .replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = "ATProtoDrive-Support-Bundle-\(stamp).json"

        guard panel.runModal() == .OK, let url = panel.url else {
            return nil
        }
        try bundle.write(to: url)
        return url
    }
}

public struct ServerAndAccountView: View {
    public let accountDID: String
    public let refreshToken: Int
    public let onRetryRestore: (@MainActor (String) async -> Bool)?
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
    @State private var copiedField: String?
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
        onRetryRestore: (@MainActor (String) async -> Bool)? = nil,
        onReconnect: @escaping @MainActor (String) async throws -> Void,
        onRemoveAccount: @escaping @MainActor (String) async throws -> Void
    ) {
        self.accountDID = accountDID
        self.refreshToken = refreshToken
        self._statusModel = State(initialValue: statusModel ?? AccountStatusModel())
        self.onRetryRestore = onRetryRestore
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
                .background(DriveTheme.workspaceCanvas)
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
            } else if let disconnected = accountStore.disconnectedAccount(for: accountDID) {
                DisconnectedAccountView(
                    account: disconnected,
                    onRetryRestore: { did in
                        if let onRetryRestore {
                            return await onRetryRestore(did)
                        }
                        return await accountStore.retryRestore(did: did)
                    },
                    onReconnect: onReconnect,
                    onRemoveAccount: onRemoveAccount
                )
                .navigationTitle("Server & Account")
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

                keyValueRow(label: "Identity Verification") {
                    if snapshot.status == .connected && snapshot.did == account.id {
                        Text("Exact DID verified")
                            .font(.body.weight(.medium))
                            .foregroundStyle(DriveTheme.encryptedGreen)
                    } else if snapshot.status == .connectedNoSpaces && snapshot.did == account.id {
                        Text("Exact DID verified (No Spaces)")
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
                    .foregroundStyle(scopeDiff.hasMissingGrants ? DriveTheme.conflictAmber : Color.secondary)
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
                            .foregroundStyle(DriveTheme.encryptedGreen)
                    } else {
                        Text("Mounted · Disabled in Finder")
                            .font(.body.weight(.medium))
                            .foregroundStyle(DriveTheme.conflictAmber)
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
                            .foregroundStyle(DriveTheme.conflictAmber)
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
                        .foregroundStyle(DriveTheme.conflictAmber)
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
                                .foregroundStyle(DriveTheme.conflictAmber)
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
        case .upToDate: DriveTheme.encryptedGreen
        case .syncing, .pendingUpload: DriveTheme.systemAccent
        case .offline, .paused: .secondary
        case .conflict, .vaultLocked, .authRequired, .limited: DriveTheme.conflictAmber
        case .error: DriveTheme.destructiveRed
        }
    }

    private func agentStatusColor(_ status: SMAppService.Status) -> Color {
        switch status {
        case .enabled: DriveTheme.encryptedGreen
        case .requiresApproval: DriveTheme.conflictAmber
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

                    keyValueRow(label: "Exact Account DID") {
                        copyableMonospaceValue(account.id, field: "reconnect-did", helpText: "Copy Account DID")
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

struct DisconnectedAccountView: View {
    let account: AccountStore.DisconnectedAccount
    let onRetryRestore: @MainActor (String) async -> Bool
    let onReconnect: @MainActor (String) async throws -> Void
    let onRemoveAccount: @MainActor (String) async throws -> Void

    @State private var isRetryingRestore = false
    @State private var isReconnecting = false
    @State private var isRemoving = false
    @State private var showingRemoveConfirmation = false
    @State private var actionFeedbackMessage: String?
    @State private var actionErrorMessage: String?
    @State private var copiedDID = false

    private var isBusy: Bool {
        isRetryingRestore || isReconnecting || isRemoving
    }

    private var displayHandle: String {
        let raw = account.handle.isEmpty ? account.id : account.handle
        if raw.hasPrefix("did:") || raw.hasPrefix("@") {
            return raw
        }
        return "@\(raw)"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                statusBannerSection
                identitySection
                recoveryActionsSection
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 18)
            .frame(maxWidth: 920, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .background(Color(NSColor.windowBackgroundColor))
        .confirmationDialog(
            "Remove from ATProtoDrive",
            isPresented: $showingRemoveConfirmation
        ) {
            Button("Remove from ATProtoDrive", role: .destructive) {
                performRemove()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(ServerAndAccountView.removeConfirmationMessage(
                for: account.handle.isEmpty ? account.id : account.handle
            ))
        }
    }

    private var statusBannerSection: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "person.crop.circle.badge.exclamationmark")
                .font(.title2)
                .foregroundStyle(.orange)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(displayHandle)
                        .font(.headline)
                    Text("Disconnected")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                }
                Text(account.reason.summaryTitle)
                    .font(.subheadline.weight(.medium))
                Text(account.reason.userDescription)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
        .padding(14)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.orange.opacity(0.25), lineWidth: 1)
        )
    }

    private var identitySection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Saved Account Details")
                .font(.headline)
                .padding(.bottom, 8)

            Divider()

            keyValueRow(label: "Status") {
                Text("Disconnected — \(account.reason.summaryTitle)")
                    .font(.body.weight(.medium))
                    .foregroundStyle(.orange)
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
                        let pasteboard = NSPasteboard.general
                        pasteboard.clearContents()
                        pasteboard.setString(account.id, forType: .string)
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

            keyValueRow(label: "Handle") {
                Text(account.handle.isEmpty ? "Unavailable" : account.handle)
                    .textSelection(.enabled)
            }

            Divider()

            keyValueRow(label: "OAuth Mode") {
                Text(account.authMode == .cab ? "CAB Confidential" : "Public OAuth")
            }

            Divider()
        }
    }

    private var recoveryActionsSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Recovery Actions")
                .font(.headline)
                .padding(.bottom, 8)

            Divider()

            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Retry Restore")
                        .font(.body.weight(.medium))
                    Text("Reload the existing Keychain session without signing in through the browser.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if account.reason.isPotentiallyTransient {
                    Button {
                        performRetryRestore()
                    } label: {
                        retryRestoreButtonLabel
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isBusy)
                } else {
                    Button {
                        performRetryRestore()
                    } label: {
                        retryRestoreButtonLabel
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isBusy)
                }
            }
            .frame(minHeight: 38)
            .padding(.vertical, 8)

            Divider()

            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Reconnect")
                        .font(.body.weight(.medium))
                    Text("Sign in again for this exact DID and resume Finder and Team Drive sync.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if account.reason.isPotentiallyTransient {
                    Button {
                        performReconnect()
                    } label: {
                        reconnectButtonLabel
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isBusy)
                } else {
                    Button {
                        performReconnect()
                    } label: {
                        reconnectButtonLabel
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isBusy)
                }
            }
            .frame(minHeight: 38)
            .padding(.vertical, 8)

            Divider()

            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Remove Account")
                        .font(.body.weight(.medium))
                    Text("Remove this account from ATProtoDrive and unmount its Finder drives.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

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
                        Label("Remove Account", systemImage: "minus.circle")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isBusy)
            }
            .frame(minHeight: 38)
            .padding(.vertical, 8)

            Divider()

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

            Text("Your mounted Finder domains and local offline files are preserved while this account is disconnected.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.top, 8)
        }
    }

    @ViewBuilder
    private var retryRestoreButtonLabel: some View {
        if isRetryingRestore {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Retrying…")
            }
        } else {
            Label("Retry Restore", systemImage: "arrow.clockwise")
        }
    }

    @ViewBuilder
    private var reconnectButtonLabel: some View {
        if isReconnecting {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Reconnecting…")
            }
        } else {
            Label("Reconnect", systemImage: "arrow.triangle.2.circlepath")
        }
    }

    private func performRetryRestore() {
        isRetryingRestore = true
        actionErrorMessage = nil
        actionFeedbackMessage = nil

        Task {
            defer { isRetryingRestore = false }
            let restored = await onRetryRestore(account.id)
            if restored {
                actionFeedbackMessage = "Restored \(displayHandle)."
            } else {
                actionErrorMessage = "Couldn’t restore the saved session. Try Reconnect to sign in again."
            }
        }
    }

    private func performReconnect() {
        isReconnecting = true
        actionErrorMessage = nil
        actionFeedbackMessage = nil

        Task {
            defer { isReconnecting = false }
            do {
                try await onReconnect(account.id)
                actionFeedbackMessage = "Reconnected \(displayHandle)."
            } catch DriveOAuthError.userCancelled {
                actionErrorMessage = "Reconnect was canceled."
            } catch {
                actionErrorMessage = "Reconnect failed: \(error.localizedDescription)"
            }
        }
    }

    private func performRemove() {
        isRemoving = true
        actionErrorMessage = nil
        actionFeedbackMessage = nil

        Task {
            defer { isRemoving = false }
            do {
                try await onRemoveAccount(account.id)
            } catch {
                actionErrorMessage = "Couldn’t remove account locally: \(error.localizedDescription)"
            }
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
}
