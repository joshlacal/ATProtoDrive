//
//  AddAccountView.swift
//  ATProtoDrive
//

import AppKit
import SwiftUI
import DriveCore

struct AddAccountView: View {
    private static let waitingTimeoutHintThreshold: TimeInterval = 15

    @Environment(AccountStore.self) private var accountStore
    @Environment(\.dismiss) private var dismiss

    var onSignedIn: (@MainActor (String, AccountDestination) -> Void)? = nil

    @State private var handle: String = ""
    @State private var isStartingLogin: Bool = false
    @State private var isCheckingCapabilities: Bool = false
    @State private var hasCompletedSignIn: Bool = false
    @State private var loginTask: Task<Void, Never>?
    @FocusState private var handleFieldFocused: Bool

    nonisolated static func postSignInDestination(for snapshot: AccountDiagnosticsSnapshot?) -> AccountDestination {
        guard let snapshot else { return .drive }
        switch snapshot.status {
        case .connected:
            return .drive
        case .connectedNoSpaces, .needsAttention, .reconnecting, .disconnected:
            return .overview
        }
    }

    /// Returns a calm inline hint when the user's input looks like a URL, email address,
    /// or contains whitespace instead of an ATProto handle or DID.
    nonisolated static func inputHint(for rawInput: String) -> String? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains("://") {
            return "Enter your handle (for example, alice.bsky.social) or DID rather than a full URL."
        }
        if trimmed.contains(" ") {
            return "ATProto handles and DIDs cannot contain spaces."
        }
        let stripped = AccountStore.normalizeHandle(trimmed)
        if stripped.contains("@") {
            return "Use your ATProto handle (for example, alice.bsky.social), not an email address."
        }
        if !stripped.hasPrefix("did:") && !stripped.contains(".") && stripped.count >= 3 {
            return "Include your domain suffix (for example, \(stripped).bsky.social)."
        }
        return nil
    }

    private var normalizedHandle: String {
        AccountStore.normalizeHandle(handle)
    }

    private var handleHint: String? {
        Self.inputHint(for: handle)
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
        isStartingLogin || awaitingAttempt != nil || isCheckingCapabilities
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(spacing: 10) {
                LabyrinthVaultEmblem(
                    systemImage: "person.crop.circle.badge.plus",
                    accent: .accentColor,
                    size: 50
                )

                VStack(spacing: 4) {
                    Text("Connect an ATProto Account")
                        .font(.title2.bold())
                    Text("Sign in with your Bluesky or ATProto handle via OAuth in your browser.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            .frame(maxWidth: .infinity)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 7) {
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
                    if !handle.isEmpty && !isBusy {
                        Button("Clear", systemImage: "xmark.circle.fill") {
                            handle = ""
                            handleFieldFocused = true
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(DriveTheme.inputSurface, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        .strokeBorder(handleFieldFocused ? DriveTheme.systemAccent : DriveTheme.hairlineDivider, lineWidth: handleFieldFocused ? 2 : 1)
                )

                if let handleHint {
                    Label(handleHint, systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(DriveTheme.conflictAmber)
                        .fixedSize(horizontal: false, vertical: true)
                } else if !normalizedHandle.isEmpty {
                    Text("Will sign in as \(normalizedHandle.hasPrefix("did:") ? normalizedHandle : "@\(normalizedHandle)")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                infoRow(
                    icon: "checkmark.shield",
                    tint: DriveTheme.encryptedGreen,
                    title: "Browser OAuth — no password stored",
                    detail: "Negotiates Confidential OAuth (CAB) first and falls back automatically to Public OAuth (PKCE + DPoP) for compatible PDS servers."
                )
                Divider()
                infoRow(
                    icon: "externaldrive.connected.to.line.below",
                    tint: DriveTheme.systemAccent,
                    title: "Spaces hosts & standard PDSes",
                    detail: "Spaces-enabled hosts unlock encrypted My Drive and Team Drives. Standard Bluesky accounts work immediately for Public Records, Public Files, Backups, and On My Mac."
                )
            }
            .padding(11)
            .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
            .overlay(
                RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                    .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
            )

            if isCheckingCapabilities {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Checking DID readiness & Spaces support…")
                            .font(.callout.weight(.medium))
                        Text("Verifying #atproto_pds, #atproto_kem, and #atproto_space_host.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(10)
                .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                .overlay(RoundedRectangle(cornerRadius: DriveTheme.Radius.card).strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1))
            } else if let awaiting = awaitingAttempt {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Waiting for browser sign-in…")
                            .font(.callout.weight(.medium))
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
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(10)
                .background(DriveTheme.selectionFill.opacity(0.6), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                .overlay(RoundedRectangle(cornerRadius: DriveTheme.Radius.card).strokeBorder(DriveTheme.systemAccent.opacity(0.3), lineWidth: 1))
            } else if isStartingLogin {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Resolving handle and preparing OAuth session…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(10)
                .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                .overlay(RoundedRectangle(cornerRadius: DriveTheme.Radius.card).strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1))
            } else if let failedMessage {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 7) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(DriveTheme.destructiveRed)
                            .padding(.top, 1)
                        Text(failedMessage)
                            .font(.callout)
                            .foregroundStyle(DriveTheme.destructiveRed)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack {
                        Spacer()
                        Button("Try Again") {
                            startLogin()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(normalizedHandle.isEmpty)
                    }
                }
                .padding(10)
                .background(DriveTheme.destructiveRed.opacity(0.09), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                .overlay(RoundedRectangle(cornerRadius: DriveTheme.Radius.card).strokeBorder(DriveTheme.destructiveRed.opacity(0.28), lineWidth: 1))
            }

            Divider()

            HStack {
                Button("Cancel") {
                    cancelLogin()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Continue in Browser") {
                    startLogin()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(normalizedHandle.isEmpty || isBusy)
            }
        }
        .padding(24)
        .frame(width: 450)
        .background(DriveTheme.workspaceCanvas)
        .onAppear {
            accountStore.resetOAuthAttemptState()
            handleFieldFocused = true
        }
        .task {
            await Task.yield()
            if !isBusy {
                handleFieldFocused = true
            }
        }
        .onChange(of: accountStore.oauthAttemptState) { _, newState in
            switch newState {
            case .awaitingCallback:
                break
            case .succeeded(let accountDID):
                isStartingLogin = false
                guard !hasCompletedSignIn, !isCheckingCapabilities else { return }
                if let account = accountStore.account(for: accountDID) {
                    loginTask?.cancel()
                    loginTask = Task {
                        defer { loginTask = nil }
                        await completePostSignIn(for: account)
                    }
                } else {
                    loginTask = nil
                    dismiss()
                }
            case .idle, .failed:
                break
            }
        }
        .onDisappear {
            cancelLogin()
        }
    }

    private func infoRow(icon: String, tint: Color, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(tint)
                .frame(width: 14, alignment: .center)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func startLogin() {
        let targetHandle = normalizedHandle
        guard !targetHandle.isEmpty, !isBusy else { return }

        loginTask?.cancel()
        accountStore.cancelActiveOAuthAttempt()
        hasCompletedSignIn = false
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
                // Failure state is recorded in accountStore.oauthAttemptState and displayed inline.
                return
            }

            await completePostSignIn(for: account)
        }
    }

    private func completePostSignIn(for account: AccountStore.Account) async {
        guard !hasCompletedSignIn else { return }
        hasCompletedSignIn = true
        isStartingLogin = false
        isCheckingCapabilities = true
        defer {
            isCheckingCapabilities = false
        }
        let statusModel = AccountStatusModel()
        await statusModel.load(account: account)
        let destination = Self.postSignInDestination(for: statusModel.snapshot(for: account.id))
        onSignedIn?(account.id, destination)
        dismiss()
    }

    private func cancelLogin() {
        loginTask?.cancel()
        loginTask = nil
        isStartingLogin = false
        isCheckingCapabilities = false
        accountStore.cancelActiveOAuthAttempt()
    }
}
