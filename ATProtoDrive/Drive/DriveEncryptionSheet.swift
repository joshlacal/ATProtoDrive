import AppKit
import SwiftUI

struct DriveEncryptionSheet: View {
    private enum VerificationStatus: Equatable {
        case matched
        case mismatch
        case unavailable
    }

    @Bindable var model: DriveBrowser
    @State private var descriptor: DriveSpaceVaultDescriptor?
    @State private var hasStoredKeychainCode = false
    @State private var revealedCode: String?
    @State private var copyFeedback = DriveCodeCopyFeedback()
    @State private var showingVerify = false
    @State private var verifyCode = LabyrinthRecoveryCode()
    @State private var verifyValidationMessage: String?
    @State private var verificationStatus: VerificationStatus?
    @State private var pendingCode: LabyrinthRecoveryCode?
    @State private var pendingChallenge: LabyrinthRecoveryVerificationChallenge?
    @State private var pendingFirstAnswer = ""
    @State private var pendingSecondAnswer = ""
    @State private var pendingHasRecordedCard = false
    @State private var confirmingLock = false
    @State private var hasPendingEdits = false

    private var canCommitUpgrade: Bool {
        guard let challenge = pendingChallenge, pendingCode != nil else { return false }
        return pendingHasRecordedCard
            && challenge.isSatisfied(first: pendingFirstAnswer, second: pendingSecondAnswer)
            && model.busy == nil
    }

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
            await refreshStoredKeychainStatus()
        }
        .onChange(of: model.isEncrypted) { _, encrypted in
            if encrypted {
                clearPendingUpgradeBuffers()
                Task { await refreshStoredKeychainStatus() }
            }
        }
        .onDisappear {
            clearAllTransientBuffers()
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

    private func refreshStoredKeychainStatus() async {
        do {
            hasStoredKeychainCode = try await model.storedRecoveryCode() != nil
        } catch {
            hasStoredKeychainCode = false
            model.problem = DriveBrowser.describe(error)
        }
    }

    private func clearAllTransientBuffers() {
        revealedCode = nil
        copyFeedback = DriveCodeCopyFeedback()
        showingVerify = false
        verifyCode.clear()
        verifyValidationMessage = nil
        verificationStatus = nil
        clearPendingUpgradeBuffers()
    }

    private func clearPendingUpgradeBuffers() {
        pendingCode = nil
        pendingChallenge = nil
        pendingFirstAnswer = ""
        pendingSecondAnswer = ""
        pendingHasRecordedCard = false
    }

    private func verifySavedCode() {
        guard verifyCode.isValid else { return }
        guard let descriptor, let spaceURI = model.spaceStorage?.spaceURI, !spaceURI.isEmpty else {
            verificationStatus = .unavailable
            return
        }
        do {
            try DriveSpaceCipher.verify(
                descriptor: descriptor,
                spaceURI: spaceURI,
                recoveryCode: verifyCode.canonicalV2Code
            )
            verificationStatus = .matched
            verifyValidationMessage = nil
        } catch {
            verificationStatus = .mismatch
        }
    }

    private func importCodeForVerification() {
        guard let result = LabyrinthRecoveryFileImporter.importRecoveryCode() else { return }
        switch result {
        case .success(let parsed):
            verifyCode = parsed
            verifyValidationMessage = nil
            verificationStatus = nil
        case .failure(let error):
            verifyValidationMessage = error.message
        }
    }

    @ViewBuilder
    private var activeView: some View {
        Text(model.teamDrive != nil
             ? "Every file, folder name, version history entry, and catalog revision stored in this Team Shared Drive is encrypted on this Mac before upload using Labyrinth Storage v3. Access policy is governed by the Atmosphere Group (`org.atgrp.policy`) while ciphertext keys stay local."
             : "Every file, folder name, version history entry, and catalog revision stored in your personal Space is encrypted on this Mac before upload using Labyrinth v1.1 (AES-256-DNDK-GCM) with keyed record identifiers.")
            .foregroundStyle(.secondary)

        if let space = model.cloud {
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
                    Text(space.spaceURI)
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
                LabeledContent("Keychain") {
                    Text(hasStoredKeychainCode ? "Unlocked on this Mac" : "Locked on this Mac")
                        .foregroundStyle(hasStoredKeychainCode ? Color.green : Color.secondary)
                }
            }
            .font(.callout)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        if model.teamDrive == nil {
            Text("Shared copies created with Share a Copy are separate restricted Spaces and remain readable by their hosting server.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }

        Divider()

        if let revealedCode {
            let displayCode = LabyrinthRecoveryCode.parse(revealedCode)?.groupedHyphenated ?? revealedCode
            VStack(alignment: .leading, spacing: 8) {
                Text("Recovery code (keep this somewhere separate and safe):")
                    .font(.callout.weight(.medium))
                Text(displayCode)
                    .font(.body.monospaced())
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DriveTheme.inputSurface, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                    .overlay(
                        RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                            .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
                    )
                    .textSelection(.enabled)
                    .privacySensitive()
                HStack {
                    Button(
                        copyFeedback.generation == nil ? "Copy Code" : "Copied",
                        systemImage: copyFeedback.generation == nil ? "doc.on.doc" : "checkmark"
                    ) {
                        let generation = Self.copyRecoveryCode(displayCode)
                        copyFeedback.record(generation)
                    }
                    .task(id: copyFeedback.generation) {
                        guard let generation = copyFeedback.generation else { return }
                        while copyFeedback.generation == generation {
                            do { try await Task.sleep(for: .seconds(1)) } catch { return }
                            copyFeedback.refresh(observing: generation, current: NSPasteboard.general.changeCount)
                        }
                    }
                    Button("Hide Code") {
                        self.revealedCode = nil
                        self.copyFeedback = DriveCodeCopyFeedback()
                    }
                }
                if copyFeedback.generation != nil {
                    Text("Drive clears the copied code from the clipboard after \(DriveCodeCopyFeedback.lifetime) seconds.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } else {
            HStack(spacing: 10) {
                Button("Reveal Recovery Code", systemImage: "key") {
                    Task {
                        do {
                            model.problem = nil
                            if let storedCode = try await model.storedRecoveryCode() {
                                revealedCode = storedCode
                                copyFeedback = DriveCodeCopyFeedback()
                                showingVerify = false
                                verifyCode.clear()
                                verificationStatus = nil
                            } else {
                                hasStoredKeychainCode = false
                                revealedCode = nil
                                model.problem = "No recovery code is stored in this Mac’s Keychain."
                            }
                        } catch {
                            model.problem = DriveBrowser.describe(error)
                        }
                    }
                }
                .disabled(!hasStoredKeychainCode || model.busy != nil)
                Button(
                    showingVerify ? "Hide Verify" : "Verify Saved Code",
                    systemImage: "checkmark.shield"
                ) {
                    showingVerify.toggle()
                    if !showingVerify {
                        verifyCode.clear()
                        verifyValidationMessage = nil
                        verificationStatus = nil
                    }
                }
                .disabled(descriptor == nil)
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

        if showingVerify && revealedCode == nil {
            VStack(alignment: .leading, spacing: 10) {
                Text("Test a saved recovery code against this vault without locking My Drive on this Mac.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                LabyrinthRecoveryCodeField(
                    code: $verifyCode,
                    validationMessage: $verifyValidationMessage,
                    disabled: model.busy != nil,
                    autoFocus: true,
                    onSubmitComplete: verifySavedCode
                )
                .onChange(of: verifyCode) { _, _ in
                    verificationStatus = nil
                }

                if let verificationStatus {
                    switch verificationStatus {
                    case .matched:
                        Label("Recovery code matches this My Drive vault.", systemImage: "checkmark.circle.fill")
                            .font(.callout)
                            .foregroundStyle(.green)
                    case .mismatch:
                        Label("That recovery code does not match this My Drive vault.", systemImage: "xmark.circle.fill")
                            .font(.callout)
                            .foregroundStyle(.red)
                    case .unavailable:
                        Label("Vault descriptor is not loaded yet. Try reopening this sheet.", systemImage: "exclamationmark.triangle")
                            .font(.callout)
                            .foregroundStyle(.orange)
                    }
                }

                HStack {
                    Button("Import Recovery File") {
                        importCodeForVerification()
                    }
                    Spacer()
                    Button("Verify Recovery Code") {
                        verifySavedCode()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!verifyCode.isValid || descriptor == nil)
                }
            }
            .padding(.top, 2)
        }
    }

    @ViewBuilder
    private var upgradeView: some View {
        Text("Encrypt your personal Space end-to-end using Labyrinth so your hosting server can only see ciphertext sizes and opaque record keys — never filenames, folder names, or file contents.")

        Text("Important: Upgrading encrypts the new revision and all future edits. Earlier plaintext records that were already written to your Space may still remain on the server.")
            .font(.callout)
            .foregroundStyle(.orange)

        if let pendingCode, let pendingChallenge {
            VStack(alignment: .leading, spacing: 12) {
                LabyrinthRecoveryCardView(
                    code: pendingCode,
                    challenge: pendingChallenge,
                    accountHandle: model.account?.handle,
                    spaceURI: model.spaceStorage?.spaceURI,
                    firstAnswer: $pendingFirstAnswer,
                    secondAnswer: $pendingSecondAnswer,
                    hasRecordedCard: $pendingHasRecordedCard,
                    disabled: model.busy != nil
                )
                HStack {
                    Spacer()
                    Button("Encrypt My Drive") {
                        let canonical = pendingCode.canonicalV2Code
                        model.upgradeToEncrypted(recoveryCode: canonical)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canCommitUpgrade)
                }
            }
        } else {
            Button("Generate Recovery Code & Upgrade") {
                do {
                    let raw = try DriveSpaceCipher.generateRecoveryCode()
                    guard let parsed = LabyrinthRecoveryCode.parse(raw),
                          let challenge = LabyrinthRecoveryVerificationChallenge(code: parsed)
                    else {
                        model.problem = DriveBrowser.describe(DriveError.invalidCode)
                        return
                    }
                    pendingCode = parsed
                    pendingChallenge = challenge
                    pendingFirstAnswer = ""
                    pendingSecondAnswer = ""
                    pendingHasRecordedCard = false
                } catch {
                    model.problem = DriveBrowser.describe(error)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.busy != nil || model.spaceStorage == nil)
        }
    }
}
