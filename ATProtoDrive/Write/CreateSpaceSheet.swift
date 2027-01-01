//
//  CreateSpaceSheet.swift
//  ATProtoDrive
//

import SwiftUI
import Petrel

public struct CreateSpaceSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AccountStore.self) private var accountStore

    let account: AccountStore.Account
    var onCreated: ((SpaceRef) -> Void)?

    @State private var spaceType: String = "space.swan.drive"
    @State private var skey: String = "self"
    @State private var policy: SpacePolicyOption = .memberList
    @State private var isSubmitting: Bool = false
    @State private var errorMessage: String?
    @FocusState private var isSpaceTypeFocused: Bool

    public init(
        account: AccountStore.Account,
        onCreated: ((SpaceRef) -> Void)? = nil
    ) {
        self.account = account
        self.onCreated = onCreated
    }

    private var trimmedSpaceType: String {
        spaceType.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedSKey: String {
        skey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var spaceTypeValidationError: String? {
        guard !trimmedSpaceType.isEmpty else { return "Enter a valid NSID (for example, space.swan.drive)." }
        if (try? NSID(nsidString: trimmedSpaceType)) == nil {
            return "Must be a valid reverse-domain NSID (e.g. space.swan.drive)."
        }
        return nil
    }

    private var skeyValidationError: String? {
        guard !trimmedSKey.isEmpty else { return nil }
        if (try? RecordKey(keyString: trimmedSKey)) == nil {
            return "Space key contains invalid record-key characters."
        }
        return nil
    }

    private var canSubmit: Bool {
        !isSubmitting && spaceTypeValidationError == nil && skeyValidationError == nil
    }

    private var previewURI: String {
        let typePart = trimmedSpaceType.isEmpty ? "{spaceType}" : trimmedSpaceType
        let keyPart = trimmedSKey.isEmpty ? "{auto-tid}" : trimmedSKey
        return "at:space/\(account.id)/\(typePart)/\(keyPart)"
    }

    public var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 10) {
                Image(systemName: "square.stack.3d.up.fill")
                    .font(.title3)
                    .foregroundStyle(DriveTheme.vaultIndigoGradient)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Create New Space")
                        .font(.headline)
                    Text("Authority: \(account.handle.isEmpty ? account.id : account.handle)")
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
                    TextField("Space Type (NSID)", text: $spaceType, prompt: Text("e.g. space.swan.drive"))
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                        .autocorrectionDisabled()
                        .focused($isSpaceTypeFocused)
                        .onChange(of: spaceType) { _, _ in
                            if errorMessage != nil { errorMessage = nil }
                        }

                    if let spaceTypeValidationError, !trimmedSpaceType.isEmpty {
                        Label(spaceTypeValidationError, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(DriveTheme.destructiveRed)
                    }

                    TextField("Space Key (skey)", text: $skey, prompt: Text("self (leave empty for auto TID)"))
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                        .autocorrectionDisabled()
                        .onChange(of: skey) { _, _ in
                            if errorMessage != nil { errorMessage = nil }
                        }

                    if let skeyValidationError {
                        Label(skeyValidationError, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(DriveTheme.destructiveRed)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text("Resulting Space URI")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                        Text(previewURI)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        DriveTheme.subtleSurfaceFill,
                        in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
                    )
                } header: {
                    Text("Space Identity")
                        .font(.subheadline.bold())
                } footer: {
                    Text("Authority DID: \(account.id)")
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                Section {
                    Picker("Policy", selection: $policy) {
                        ForEach(SpacePolicyOption.allCases) { opt in
                            HStack(spacing: 6) {
                                Image(systemName: policySymbol(for: opt))
                                    .foregroundStyle(policyTint(for: opt))
                                Text(opt.displayName)
                            }
                            .tag(opt)
                        }
                    }
                    .pickerStyle(.radioGroup)

                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: policySymbol(for: policy))
                            .foregroundStyle(policyTint(for: policy))
                            .font(.callout)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(policy.description)
                                .font(.caption)
                                .foregroundStyle(.primary)
                            Text("App Access: \(policy.appAccessSummary)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        policyTint(for: policy).opacity(0.09),
                        in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
                    )
                } header: {
                    Text("Access Control")
                        .font(.subheadline.bold())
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

                Button("Create Space") {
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
        .frame(minWidth: 460, idealWidth: 520, minHeight: 540, idealHeight: 560)
        .background(DriveTheme.workspaceCanvas)
        .onAppear {
            isSpaceTypeFocused = true
        }
    }

    private func policySymbol(for option: SpacePolicyOption) -> String {
        switch option {
        case .personal: "lock.fill"
        case .memberList: "person.2.fill"
        case .publicRead: "link.badge.plus"
        case .public: "globe"
        }
    }

    private func policyTint(for option: SpacePolicyOption) -> Color {
        switch option {
        case .personal: .indigo
        case .memberList: DriveTheme.systemAccent
        case .publicRead: .indigo
        case .public: DriveTheme.conflictAmber
        }
    }

    private func submit() async {
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }

        do {
            let spaceListModel = accountStore.spaceModel(for: account.id)
            let ref = try await spaceListModel.createSpace(
                spaceType: trimmedSpaceType,
                skey: trimmedSKey.isEmpty ? nil : trimmedSKey,
                policy: policy,
                account: account
            )
            onCreated?(ref)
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
