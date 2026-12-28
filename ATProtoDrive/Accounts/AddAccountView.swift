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
    @State private var lastAuthorizationURL: URL?
    @State private var loginTask: Task<Void, Never>?

    nonisolated static func postSignInDestination(for snapshot: AccountDiagnosticsSnapshot?) -> AccountDestination {
        guard let snapshot else { return .drive }
        switch snapshot.status {
        case .connected:
            return .drive
        case .connectedNoSpaces, .needsAttention, .reconnecting, .disconnected:
            return .overview
        }
    }

    private var normalizedHandle: String {
        AccountStore.normalizeHandle(handle)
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
        VStack(spacing: 18) {
            Text("Sign In to ATProto Account")
                .font(.headline)

            VStack(spacing: 6) {
                Text("Enter your Bluesky or ATProto handle (e.g. alice.bsky.social, @alice.bsky.social, bob.example.com):")
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)

                Text("My Drive requires an AT Protocol server with Spaces host support. Standard Bluesky handles support public browsing, backups, and local files in On My Mac.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            TextField("Handle", text: $handle)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 280)
                .disabled(isBusy)
                .onSubmit {
                    startLogin()
                }

            if isCheckingCapabilities {
                VStack(spacing: 8) {
                    ProgressView()
                    Text("Checking account capabilities…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 4)
            } else if let awaiting = awaitingAttempt {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Waiting for browser sign-in…")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    TimelineView(.periodic(from: awaiting.startedAt, by: 1)) { context in
                        if context.date.timeIntervalSince(awaiting.startedAt) >= Self.waitingTimeoutHintThreshold {
                            Text("Taking longer than expected? Reopen the browser to finish signing in, or cancel and try again.")
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .multilineTextAlignment(.center)
                        }
                    }

                    Button("Reopen Browser") {
                        NSWorkspace.shared.open(awaiting.authorizationURL)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.top, 4)
            } else if isStartingLogin {
                VStack(spacing: 8) {
                    ProgressView()
                    Text("Preparing sign-in…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 4)
            } else if let failedMessage {
                VStack(spacing: 10) {
                    Label(failedMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)

                    HStack(spacing: 10) {
                        Button("Reopen Browser") {
                            if let lastAuthorizationURL,
                               case .awaitingCallback(_, _, _, _) = accountStore.oauthAttemptState {
                                NSWorkspace.shared.open(lastAuthorizationURL)
                            } else {
                                startLogin()
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(normalizedHandle.isEmpty)

                        Button("Try Again") {
                            startLogin()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(normalizedHandle.isEmpty)
                    }
                }
            }

            HStack {
                Button("Cancel") {
                    cancelLogin()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("Sign In") {
                    startLogin()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(normalizedHandle.isEmpty || isBusy)
            }
        }
        .padding(24)
        .frame(width: 400)
        .onAppear {
            accountStore.resetOAuthAttemptState()
        }
        .onChange(of: accountStore.oauthAttemptState) { _, newState in
            switch newState {
            case .awaitingCallback(_, _, let url, _):
                lastAuthorizationURL = url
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
