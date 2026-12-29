//
//  AccountOverviewView.swift
//  ATProtoDrive
//

import AppKit
import SwiftUI

public struct AccountOverviewView: View {
    public let accountDID: String
    public let refreshToken: Int
    public let onNavigate: @MainActor (AccountDestination) -> Void

    @Environment(AccountStore.self) private var accountStore
    @State private var statusModel: AccountStatusModel
    @State private var copiedDID = false
    @State private var isReconnecting = false
    @State private var reconnectErrorMessage: String?
    @State private var showAdvancedProtocolChecks = false

    public init(
        accountDID: String,
        refreshToken: Int = 0,
        statusModel: AccountStatusModel? = nil,
        onNavigate: @escaping @MainActor (AccountDestination) -> Void
    ) {
        self.accountDID = accountDID
        self.refreshToken = refreshToken
        self._statusModel = State(initialValue: statusModel ?? AccountStatusModel())
        self.onNavigate = onNavigate
    }

    public var body: some View {
        Group {
            if let account = accountStore.account(for: accountDID) {
                let spaceModel = accountStore.spaceModel(for: account.id)
                let snapshot = statusModel.snapshot(for: account.id)
                let isRefreshing = statusModel.isLoading(for: account.id)
                let isProbingAny = statusModel.isProbingAny(for: account.id)

                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        accountSummarySection(
                            account: account,
                            snapshot: snapshot,
                            spaceModel: spaceModel,
                            isRefreshing: isRefreshing
                        )

                        liveDiagnosticsSection(
                            account: account,
                            snapshot: snapshot,
                            isRefreshing: isRefreshing,
                            isProbingAny: isProbingAny
                        )

                        oauthSummarySection(
                            account: account,
                            snapshot: snapshot
                        )
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 18)
                    .frame(maxWidth: 920, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .center)
                }
                .background(Color(NSColor.windowBackgroundColor))
                .navigationTitle(displayHandle(for: account, snapshot: snapshot))
                .task(id: "\(account.id)-\(refreshToken)") {
                    await statusModel.load(account: account)
                    if refreshToken > 0 || (spaceModel.spaces.isEmpty && !spaceModel.isLoading && spaceModel.error == nil) {
                        await spaceModel.load(account: account)
                    }
                }
            } else if let reconnectAccount = accountStore.reconnectRequiredAccount(for: accountDID) {
                let isBusy = isReconnecting || accountStore.isAwaitingOAuth(for: reconnectAccount.id)
                let titleHandle = reconnectAccount.handle.isEmpty
                    ? reconnectAccount.id
                    : (reconnectAccount.handle.hasPrefix("did:") || reconnectAccount.handle.hasPrefix("@")
                        ? reconnectAccount.handle
                        : "@\(reconnectAccount.handle)")

                ContentUnavailableView {
                    Label("Reconnect Required", systemImage: "exclamationmark.triangle.fill")
                } description: {
                    VStack(spacing: 8) {
                        Text("\(titleHandle) (\(reconnectAccount.id))")
                            .font(.subheadline.weight(.medium))
                        Text(reconnectAccount.reason)
                        if let reconnectErrorMessage {
                            Text(reconnectErrorMessage)
                                .foregroundStyle(.red)
                        }
                    }
                } actions: {
                    HStack(spacing: 12) {
                        Button {
                            isReconnecting = true
                            reconnectErrorMessage = nil
                            Task {
                                defer { isReconnecting = false }
                                do {
                                    try await accountStore.reconnect(did: reconnectAccount.id)
                                } catch {
                                    reconnectErrorMessage = AccountStore.userFacingErrorMessage(for: error)
                                }
                            }
                        } label: {
                            if isBusy {
                                HStack(spacing: 6) {
                                    ProgressView()
                                        .controlSize(.small)
                                    Text("Reconnecting…")
                                }
                            } else {
                                Label("Reconnect Account", systemImage: "arrow.triangle.2.circlepath")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isBusy)

                        Button("Server & Account") {
                            onNavigate(.serverAndAccount)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .navigationTitle(titleHandle)
            } else {
                ContentUnavailableView(
                    "Account Disconnected",
                    systemImage: "person.crop.circle.badge.exclamationmark",
                    description: Text("This account is no longer connected to ATProtoDrive.")
                )
                .navigationTitle("Overview")
            }
        }
    }

    // MARK: - Flat Hairline Account Summary

    @ViewBuilder
    private func accountSummarySection(
        account: AccountStore.Account,
        snapshot: AccountDiagnosticsSnapshot?,
        spaceModel: SpaceListModel,
        isRefreshing: Bool
    ) -> some View {
        let status = snapshot?.status ?? .connected

        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                Text("Account Summary")
                    .font(.headline)

                Spacer()

                Button {
                    Task {
                        await statusModel.load(account: account)
                        await spaceModel.load(account: account)
                    }
                } label: {
                    if isRefreshing {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .foregroundStyle(Color.accentColor)
                .disabled(isRefreshing)
                .help("Refresh account diagnostics and spaces")
            }
            .padding(.bottom, 8)

            Divider()

            summaryRow(label: "Identity") {
                HStack(spacing: 10) {
                    Text(displayHandle(for: account, snapshot: snapshot))
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                    Label(status.displayTitle, systemImage: status.symbolName)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(statusColor(status))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(statusColor(status).opacity(0.14), in: Capsule())
                }
            }

            Divider()

            summaryRow(label: "Account DID") {
                HStack(spacing: 6) {
                    Text(account.id)
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(.primary)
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
                        Label(
                            copiedDID ? "Copied" : "Copy DID",
                            systemImage: copiedDID ? "checkmark" : "doc.on.doc"
                        )
                        .labelStyle(.iconOnly)
                        .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Copy Account DID")
                }
            }

            Divider()

            summaryRow(label: "Sign-In") {
                Text(authModeTitle(for: account.authMode))
                    .font(.body)
                    .foregroundStyle(.primary)
            }

            Divider()

            summaryRow(label: "Cloud Storage") {
                HStack(spacing: 10) {
                    Text(spacesSummaryText(spaceModel: spaceModel))
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()

                    Button("Open Spaces") {
                        onNavigate(.spaces)
                    }
                    .buttonStyle(.borderless)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                }
            }

            if status == .connectedNoSpaces, let snapshot {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "info.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Text(spacesLimitationSummary(for: snapshot))
                            .font(.caption)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text("Public Records, Public Files, Backups, and local storage in On My Mac are available with this account.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 20)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 8)
            } else if let note = snapshot?.diagnosticNote, !note.isEmpty {
                Divider()
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: status == .needsAttention ? "exclamationmark.triangle" : "info.circle")
                        .font(.caption)
                        .foregroundStyle(status == .needsAttention ? Color.orange : Color.secondary)
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(status == .needsAttention ? Color.orange : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
                .padding(.vertical, 6)
            }

            Divider()
        }
    }

    // MARK: - Live Diagnostic Checklist

    @ViewBuilder
    private func liveDiagnosticsSection(
        account: AccountStore.Account,
        snapshot: AccountDiagnosticsSnapshot?,
        isRefreshing: Bool,
        isProbingAny: Bool
    ) -> some View {
        let driveStatusText: String = {
            if isRefreshing && snapshot == nil { return "Checking…" }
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
        let driveStatusColor: Color = {
            if isRefreshing && snapshot == nil { return .secondary }
            return statusColor(snapshot?.status ?? .connected)
        }()

        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                Text("Connection & Drive Health")
                    .font(.headline)

                Spacer()

                if let checkedAt = snapshot?.checkedAt {
                    Text("Checked \(checkedAt.formatted(date: .omitted, time: .shortened))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .padding(.bottom, 8)

            Divider()

            summaryRow(label: "Server") {
                if let pdsURL = snapshot?.resolvedPDSURL {
                    Text(pdsURL.host() ?? pdsURL.absoluteString)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                } else if isRefreshing {
                    Text("Checking…")
                        .font(.body)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Unavailable")
                        .font(.body)
                        .foregroundStyle(.orange)
                }
            }

            Divider()

            summaryRow(label: "Cloud Drive") {
                Text(driveStatusText)
                    .font(.body.weight(.medium))
                    .foregroundStyle(driveStatusColor)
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
                        .disabled(isProbingAny || isRefreshing)
                    }
                    .padding(.vertical, 8)

                    Divider()

                    ForEach(AccountDiagnosticProbeTarget.allCases) { target in
                        diagnosticProbeRow(
                            account: account,
                            target: target,
                            snapshot: snapshot,
                            isRefreshing: isRefreshing
                        )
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

    @ViewBuilder
    private func diagnosticProbeRow(
        account: AccountStore.Account,
        target: AccountDiagnosticProbeTarget,
        snapshot: AccountDiagnosticsSnapshot?,
        isRefreshing: Bool
    ) -> some View {
        let probeResult = statusModel.probeResult(for: account.id, target: target)
        let isProbing = statusModel.isProbing(did: account.id, target: target)
        let isPresent = isTargetPresent(target, in: snapshot)
        let stateText = diagnosticStateText(target: target, snapshot: snapshot, probeResult: probeResult, isRefreshing: isRefreshing)
        let stateColor = diagnosticStateColor(target: target, isPresent: isPresent, probeResult: probeResult, isRefreshing: isRefreshing)
        let detailText = diagnosticDetailText(target: target, snapshot: snapshot, probeResult: probeResult, isRefreshing: isRefreshing)

        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(target.rawValue)
                        .font(.system(.body, design: .monospaced).weight(.medium))
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)

                    Text(target.label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Text(detailText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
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
            .help("Run live diagnostic probe for \(target.rawValue)")
        }
        .frame(minHeight: 38)
        .padding(.vertical, 6)
    }

    // MARK: - OAuth Readiness Row

    @ViewBuilder
    private func oauthSummarySection(
        account: AccountStore.Account,
        snapshot: AccountDiagnosticsSnapshot?
    ) -> some View {
        let requested = snapshot?.requestedScopes ?? AccountStatusModel.parseScopes(from: AccountStore.scope)
        let granted = snapshot?.grantedScopes ?? []
        let diff = AccountStatusModel.diffScopes(requested: requested, granted: granted)

        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                Text("Account Permissions")
                    .font(.headline)

                Spacer()

                Button("Manage Permissions & Account") {
                    onNavigate(.serverAndAccount)
                }
                .buttonStyle(.borderless)
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.accentColor)
            }
            .padding(.bottom, 8)

            Divider()

            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        diff.grantedScopesReported
                            ? "\(diff.matchedCount) of \(requested.count) requested permissions active"
                            : "Permissions are managed automatically by your sign-in session"
                    )
                    .font(.body)
                    .monospacedDigit()

                    Text(
                        diff.hasMissingGrants
                            ? "\(diff.missingCount) missing \(diff.missingCount == 1 ? "permission" : "permissions") — open Server & Account to update access."
                            : "All requested permissions are active for this session."
                    )
                    .font(.caption)
                    .foregroundStyle(diff.hasMissingGrants ? Color.orange : Color.secondary)
                    .monospacedDigit()
                }

                Spacer()

                Text(diff.hasMissingGrants ? "Attention" : "Active")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(diff.hasMissingGrants ? Color.orange : Color.green)
            }
            .frame(minHeight: 38)
            .padding(.vertical, 6)

            Divider()
        }
    }

    // MARK: - Helpers

    @ViewBuilder
    private func summaryRow<Value: View>(
        label: String,
        @ViewBuilder value: () -> Value
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Text(label)
                .font(.body)
                .foregroundStyle(.secondary)
                .frame(width: 140, alignment: .leading)

            value()

            Spacer(minLength: 0)
        }
        .frame(minHeight: 38)
        .padding(.vertical, 4)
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

    private func diagnosticStateText(
        target: AccountDiagnosticProbeTarget,
        snapshot: AccountDiagnosticsSnapshot?,
        probeResult: AccountDiagnosticProbeResult?,
        isRefreshing: Bool
    ) -> String {
        if let probeResult {
            return probeResult.outcome.statusSummary
        }
        if isRefreshing && snapshot == nil {
            return "Checking…"
        }
        if isTargetPresent(target, in: snapshot) {
            return "Verified"
        }
        return target.isRequired ? "Missing" : "Not Published"
    }

    private func diagnosticStateColor(
        target: AccountDiagnosticProbeTarget,
        isPresent: Bool,
        probeResult: AccountDiagnosticProbeResult?,
        isRefreshing: Bool
    ) -> Color {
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
        if isRefreshing {
            return .secondary
        }
        if isPresent {
            return .green
        }
        return target.isRequired ? .orange : .secondary
    }

    private func diagnosticDetailText(
        target: AccountDiagnosticProbeTarget,
        snapshot: AccountDiagnosticsSnapshot?,
        probeResult: AccountDiagnosticProbeResult?,
        isRefreshing: Bool
    ) -> String {
        if let probeResult {
            return probeResult.outcome.detail
        }
        if isRefreshing && snapshot == nil {
            return "Checking DID document…"
        }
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
    }

    private func spacesSummaryText(spaceModel: SpaceListModel) -> String {
        if spaceModel.isLoading && spaceModel.spaces.isEmpty {
            return "Loading…"
        }
        let count = spaceModel.spaces.count
        return "\(count) \(count == 1 ? "space" : "spaces") loaded"
    }

    private func displayHandle(
        for account: AccountStore.Account,
        snapshot: AccountDiagnosticsSnapshot?
    ) -> String {
        let raw = !account.handle.isEmpty
            ? account.handle
            : (snapshot?.declaredHandle ?? account.id)
        if raw.hasPrefix("did:") || raw.hasPrefix("@") {
            return raw
        }
        return "@\(raw)"
    }

    private func authModeTitle(for authMode: AccountStore.AuthModeType) -> String {
        switch authMode {
        case .cab:
            return "Confidential Sign-In"
        case .publicOAuth:
            return "Standard Sign-In"
        }
    }

    private func spacesLimitationSummary(for snapshot: AccountDiagnosticsSnapshot) -> String {
        let missing = snapshot.missingSpacesCapabilities
        if missing.isEmpty {
            return "Cloud Drive requires a server with ATProtoDrive storage enabled."
        }
        return "Cloud Drive isn’t enabled on this account’s server yet."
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

    private func copyToClipboard(_ value: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(value, forType: .string)
    }
}
