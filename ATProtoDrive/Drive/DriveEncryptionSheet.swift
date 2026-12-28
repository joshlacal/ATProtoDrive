import SwiftUI

struct DriveEncryptionSheet: View {
    private enum VerificationStatus: Equatable {
        case matched
        case mismatch
        case unavailable
    }

    @Bindable var model: DriveBrowser
    var authenticator: any DeviceOwnerAuthenticating = LocalAuthenticationDeviceOwnerAuthenticator()
    var revealTimeout: Duration = .seconds(60)

    @State private var descriptor: DriveSpaceVaultDescriptor?
    @State private var hasStoredKeychainCode = false
    @State private var revealedCode: String?
    @State private var revealAuthMethod: DeviceOwnerAuthenticationMethod?
    @State private var revealAutoHideTask: Task<Void, Never>?
    @State private var authNotice: String?
    @State private var isAuthenticating = false
    @State private var showingVerify = false
    @State private var verifyCode = LabyrinthRecoveryCode()
    @State private var verifyValidationMessage: String?
    @State private var verificationStatus: VerificationStatus?
    @State private var pendingCode: LabyrinthRecoveryCode?
    @State private var pendingChallenge: LabyrinthRecoveryVerificationChallenge?
    @State private var pendingFirstAnswer = ""
    @State private var pendingSecondAnswer = ""
    @State private var pendingHasRecordedCard = false
    @State private var rotationCode: LabyrinthRecoveryCode?
    @State private var rotationChallenge: LabyrinthRecoveryVerificationChallenge?
    @State private var rotationFirstAnswer = ""
    @State private var rotationSecondAnswer = ""
    @State private var rotationHasRecordedCard = false
    @State private var rotationAuthMethod: DeviceOwnerAuthenticationMethod?
    @State private var isCommittingRotation = false
    @State private var rotationCompleted = false
    @State private var confirmingLock = false
    @State private var hasPendingEdits = false

    private var isRotating: Bool {
        rotationCode != nil && rotationChallenge != nil
    }

    private var canRotateRecoveryCode: Bool {
        model.isEncrypted && model.spaceStorage != nil && model.teamDrive == nil && hasStoredKeychainCode
    }

    private var canCommitUpgrade: Bool {
        guard let challenge = pendingChallenge, pendingCode != nil else { return false }
        return pendingHasRecordedCard
            && challenge.isSatisfied(first: pendingFirstAnswer, second: pendingSecondAnswer)
            && model.busy == nil
    }

