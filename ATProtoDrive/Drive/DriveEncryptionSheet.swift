import SwiftUI

struct DriveEncryptionSheet: View {
    private enum VerificationStatus: Equatable {
        case matched
        case mismatch
        case unavailable
    }

    @Bindable var model: DriveBrowser
    var authenticator: any DeviceOwnerAuthenticating = LocalDeviceOwnerAuthenticator()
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
    @State private var copiedField: String?

    private var vaultName: String {
        model.teamDrive?.displayTitle ?? "My Drive"
    }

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
        VStack(spacing: 0) {
            sheetHeader
                .padding(.horizontal, 22)
                .padding(.top, 20)
                .padding(.bottom, 14)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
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
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.callout)
                                .foregroundStyle(DriveTheme.destructiveRed)
                                .padding(.top, 1)
                            Text(error)
                                .font(.callout)
                                .foregroundStyle(DriveTheme.destructiveRed)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(DriveTheme.destructiveRed.opacity(0.09), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                        .overlay(
                            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                                .strokeBorder(DriveTheme.destructiveRed.opacity(0.28), lineWidth: 1)
                        )
                    }
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 16)
            }
            .frame(maxHeight: 540)

            Divider()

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
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
        }
        .frame(width: 460)
        .background(DriveTheme.workspaceCanvas)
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

    private var sheetHeader: some View {
        HStack(spacing: 14) {
            LabyrinthVaultEmblem(
                systemImage: model.isEncrypted ? "lock.shield.fill" : "lock.shield",
                accent: model.isEncrypted ? .indigo : .accentColor,
                size: 44
            )
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(model.isEncrypted ? "Labyrinth Vault" : "Encrypt \(vaultName)")
                        .font(.title2.bold())
                    Text(model.isEncrypted ? "Active" : "Unencrypted")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(model.isEncrypted ? DriveTheme.encryptedGreen : DriveTheme.conflictAmber)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            (model.isEncrypted ? DriveTheme.encryptedGreen : DriveTheme.conflictAmber).opacity(0.14),
                            in: Capsule()
                        )
                }
                Text(
                    model.teamDrive != nil
                        ? "\(vaultName) · Labyrinth Storage v3"
                        : (model.account?.handle ?? "Personal Space")
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer(minLength: 0)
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
        copiedField = nil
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

    private func copyMetadata(_ value: String, field: String) {
        guard PasteboardHelper.copyString(value) else { return }
        copiedField = field
        Task {
            try? await Task.sleep(for: .seconds(1.8))
            if copiedField == field {
                copiedField = nil
            }
        }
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
        LabyrinthTrustSummaryCard(isTeamDrive: model.teamDrive != nil, compact: true)

        if let space = model.cloud {
            VStack(spacing: 0) {
                metadataRow("Cipher Suite") {
                    Text(model.teamDrive != nil ? "Labyrinth Storage v3" : DriveSpaceVaultDescriptor.suiteName)
                        .font(.callout)
                }
                if let team = model.teamDrive {
                    Divider()
                    metadataRow("Group Authority") {
                        copyableMonospaceValue(team.groupDID, field: "groupDID")
                    }
                }
                Divider()
                metadataRow("Space") {
                    copyableMonospaceValue(space.spaceURI, field: "spaceURI")
                }
                if let descriptor {
                    Divider()
                    metadataRow("Salt Fingerprint") {
                        Text(String(descriptor.saltHex.prefix(16)) + "…")
                            .font(.system(.caption, design: .monospaced))
                            .monospacedDigit()
                            .textSelection(.enabled)
                    }
                }
                Divider()
                metadataRow("This Mac Keychain") {
                    Label(
                        hasStoredKeychainCode ? "Unlocked on this Mac" : "Locked on this Mac",
                        systemImage: hasStoredKeychainCode ? "checkmark.circle.fill" : "lock.fill"
                    )
                    .font(.callout.weight(.medium))
                    .foregroundStyle(hasStoredKeychainCode ? DriveTheme.encryptedGreen : .secondary)
                }
            }
            .padding(.horizontal, 12)
            .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
            .overlay(
                RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                    .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
            )
        }

        if model.teamDrive == nil && !isRotating {
            Text("Shared copies created with Share a Copy are separate restricted Spaces and remain readable by their hosting server.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        if rotationCompleted && !isRotating {
            Label(
                "Recovery code rotated. Your old recovery code is no longer valid — other Macs will need the new code to unlock.",
                systemImage: "checkmark.circle.fill"
            )
            .font(.callout)
            .foregroundStyle(DriveTheme.encryptedGreen)
            .fixedSize(horizontal: false, vertical: true)
        }

        if let rotationCode, let rotationChallenge {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Rotate Recovery Code")
                        .font(.headline)
                    Spacer()
                    if let method = rotationAuthMethod {
                        Label(method.verifiedLabel, systemImage: method.symbolName)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(DriveTheme.encryptedGreen)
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
            VStack(alignment: .leading, spacing: 6) {
                if let method = revealAuthMethod {
                    HStack {
                        Spacer()
                        Label(method.verifiedLabel, systemImage: method.symbolName)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(DriveTheme.encryptedGreen)
                    }
                }
                LabyrinthRevealedCodeCard(
                    rawCode: revealedCode,
                    accountHandle: model.teamDrive?.groupHandle ?? model.account?.handle,
                    spaceURI: model.spaceStorage?.spaceURI,
                    title: "Recovery code (auto-hides after 60 seconds):",
                    onHide: { hideRevealedCode() }
                )
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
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

                    Spacer(minLength: 4)
                }

                HStack(spacing: 8) {
                    if canRotateRecoveryCode {
                        Button("Rotate Recovery Code", systemImage: "arrow.triangle.2.circlepath") {
                            Task { await authenticateAndStartRotation() }
                        }
                        .disabled(isAuthenticating || model.busy != nil)
                    }
                    Spacer(minLength: 4)
                    Button("Lock on This Mac…", systemImage: "lock", role: .destructive) {
                        Task {
                            hasPendingEdits = await model.hasPendingOfflineEdits()
                            confirmingLock = true
                        }
                    }
                    .disabled(model.busy != nil)
                    .help("Lock \(vaultName) on this Mac")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }

        if showingVerify && revealedCode == nil && !isRotating {
            VStack(alignment: .leading, spacing: 10) {
                Text("Test a saved recovery code against this vault without locking \(vaultName) on this Mac.")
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
                        Label("Recovery code matches this \(vaultName) vault.", systemImage: "checkmark.circle.fill")
                            .font(.callout)
                            .foregroundStyle(DriveTheme.encryptedGreen)
                    case .mismatch:
                        Label("That recovery code does not match this \(vaultName) vault.", systemImage: "xmark.circle.fill")
                            .font(.callout)
                            .foregroundStyle(DriveTheme.destructiveRed)
                    case .unavailable:
                        Label("Vault descriptor is not loaded yet. Try reopening this sheet.", systemImage: "exclamationmark.triangle")
                            .font(.callout)
                            .foregroundStyle(DriveTheme.conflictAmber)
                    }
                }

                HStack {
                    Button("Import Recovery File") {
                        importCodeForVerification()
                    }
                    .controlSize(.small)
                    Spacer()
                    Button("Verify Recovery Code") {
                        verifySavedCode()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!verifyCode.isValid || descriptor == nil)
                }
            }
            .padding(12)
            .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
            .overlay(
                RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                    .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
            )
        }
    }

    @ViewBuilder
    private var upgradeView: some View {
        LabyrinthTrustSummaryCard(isTeamDrive: model.teamDrive != nil, compact: true)

        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.callout)
                .foregroundStyle(DriveTheme.conflictAmber)
                .padding(.top, 1)
            Text("Upgrading encrypts the new revision and all future edits. Earlier plaintext records that were already written to your Space may still remain on the server.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .background(DriveTheme.conflictAmber.opacity(0.09), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                .strokeBorder(DriveTheme.conflictAmber.opacity(0.28), lineWidth: 1)
        )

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
                    Button("Encrypt \(vaultName)") {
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

    private func metadataRow<Value: View>(_ label: String, @ViewBuilder value: () -> Value) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .layoutPriority(1)
            Spacer(minLength: 8)
            value()
        }
        .padding(.vertical, 8)
    }

    private func copyableMonospaceValue(_ value: String, field: String) -> some View {
        HStack(spacing: 6) {
            Text(value)
                .font(.system(.caption, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .help(value)
            Button {
                copyMetadata(value, field: field)
            } label: {
                Image(systemName: copiedField == field ? "checkmark" : "doc.on.doc")
                    .font(.caption2)
                    .foregroundStyle(copiedField == field ? DriveTheme.encryptedGreen : .secondary)
            }
            .buttonStyle(.borderless)
            .help(copiedField == field ? "Copied" : "Copy")
            .accessibilityLabel(copiedField == field ? "Copied" : "Copy \(field)")
        }
    }
}
