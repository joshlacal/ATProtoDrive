//
//  MemberEditor.swift
//  ATProtoDrive
//

import SwiftUI
import Petrel

public struct MemberEditor: View {
    @Environment(\.dismiss) private var dismiss
    let space: SpaceItem
    let account: AccountStore.Account
    let model: SpaceDetailModel
    var onMemberAdded: (() -> Void)?

    @State private var identifier: String = ""
    @State private var isSubmitting: Bool = false
    @State private var errorMessage: String?
    @FocusState private var isIdentifierFocused: Bool

    public init(
        space: SpaceItem,
        account: AccountStore.Account,
        model: SpaceDetailModel,
        onMemberAdded: (() -> Void)? = nil
    ) {
        self.space = space
        self.account = account
        self.model = model
        self.onMemberAdded = onMemberAdded
    }

    private var trimmedIdentifier: String {
        identifier.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var detectedKind: ATProtoIdentifierKind? {
        ATProtoIdentifierClassification.classify(trimmedIdentifier)
    }

    private var canSubmit: Bool {
        guard !isSubmitting else { return false }
        switch detectedKind {
        case .handle, .did:
            return true
        case .spaceURI, .invalidSpaceURI, nil:
            return false
        }
    }

    private var inlineHint: String? {
        guard !trimmedIdentifier.isEmpty else { return nil }
        switch detectedKind {
        case .handle, .did:
            return nil
        case .spaceURI, .invalidSpaceURI:
            return "Enter a member's handle or DID, not a Space URI."
        case nil:
            if trimmedIdentifier.contains(where: \.isWhitespace) {
                return "Handles and DIDs cannot contain spaces."
            }
            return "Enter a valid ATProto handle (e.g. alice.bsky.social) or DID (did:plc:…)."
        }
    }

    public var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 10) {
                Image(systemName: "person.badge.plus")
                    .font(.title3)
                    .foregroundStyle(DriveTheme.systemAccent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Add Member to Space")
                        .font(.headline)
                    Text("\(space.spaceType) / \(space.skey)")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)

            Rectangle()
                .fill(DriveTheme.hairlineDivider)
                .frame(height: 1)
                .accessibilityHidden(true)

            Form {
                Section {
                    TextField("Member DID or Handle", text: $identifier, prompt: Text("alice.bsky.social or did:plc:…"))
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                        .autocorrectionDisabled()
                        .focused($isIdentifierFocused)
                        .disabled(isSubmitting)
                        .onChange(of: identifier) { _, _ in
                            if errorMessage != nil { errorMessage = nil }
                        }
                        .onSubmit {
                            if canSubmit {
                                Task { await submit() }
                            }
                        }

                    if case .handle(let handle) = detectedKind {
                        Label("Handle \(handle) — will resolve to DID automatically", systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(DriveTheme.encryptedGreen)
                    } else if case .did(let did) = detectedKind {
                        Label("Valid DID: \(did)", systemImage: "checkmark.circle.fill")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(DriveTheme.encryptedGreen)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else if let inlineHint {
                        Label(inlineHint, systemImage: "info.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Handles will be resolved automatically to their DID using ATProto DID resolution.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Member Identifier")
                        .font(.subheadline.bold())
                } footer: {
                    Text("Authority: \(space.authorityDID)")
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)

            if let error = errorMessage {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(DriveTheme.destructiveRed)
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(DriveTheme.destructiveRed)
                        .multilineTextAlignment(.leading)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    DriveTheme.destructiveRed.opacity(0.10),
                    in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
                )
                .padding(.horizontal, 20)
                .padding(.bottom, 8)
            }

            Rectangle()
                .fill(DriveTheme.hairlineDivider)
                .frame(height: 1)
                .accessibilityHidden(true)

            // Bottom Actions
            HStack {
                Button("Cancel", role: .cancel) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                if isSubmitting {
                    ProgressView()
                        .controlSize(.small)
                        .padding(.trailing, 4)
                }

                Button("Add Member") {
                    Task {
                        await submit()
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canSubmit)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .frame(minWidth: 440, idealWidth: 480, minHeight: 270, idealHeight: 300)
        .background(DriveTheme.workspaceCanvas)
        .onAppear {
            isIdentifierFocused = true
        }
    }

    private func submit() async {
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }

        do {
            try await model.addMember(
                identifier: trimmedIdentifier,
                space: space,
                account: account
            )
            onMemberAdded?()
            dismiss()
        } catch {
            if let xrpc = error as? ATProtoXRPCError {
                errorMessage = xrpc.errorDescription ?? xrpc.error
            } else {
                errorMessage = error.localizedDescription
            }
        }
    }
}
