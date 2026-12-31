import AppKit
import Petrel
import SwiftUI

/// Native macOS viewer for opening a zero-knowledge public-read share link
/// (`https://share.atprotodrive.app/#...` or `blue.catbird.atprotodrive://link#...`)
/// directly inside ATProtoDrive without requiring an ATProto account.
struct DrivePublicLinkViewerSheet: View {
    let payload: DrivePublicLinkPayload
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @State private var isLoading = true
    @State private var pdsURL: URL?
    @State private var envelope: DrivePublicLinkEnvelope?
    @State private var contentKey: Data?
    @State private var manifest: DrivePublicLinkManifest?

    @State private var passwordInput = ""
    @State private var revealPassword = false
    @State private var isUnlocking = false
    @State private var unlockError: String?

    @State private var loadError: String?
    @State private var expiredDate: Date?
    @State private var isUnavailable = false

    @State private var downloadingItemID: String?
    @State private var downloadNotice: String?

    private let client = DrivePublicLinkClient()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerSection
            DriveHairline(.horizontal)
            contentSection
            DriveHairline(.horizontal)
            footerSection
        }
        .frame(width: 540, minHeight: 340, maxHeight: 580)
        .background(DriveTheme.workspaceCanvas)
        .task(id: payload.spaceURI) {
            await loadEnvelope()
        }
    }

    private var headerSection: some View {
        HStack(alignment: .top, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                    .fill(Color.indigo.opacity(colorScheme == .dark ? 0.18 : 0.12))
                RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                    .strokeBorder(Color.indigo.opacity(0.28), lineWidth: 1)
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(DriveTheme.vaultIndigoGradient)
            }
            .frame(width: 36, height: 36)

            VStack(alignment: .leading, spacing: 2) {
                Text(manifest?.title ?? "Encrypted Share Link")
                    .font(.system(size: 17, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let manifest {
                    let sizeStr = ByteCountFormatter.string(fromByteCount: manifest.totalBytes, countStyle: .file)
                    let count = manifest.fileItems.count
                    Text("\(count) \(count == 1 ? "file" : "files") · \(sizeStr) · Zero-knowledge decrypted")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                } else {
                    Text(payload.spaceRef.spaceDID)
                        .font(DriveTheme.Typography.monoCaption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer(minLength: 8)

            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(.plain)
            .help("Close")
            .accessibilityLabel("Close")
        }
        .padding(.horizontal, 24)
        .padding(.top, 20)
        .padding(.bottom, 16)
    }

    @ViewBuilder
    private var contentSection: some View {
        if isLoading {
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.regular)
                Text("Fetching encrypted records from sender’s server…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(32)
        } else if isUnavailable {
            ContentUnavailableView(
                "Share Link Unavailable",
                systemImage: "link.badge.plus",
                description: Text("This link has been revoked or deleted by the sender and is no longer available on the server.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)
        } else if let expiredDate {
            ContentUnavailableView(
                "Share Link Expired",
                systemImage: "clock.badge.xmark",
                description: Text("This link expired on \(DrivePublicLinkExpiration.formatDate(expiredDate)). Ask the sender for a new link.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)
        } else if let loadError {
            ContentUnavailableView(
                "Cannot Open Share Link",
                systemImage: "exclamationmark.triangle",
                description: Text(loadError)
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)
        } else if let manifest {
            decryptedContentView(manifest)
        } else if envelope != nil && payload.isPasswordProtected {
            passwordPromptView
        }
    }

    private var passwordPromptView: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("This shared snapshot is password protected. Enter the password from the sender to decrypt it locally on this Mac.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Group {
                        if revealPassword {
                            TextField("Password", text: $passwordInput)
                        } else {
                            SecureField("Password", text: $passwordInput)
                        }
                    }
                    .textFieldStyle(.plain)
                    .font(DriveTheme.Typography.monoCallout)
                    .onSubmit { Task { await unlockWithPassword() } }

                    Button {
                        revealPassword.toggle()
                    } label: {
                        Image(systemName: revealPassword ? "eye.slash" : "eye")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: 36)
                .background(
                    DriveTheme.recessedFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency),
                    in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
                )

                Button(isUnlocking ? "Decrypting…" : "Unlock") {
                    Task { await unlockWithPassword() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(passwordInput.isEmpty || isUnlocking)
            }

            if let unlockError {
                Label(unlockError, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(DriveTheme.destructiveRed)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func decryptedContentView(_ manifest: DrivePublicLinkManifest) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let downloadNotice {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(DriveTheme.encryptedGreen)
                    Text(downloadNotice)
                        .font(.callout)
                    Spacer()
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 10)
                .background(
                    DriveTheme.bannerFill(
                        for: DriveTheme.encryptedGreen,
                        colorScheme: colorScheme,
                        contrast: contrast,
                        reduceTransparency: reduceTransparency
                    )
                )
                DriveHairline(.horizontal)
            }

            if let unlockError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(DriveTheme.destructiveRed)
                    Text(unlockError)
                        .font(.callout)
                        .foregroundStyle(DriveTheme.destructiveRed)
                    Spacer()
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 10)
                DriveHairline(.horizontal)
            }

            List(manifest.items) { item in
                HStack(spacing: 10) {
                    Image(systemName: item.isFolder ? "folder.fill" : "doc.fill")
                        .foregroundStyle(item.isFolder ? AnyShapeStyle(DriveTheme.folderCyanGradient) : AnyShapeStyle(Color.secondary))
                        .frame(width: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.path)
                            .font(.body)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if !item.isFolder {
                            Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                    Spacer()
                    if !item.isFolder {
                        if downloadingItemID == item.id {
                            ProgressView().controlSize(.small)
                        } else {
                            Button("Save…", systemImage: "square.and.arrow.down") {
                                Task { await saveSingleItem(item) }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(downloadingItemID != nil)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .listStyle(.inset)
        }
    }

    private var footerSection: some View {
        HStack {
            if let exp = envelope?.expirationDate {
                Text("Expires \(DrivePublicLinkExpiration.formatDate(exp))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            } else if manifest != nil {
                Text("Decrypted locally on this Mac")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let manifest, !manifest.fileItems.isEmpty {
                Button("Save All to Finder…") {
                    Task { await saveAllItems(manifest) }
                }
                .buttonStyle(.bordered)
                .disabled(downloadingItemID != nil)
            }
            Button("Done") {
                onDismiss()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
        .background(DriveTheme.footerFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))
    }

    // MARK: - Actions

    @MainActor
    private func loadEnvelope() async {
        isLoading = true
        loadError = nil
        isUnavailable = false
        expiredDate = nil
        unlockError = nil
        defer { isLoading = false }

        do {
            let (resolvedPDS, fetchedEnvelope) = try await client.fetchEnvelope(for: payload)
            pdsURL = resolvedPDS
            envelope = fetchedEnvelope

            if let exp = fetchedEnvelope.expirationDate, Date() >= exp {
                expiredDate = exp
                return
            }

            if !payload.isPasswordProtected {
                let (key, opened) = try client.decryptManifest(
                    envelope: fetchedEnvelope,
                    payload: payload,
                    password: nil
                )
                contentKey = key
                manifest = opened
            }
        } catch DrivePublicLinkError.unavailable {
            isUnavailable = true
        } catch DrivePublicLinkError.expired(let date) {
            expiredDate = date
        } catch {
            loadError = error.localizedDescription
        }
    }

    @MainActor
    private func unlockWithPassword() async {
        guard let envelope else { return }
        isUnlocking = true
        unlockError = nil
        defer { isUnlocking = false }

        let pwd = passwordInput
        let linkPayload = payload
        let linkClient = client

        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try linkClient.decryptManifest(envelope: envelope, payload: linkPayload, password: pwd)
            }.value
            contentKey = result.contentKey
            manifest = result.manifest
        } catch DrivePublicLinkError.expired(let date) {
            expiredDate = date
        } catch {
            unlockError = error.localizedDescription
        }
    }

    @MainActor
    private func saveSingleItem(_ item: DrivePublicLinkManifestItem) async {
        guard let pdsURL, let contentKey else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = item.name
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        downloadingItemID = item.id
        unlockError = nil
        downloadNotice = nil
        defer { downloadingItemID = nil }

        do {
            let data = try await client.downloadItem(item, pdsURL: pdsURL, payload: payload, contentKey: contentKey)
            try data.write(to: destination, options: .atomic)
            downloadNotice = "Saved “\(item.name)” to \(destination.deletingLastPathComponent().lastPathComponent)."
        } catch {
            unlockError = error.localizedDescription
        }
    }

    @MainActor
    private func saveAllItems(_ manifest: DrivePublicLinkManifest) async {
        guard let pdsURL, let contentKey else { return }
        guard let directory = DrivePanels.directory("Save Here") else { return }

        downloadingItemID = "all"
        unlockError = nil
        downloadNotice = nil
        defer { downloadingItemID = nil }

        do {
            let fm = FileManager.default
            var savedCount = 0
            for item in manifest.items {
                let safeComponents = item.path
                    .split(separator: "/")
                    .map(String.init)
                    .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
                guard !safeComponents.isEmpty else { continue }
                let target = safeComponents.reduce(directory) { $0.appendingPathComponent($1) }
                if item.isFolder {
                    try fm.createDirectory(at: target, withIntermediateDirectories: true)
                } else {
                    try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    let data = try await client.downloadItem(item, pdsURL: pdsURL, payload: payload, contentKey: contentKey)
                    try data.write(to: target, options: .atomic)
                    savedCount += 1
                }
            }
            downloadNotice = "Saved \(savedCount) \(savedCount == 1 ? "file" : "files") to \(directory.lastPathComponent)."
        } catch {
            unlockError = error.localizedDescription
        }
    }
}
