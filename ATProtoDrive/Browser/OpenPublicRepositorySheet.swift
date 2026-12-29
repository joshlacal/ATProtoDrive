import SwiftUI

public struct OpenPublicRepositorySheet: View {
    @Environment(\.dismiss) private var dismiss
    let session: BrowserSession
    let store: PublicRepositoryStore
    let recentRepositoryStore: RecentRepositoryStore

    @State private var identifier: String = ""
    @State private var errorMessage: String?
    @State private var isLoading: Bool = false
    @FocusState private var isFieldFocused: Bool

    public init(
        session: BrowserSession,
        store: PublicRepositoryStore,
        recentRepositoryStore: RecentRepositoryStore
    ) {
        self.session = session
        self.store = store
        self.recentRepositoryStore = recentRepositoryStore
    }

    private var normalizedInput: (normalized: String, note: String?) {
        OmniPaletteModel.normalizedIdentifierInput(from: identifier)
    }

    private var detectedKind: ATProtoIdentifierKind? {
        ATProtoIdentifierClassification.classify(normalizedInput.normalized)
    }

    private var canSubmit: Bool {
        guard !isLoading else { return false }
        switch detectedKind {
        case .handle, .did:
            return true
        case .spaceURI, .invalidSpaceURI, nil:
            return false
        }
    }

    nonisolated static func validationHint(for input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = OmniPaletteModel.normalizedIdentifierInput(from: trimmed).normalized
        switch ATProtoIdentifierClassification.classify(normalized) {
        case .handle, .did:
            return nil
        case .spaceURI, .invalidSpaceURI:
            return "That looks like a Space URI. Use Open Space by URI instead."
        case nil:
            if trimmed.contains(where: \.isWhitespace) {
                return "Identifiers cannot contain spaces."
            }
            return "Enter a valid ATProto handle (e.g. alice.bsky.social), DID, or Bluesky profile URL."
        }
    }

    private var inlineValidationHint: String? {
        Self.validationHint(for: identifier)
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "globe")
                    .font(.title3)
                    .foregroundStyle(DriveTheme.systemAccent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Open Public Repository")
                        .font(.headline)
                    Text("Browse public records and files anonymously without credentials.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)

            Rectangle()
                .fill(DriveTheme.hairlineDivider)
                .frame(height: 1)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Handle, DID, or Bluesky URL")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    TextField(
                        "Handle or DID",
                        text: $identifier,
                        prompt: Text("alice.bsky.social, did:plc:…, or bsky.app/profile/…")
                    )
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .autocorrectionDisabled()
                    .focused($isFieldFocused)
                    .disabled(isLoading)
                    #if os(macOS)
                    .textContentType(.username)
                    #endif
                    .onChange(of: identifier) { _, _ in
                        if errorMessage != nil { errorMessage = nil }
                    }
                    .onSubmit {
                        if canSubmit {
                            Task { await openRepository() }
                        }
                    }
                }

                if case .handle(let handle) = detectedKind {
                    detectedIdentifierBadge(label: "Handle", value: handle)
                } else if case .did(let did) = detectedKind {
                    detectedIdentifierBadge(label: "DID", value: did)
                } else if let hint = inlineValidationHint {
                    Label(hint, systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let errorMessage {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(DriveTheme.destructiveRed)
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(DriveTheme.destructiveRed)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(
                        DriveTheme.destructiveRed.opacity(0.10),
                        in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
                    )
                }

                Spacer(minLength: 0)
            }
            .padding(20)

            Rectangle()
                .fill(DriveTheme.hairlineDivider)
                .frame(height: 1)
                .accessibilityHidden(true)

            HStack {
                Button("Cancel", role: .cancel) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .padding(.trailing, 4)
                }

                Button("Open Repository") {
                    Task {
                        await openRepository()
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canSubmit)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .frame(minWidth: 460, idealWidth: 500, minHeight: 240, idealHeight: 260)
        .background(DriveTheme.workspaceCanvas)
        .onAppear {
            isFieldFocused = true
        }
    }

    private func detectedIdentifierBadge(label: String, value: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(DriveTheme.encryptedGreen)
            Text("\(label): \(value)")
                .font(.system(.caption, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            if let note = normalizedInput.note {
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
                .strokeBorder(DriveTheme.encryptedGreen.opacity(0.3), lineWidth: 1)
        )
    }

    private func openRepository() async {
        let targetIdentifier = normalizedInput.normalized
        guard !targetIdentifier.isEmpty else { return }

        let previousTarget = store.target

        isLoading = true
        errorMessage = nil

        await PublicRepositoryOpenCoordinator.open(
            .publicIdentifier(targetIdentifier),
            store: store,
            session: session,
            recents: recentRepositoryStore
        )

        isLoading = false

        switch store.state {
        case .loaded:
            dismiss()
        case .failed(_, let failure):
            errorMessage = failure.localizedDescription
            if let previousTarget, previousTarget != .publicIdentifier(targetIdentifier) {
                await PublicRepositoryOpenCoordinator.restorePreviousTarget(
                    previousTarget,
                    store: store,
                    session: session
                )
            }
        case .idle, .loading:
            break
        }
    }
}
