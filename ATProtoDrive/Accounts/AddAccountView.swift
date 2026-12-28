//
//  AddAccountView.swift
//  ATProtoDrive
//

import SwiftUI

struct AddAccountView: View {
    @Environment(AccountStore.self) private var accountStore
    @Environment(\.dismiss) private var dismiss

    var onSignedIn: (@MainActor (String, AccountDestination) -> Void)? = nil

    @State private var handle: String = ""
    @State private var isLoading: Bool = false
    @State private var loadingMessage: String = "Waiting for authentication…"
    @State private var errorMessage: String?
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

    var body: some View {
        VStack(spacing: 18) {
            Text("Sign In to ATProto Account")
                .font(.headline)

            VStack(spacing: 6) {
                Text("Enter your ATProto handle (e.g. alice.example.com or alice.bsky.social):")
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
                .disabled(isLoading)
                .onSubmit {
                    startLogin()
                }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }

            if isLoading {
                VStack(spacing: 8) {
                    ProgressView()
                    Text(loadingMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 4)
            }

            HStack {
                Button("Cancel") {
                    loginTask?.cancel()
                    loginTask = nil
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("Sign In") {
                    startLogin()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(handle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isLoading)
            }
        }
        .padding(24)
        .frame(width: 400)
        .onDisappear {
            loginTask?.cancel()
            loginTask = nil
        }
    }

    private func startLogin() {
        let trimmed = handle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isLoading else { return }

        isLoading = true
        loadingMessage = "Waiting for authentication…"
        errorMessage = nil

        loginTask = Task {
            defer {
                isLoading = false
                loginTask = nil
            }
            let account: AccountStore.Account
            do {
                account = try await accountStore.signIn(handle: trimmed)
            } catch DriveOAuthError.userCancelled {
                errorMessage = DriveOAuthError.userCancelled.errorDescription
                return
            } catch is CancellationError {
                errorMessage = DriveOAuthError.userCancelled.errorDescription
                return
            } catch {
                errorMessage = "Sign-in failed: \(error.localizedDescription)"
                return
            }

            loadingMessage = "Checking account capabilities…"
            let statusModel = AccountStatusModel()
            await statusModel.load(account: account)
            let destination = Self.postSignInDestination(for: statusModel.snapshot(for: account.id))
            onSignedIn?(account.id, destination)
            dismiss()
        }
    }
}
