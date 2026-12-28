//
//  AddAccountView.swift
//  ATProtoDrive
//

import SwiftUI
import DriveCore

struct AddAccountView: View {
    @Environment(AccountStore.self) private var accountStore
    @Environment(\.dismiss) private var dismiss

    @State private var handle: String = ""
    @State private var isLoading: Bool = false
    @State private var errorMessage: String?
    @State private var loginTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 20) {
            Text("Add ATProto Account")
                .font(.headline)

            Text("Enter your Bluesky or ATProto handle (e.g. alice.bsky.social, bob.example.com):")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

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
                    Text("Waiting for authentication…")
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

                Button("Log In") {
                    startLogin()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(handle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isLoading)
            }
        }
        .padding(24)
        .frame(width: 380)
        .onDisappear {
            loginTask?.cancel()
            loginTask = nil
        }
    }

    private func startLogin() {
        let trimmed = handle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isLoading else { return }

        isLoading = true
        errorMessage = nil

        loginTask = Task {
            defer {
                isLoading = false
                loginTask = nil
            }
            do {
                try await accountStore.signIn(handle: trimmed)
                dismiss()
            } catch DriveOAuthError.userCancelled {
                errorMessage = DriveOAuthError.userCancelled.errorDescription
            } catch is CancellationError {
                errorMessage = DriveOAuthError.userCancelled.errorDescription
            } catch {
                errorMessage = "Sign-in failed: \(error.localizedDescription)"
            }
        }
    }
}
