import SwiftUI

struct DriveEncryptionSheet: View {
    @Bindable var model: DriveBrowser
    @State private var descriptor: DriveSpaceVaultDescriptor?
    @State private var revealedCode: String?
    @State private var pendingCode: String?
    @State private var confirmedSaved = false
    @State private var confirmingLock = false
    @State private var hasPendingEdits = false

    @discardableResult
    nonisolated static func copyRecoveryCode(
        _ code: String,
        clearAfter: TimeInterval = SecurePasteboard.defaultClearDelay,
        pasteboard: any PasteboardWriting = AppKitPasteboard(),
        schedule: SecurePasteboard.Scheduler = SecurePasteboard.defaultScheduler
    ) -> Int? {
        SecurePasteboard.copySecret(
            code,
            clearAfter: clearAfter,
            pasteboard: pasteboard,
            schedule: schedule
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(
                model.isEncrypted ? "Labyrinth Encryption Active" : "Encrypt My Drive with Labyrinth",
                systemImage: model.isEncrypted ? "lock.shield.fill" : "lock.shield"
            )
            .font(.title2.bold())
            .foregroundStyle(model.isEncrypted ? Color.green : Color.primary)

            if model.isEncrypted {
                activeView
            } else {
                upgradeView
            }

            if let error = model.problem {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }

            HStack {
                if let busy = model.busy {
                    ProgressView(busy).controlSize(.small)
                }
                Spacer()
                Button("Done") { model.dialog = nil }
                    .keyboardShortcut(model.isEncrypted ? .defaultAction : .cancelAction)
                    .disabled(model.busy != nil)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(24)
        .frame(width: 490)
        .interactiveDismissDisabled(model.busy != nil)
        .task {
            descriptor = try? await model.spaceStorage?.encryptionDescriptor()
        }
        .onDisappear {
            revealedCode = nil
            pendingCode = nil
        }
        .alert(
            hasPendingEdits
                ? "Unsynced changes on this Mac"
                : (model.teamDrive != nil ? "Lock Team Drive on this Mac?" : "Lock My Drive on this Mac?"),
            isPresented: $confirmingLock
        ) {
            if hasPendingEdits {
                Button("Sync Now") {
                    if model.offlineStatus != nil {
                        model.sync()
                    } else {
                        model.dialog = nil
                        Task { await model.load(synchronize: true) }
                    }
                }
                Button("Discard Edits & Lock", role: .destructive) {
                    Task { _ = await model.lockVaultLocally(discardingPendingEdits: true) }
                }
                Button("Cancel", role: .cancel) {}
            } else {
                Button("Lock on This Mac", role: .destructive) {
                    Task { _ = await model.lockVaultLocally() }
                }
                Button("Cancel", role: .cancel) {}
            }
        } message: {
            if hasPendingEdits {
                Text(model.teamDrive != nil
                     ? "You have local edits that haven’t synced to this Team Shared Drive yet. Locking permanently removes the local offline copy, cached previews, Finder cache, and recovery code from this Mac, discarding unsynced edits. Sync first to keep your changes, or discard them to lock now. Your encrypted files on the server stay intact."
                     : "You have local edits that haven’t synced to your personal Space yet. Locking permanently removes the local offline copy, cached previews, Finder cache, and recovery code from this Mac, discarding unsynced edits. Sync first to keep your changes, or discard them to lock now. Your encrypted files on the server stay intact.")
            } else {
                Text("This removes the recovery code from this Mac’s Keychain and permanently deletes the local offline copy, cached previews, and Finder cache from this Mac. Background Finder sync pauses until you enter your 40-character Labyrinth recovery code again. Your encrypted files stay on the server.")
            }
        }
    }

    @ViewBuilder
    private var activeView: some View {
        Text(model.teamDrive != nil
             ? "Every file, folder name, version history entry, and catalog revision stored in this Team Shared Drive is encrypted on this Mac before upload using Labyrinth Storage v3. Access policy is governed by the Atmosphere Group (`org.atgrp.policy`) while ciphertext keys stay local."
             : "Every file, folder name, version history entry, and catalog revision stored in your personal Space is encrypted on this Mac before upload using Labyrinth v1.1 (AES-256-DNDK-GCM) with keyed record identifiers.")
            .foregroundStyle(.secondary)

        if let encrypted = model.encryptedStorage {
            VStack(alignment: .leading, spacing: 6) {
                LabeledContent("Suite", value: model.teamDrive != nil ? "Labyrinth Storage v3" : DriveSpaceVaultDescriptor.suiteName)
                if let team = model.teamDrive {
                    LabeledContent("Group Authority") {
                        Text(team.groupDID)
                            .font(.caption.monospaced())
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                }
                LabeledContent("Space") {
                    Text(encrypted.spaceURI)
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                if let descriptor {
                    LabeledContent("Salt fingerprint") {
                        Text(String(descriptor.saltHex.prefix(16)) + "…")
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
            }
            .font(.callout)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
        }

        if model.teamDrive == nil {
            Text("Shared copies created with Share a Copy are separate restricted Spaces and remain readable by their hosting server.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }

        Divider()

        if let revealedCode {
            VStack(alignment: .leading, spacing: 8) {
                Text("Recovery code (keep this somewhere separate and safe):")
                    .font(.callout.weight(.medium))
                Text(revealedCode)
                    .font(.body.monospaced())
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
                    .textSelection(.enabled)
                HStack {
                    Button("Copy Code", systemImage: "doc.on.doc") {
                        _ = Self.copyRecoveryCode(revealedCode)
                    }
                    Button("Hide Code") {
                        self.revealedCode = nil
                    }
                }
            }
        } else {
            HStack {
                Button("Reveal Recovery Code", systemImage: "key") {
                    Task {
                        revealedCode = await model.storedRecoveryCode()
                    }
                }
                Spacer()
                Button("Lock on This Mac…", systemImage: "lock", role: .destructive) {
                    Task {
                        hasPendingEdits = await model.hasPendingOfflineEdits()
                        confirmingLock = true
                    }
                }
                .disabled(model.busy != nil)
            }
        }
    }

    @ViewBuilder
    private var upgradeView: some View {
        Text("Encrypt your personal Space end-to-end using Labyrinth so your hosting server can only see ciphertext sizes and opaque record keys — never filenames, folder names, or file contents.")

        Text("Important: Upgrading encrypts the new revision and all future edits. Earlier plaintext records that were already written to your Space may still remain on the server.")
            .font(.callout)
            .foregroundStyle(.orange)

        if let pendingCode {
            VStack(alignment: .leading, spacing: 10) {
                Text("Save your 40-character recovery code before encrypting:")
                    .font(.callout.weight(.semibold))
                Text(pendingCode)
                    .font(.body.monospaced())
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
                    .textSelection(.enabled)
                HStack {
                    Button("Copy Code", systemImage: "doc.on.doc") {
                        _ = Self.copyRecoveryCode(pendingCode)
                    }
                    Spacer()
                }
                Toggle("I have saved this 40-character recovery code somewhere safe", isOn: $confirmedSaved)
                HStack {
                    Spacer()
                    Button("Encrypt My Drive") {
                        model.upgradeToEncrypted(recoveryCode: pendingCode)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!confirmedSaved || model.busy != nil)
                }
            }
        } else {
            Button("Generate Recovery Code & Upgrade") {
                do {
                    pendingCode = try DriveSpaceCipher.generateRecoveryCode()
                    confirmedSaved = false
                } catch {
                    model.problem = DriveBrowser.describe(error)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.busy != nil || model.spaceStorage == nil)
        }
    }
}
