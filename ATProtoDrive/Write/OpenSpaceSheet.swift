//
//  OpenSpaceSheet.swift
//  ATProtoDrive
//

import SwiftUI
import Petrel

public struct OpenSpaceSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AccountStore.self) private var accountStore

    let account: AccountStore.Account
    var onOpened: ((SpaceItem) -> Void)?

    @State private var uriString: String = ""
    @State private var isSubmitting: Bool = false
    @State private var errorMessage: String?
    @FocusState private var isURIFocused: Bool

    public init(
        account: AccountStore.Account,
        onOpened: ((SpaceItem) -> Void)? = nil
    ) {
        self.account = account
        self.onOpened = onOpened
    }

    private var trimmedURI: String {
        uriString.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var parsedReference: SpaceURIReference? {
        guard case .spaceURI(let ref) = ATProtoIdentifierClassification.classify(trimmedURI) else {
            return nil
        }
        return ref
    }

    private var inlineValidationHint: String? {
        guard !trimmedURI.isEmpty, parsedReference == nil else { return nil }
        return "Expected format: at:space/{authorityDID}/{spaceType}/{skey}"
    }

    private var canSubmit: Bool {
        !isSubmitting && parsedReference != nil
    }

    public var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 10) {
                Image(systemName: "square.stack.3d.up.fill")
                    .font(.title3)
                    .foregroundStyle(DriveTheme.vaultIndigoGradient)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Open Space by Reference")
                        .font(.headline)
                    Text("Verify access as \(account.handle.isEmpty ? account.id : account.handle)")
                        .font(.caption)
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
                    TextField(
                        "Space URI",
                        text: $uriString,
                        prompt: Text("at:space/did:plc:…/space.swan.drive/self")
                    )
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .autocorrectionDisabled()
                    .focused($isURIFocused)
                    .disabled(isSubmitting)
                    .onChange(of: uriString) { _, _ in
                        if errorMessage != nil { errorMessage = nil }
                    }
                    .onSubmit {
                        if canSubmit {
                            Task { await submit() }
                        }
                    }

                    if let ref = parsedReference {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(DriveTheme.encryptedGreen)
                                    .font(.caption)
                                Text("\(ref.spaceType) / \(ref.skey)")
                                    .font(.system(.caption, design: .monospaced).weight(.medium))
                                Spacer(minLength: 0)
                                if ref.isLegacyConverted {
                                    Text("Legacy URI converted")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(DriveTheme.conflictAmber)
                                }
                            }
                            Text("Authority: \(ref.authorityDID)")
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .padding(8)
                        .background(
                            DriveTheme.subtleSurfaceFill,
                            in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
                                .strokeBorder(DriveTheme.encryptedGreen.opacity(0.3), lineWidth: 1)
                        )
                    } else if let inlineValidationHint {
                        Label(inlineValidationHint, systemImage: "info.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Space Reference")
                        .font(.subheadline.bold())
                } footer: {
                    Text("Enter the full ATProto space URI (e.g. at:space/{authorityDID}/{spaceType}/{skey}). Older at://{authorityDID}/space/… URIs are converted automatically.")
                        .font(.caption2)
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

                Button("Open Space") {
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
        .frame(minWidth: 460, idealWidth: 520, minHeight: 290, idealHeight: 330)
        .background(DriveTheme.workspaceCanvas)
        .onAppear {
            isURIFocused = true
        }
    }

    private func submit() async {
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }

        do {
            let spaceListModel = accountStore.spaceModel(for: account.id)
            let item = try await spaceListModel.openSpace(
                uriString: trimmedURI,
                account: account
            )
            onOpened?(item)
            dismiss()
        } catch {
            if let openError = error as? OpenSpaceError {
                errorMessage = openError.errorDescription
            } else if let xrpc = error as? ATProtoXRPCError {
                errorMessage = xrpc.errorDescription ?? xrpc.error
            } else {
                errorMessage = error.localizedDescription
            }
        }
    }
}