    private var canCommitRotation: Bool {
        guard let challenge = rotationChallenge, rotationCode != nil else { return false }
        return rotationHasRecordedCard
            && challenge.isSatisfied(first: rotationFirstAnswer, second: rotationSecondAnswer)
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

            if let authNotice {
                Label(authNotice, systemImage: "exclamationmark.shield")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let error = model.problem {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }

            if let busy = model.busy {
                if let id = model.job, let record = model.queue.job(id: id), let total = record.totalBytes, total > 0 {
                    ProgressView(busy, value: Double(record.bytesCompleted), total: Double(total))
                } else {
                    ProgressView(busy).controlSize(.small)
                }
            }

            HStack {
                if isRotating {
                    Button("Cancel Rotation") {
                        clearRotationBuffers()
                        authNotice = nil
                    }
                    .disabled(model.busy != nil)
                }
                Spacer()
                Button("Done") { model.dialog = nil }
                    .keyboardShortcut(model.isEncrypted && !isRotating ? .defaultAction : .cancelAction)
                    .disabled(model.busy != nil)
                if isRotating, let rotationCode {
                    Button("Rotate & Re-encrypt") {
                        authNotice = nil
                        isCommittingRotation = true
                        model.rotateRecoveryCode(to: rotationCode.canonicalV2Code)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canCommitRotation)
                }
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
        .onChange(of: model.busy) { oldBusy, newBusy in
            if oldBusy != nil && newBusy == nil && isCommittingRotation {
                isCommittingRotation = false
                if model.problem == nil {
                    clearRotationBuffers()
                    rotationCompleted = true
                    Task {
                        descriptor = try? await model.spaceStorage?.encryptionDescriptor()
                        await refreshStoredKeychainStatus()
                    }
                }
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

    private func hideRevealedCode() {
        revealAutoHideTask?.cancel()
        revealAutoHideTask = nil
        revealedCode = nil
        revealAuthMethod = nil
    }

    private func scheduleRevealAutoHide() {
        revealAutoHideTask?.cancel()
        let timeout = revealTimeout
        revealAutoHideTask = Task {
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            revealedCode = nil
            revealAuthMethod = nil
            revealAutoHideTask = nil
        }
    }

    private func authenticateAndRevealRecoveryCode() async {
        guard !isAuthenticating else { return }
        isAuthenticating = true
        defer { isAuthenticating = false }
        model.problem = nil
        authNotice = nil
        rotationCompleted = false
        do {
            let outcome = try await DriveRecoveryAuthGate.revealSecret(
                using: authenticator,
                reason: "reveal your Labyrinth recovery code",
                fetchSecret: { try await model.storedRecoveryCode() }
            )
            switch outcome {
            case .revealed(let secret, let method):
                revealedCode = secret
                revealAuthMethod = method
                showingVerify = false
                verifyCode.clear()
                verifyValidationMessage = nil
                verificationStatus = nil
                clearRotationBuffers()
                scheduleRevealAutoHide()
            case .unavailable(let message):
                hideRevealedCode()
                authNotice = message
            case .denied(let message):
                hideRevealedCode()
                authNotice = message
            }
        } catch {
            hideRevealedCode()
            model.problem = DriveBrowser.describe(error)
        }
    }

    private func authenticateAndStartRotation() async {
        guard !isAuthenticating, canRotateRecoveryCode else { return }
        isAuthenticating = true
        defer { isAuthenticating = false }
        model.problem = nil
        authNotice = nil
        rotationCompleted = false

        let outcome = await DriveRecoveryAuthGate.authorizeAction(
            using: authenticator,
            reason: "rotate your Labyrinth recovery code"
        )
        switch outcome {
        case .authorized(let method):
            do {
                let raw = try DriveSpaceCipher.generateRecoveryCode()
                guard let parsed = LabyrinthRecoveryCode.parse(raw),
                      let challenge = LabyrinthRecoveryVerificationChallenge(code: parsed)
                else {
                    model.problem = DriveBrowser.describe(DriveError.invalidCode)
                    return
                }
                hideRevealedCode()
                showingVerify = false
                verifyCode.clear()
                verifyValidationMessage = nil
                verificationStatus = nil
                rotationCode = parsed
                rotationChallenge = challenge
                rotationFirstAnswer = ""
                rotationSecondAnswer = ""
                rotationHasRecordedCard = false
                rotationAuthMethod = method
            } catch {
                model.problem = DriveBrowser.describe(error)
            }
        case .denied(let message):
            authNotice = message
        }
    }

    private func clearAllTransientBuffers() {
        hideRevealedCode()
        authNotice = nil
        showingVerify = false
        verifyCode.clear()
        verifyValidationMessage = nil
        verificationStatus = nil
        clearPendingUpgradeBuffers()
        clearRotationBuffers()
    }

    private func clearPendingUpgradeBuffers() {
        pendingCode = nil
        pendingChallenge = nil
        pendingFirstAnswer = ""
        pendingSecondAnswer = ""
        pendingHasRecordedCard = false
    }

    private func clearRotationBuffers() {
        rotationCode = nil
        rotationChallenge = nil
        rotationFirstAnswer = ""
        rotationSecondAnswer = ""
        rotationHasRecordedCard = false
        rotationAuthMethod = nil
        isCommittingRotation = false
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
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
        }

        if model.teamDrive == nil && !isRotating {
            Text("Shared copies created with Share a Copy are separate restricted Spaces and remain readable by their hosting server.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }

        if rotationCompleted && !isRotating {
            Label(
                "Recovery code rotated. Your old recovery code is no longer valid — other Macs will need the new code to unlock.",
                systemImage: "checkmark.circle.fill"
            )
            .font(.callout)
            .foregroundStyle(.green)
            .fixedSize(horizontal: false, vertical: true)
        }

        Divider()

        if let rotationCode, let rotationChallenge {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Rotate Recovery Code")
                        .font(.headline)
                    Spacer()
                    if let method = rotationAuthMethod {
                        Label(method.verifiedLabel, systemImage: method.symbolName)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.green)
                    }
                }

                LabyrinthRecoveryCardView(
                    code: rotationCode,
                    challenge: rotationChallenge,
                    accountHandle: model.account?.handle,
                    spaceURI: model.spaceStorage?.spaceURI,
                    firstAnswer: $rotationFirstAnswer,
                    secondAnswer: $rotationSecondAnswer,
                    hasRecordedCard: $rotationHasRecordedCard,
                    disabled: model.busy != nil
                )

                Text("Rotating re-encrypts active Space blocks and invalidates the old recovery code on other Macs.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else if let revealedCode {
            let displayCode = LabyrinthRecoveryCode.parse(revealedCode)?.groupedHyphenated ?? revealedCode
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Recovery code (auto-hides after 60 seconds):")
                        .font(.callout.weight(.medium))
                    Spacer()
                    if let method = revealAuthMethod {
                        Label(method.verifiedLabel, systemImage: method.symbolName)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.green)
                    }
                }
                Text(displayCode)
                    .font(.body.monospaced())
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
                    .textSelection(.enabled)
                    .privacySensitive()
                HStack {
                    Button("Copy Code", systemImage: "doc.on.doc") {
                        _ = Self.copyRecoveryCode(displayCode)
                    }
                    Button("Hide Code") {
                        hideRevealedCode()
                    }
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Button("Reveal Recovery Code", systemImage: "key") {
                        Task { await authenticateAndRevealRecoveryCode() }
                    }
                    .disabled(isAuthenticating || model.busy != nil || !hasStoredKeychainCode)

                    Button(
                        showingVerify ? "Hide Verify" : "Verify Saved Code",
                        systemImage: "checkmark.shield"
                    ) {
                        authNotice = nil
                        showingVerify.toggle()
                        if !showingVerify {
                            verifyCode.clear()
                            verifyValidationMessage = nil
                            verificationStatus = nil
                        }
                    }
                    .disabled(descriptor == nil)

                    Spacer()
                }

                HStack(spacing: 10) {
                    if canRotateRecoveryCode {
                        Button("Rotate Recovery Code", systemImage: "arrow.triangle.2.circlepath") {
                            Task { await authenticateAndStartRotation() }
                        }
                        .disabled(isAuthenticating || model.busy != nil)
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

        if showingVerify && revealedCode == nil && !isRotating {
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
