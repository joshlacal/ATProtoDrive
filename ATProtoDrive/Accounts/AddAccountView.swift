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

    @State private var handle: String = ""
    @State private var isStartingLogin: Bool = false
    @State private var lastAuthorizationURL: URL?
    @State private var loginTask: Task<Void, Never>?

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
        isStartingLogin || awaitingAttempt != nil
    }

    var body: some View {
        VStack(spacing: 20) {
            Text("Add ATProto Account")
                .font(.headline)

            Text("Enter your Bluesky or ATProto handle (e.g. alice.bsky.social, @alice.bsky.social, bob.example.com):")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            TextField("Handle", text: $handle)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 280)
                .disabled(isBusy)
                .onSubmit {
                    startLogin()
                }

            if let awaiting = awaitingAttempt {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Waiting for authentication…")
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

                Button("Log In") {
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
            case .succeeded:
                isStartingLogin = false
                loginTask = nil
                dismiss()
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
        isStartingLogin = true

        loginTask = Task {
            defer {
                isStartingLogin = false
                loginTask = nil
            }
            do {
                try await accountStore.signIn(handle: targetHandle)
                dismiss()
            } catch {
                // Failure state is recorded in accountStore.oauthAttemptState and displayed inline.
            }
        }
    }

    private func cancelLogin() {
        loginTask?.cancel()
        loginTask = nil
        isStartingLogin = false
        accountStore.cancelActiveOAuthAttempt()
    }
}
