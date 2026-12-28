import AppKit
import LocalAuthentication
import SwiftUI
import UniformTypeIdentifiers

/// Authentication factor used to verify the local macOS user before revealing
/// or rotating a Labyrinth recovery code.
enum DeviceOwnerAuthenticationMethod: Equatable, Sendable {
    case touchID
    case opticID
    case watch
    case password

    var verifiedLabel: String {
        switch self {
        case .touchID: "Verified with Touch ID"
        case .opticID: "Verified with Optic ID"
        case .watch: "Verified with Apple Watch"
        case .password: "Verified with Mac password"
        }
    }

    var symbolName: String {
        switch self {
        case .touchID: "touchid"
        case .opticID: "opticid"
        case .watch: "applewatch"
        case .password: "key.fill"
        }
    }
}

/// Outcome of a macOS `LocalAuthentication` owner verification prompt.
enum DeviceOwnerAuthenticationResult: Equatable, Sendable {
    case authenticated(DeviceOwnerAuthenticationMethod)
    case cancelled
    case failed(String)
}

/// Injectable owner-authentication boundary for sensitive vault actions so unit
/// tests can verify cancel, failure, and success paths deterministically.
protocol DeviceOwnerAuthenticating: Sendable {
    func authenticate(reason: String) async -> DeviceOwnerAuthenticationResult
}

/// Reusable macOS `LocalAuthentication` helper using `.deviceOwnerAuthentication`
/// (Touch ID, Apple Watch, Optic ID, or macOS account password fallback).
struct LocalAuthenticationDeviceOwnerAuthenticator: DeviceOwnerAuthenticating {
    func authenticate(reason: String) async -> DeviceOwnerAuthenticationResult {
        let context = LAContext()
        var policyError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &policyError) else {
            if let laError = policyError as? LAError {
                return Self.mapError(laError)
            }
            return .failed(policyError?.localizedDescription ?? "macOS authentication is unavailable on this Mac.")
        }

        let method = Self.method(for: context.biometryType)
        do {
            let success = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            return success ? .authenticated(method) : .failed("Authentication did not succeed.")
        } catch let laError as LAError {
            return Self.mapError(laError)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private static func method(for biometryType: LABiometryType) -> DeviceOwnerAuthenticationMethod {
        switch biometryType {
        case .touchID:
            return .touchID
        case .opticID:
            return .opticID
        default:
            return .password
        }
    }

    private static func mapError(_ error: LAError) -> DeviceOwnerAuthenticationResult {
        switch error.code {
        case .userCancel, .systemCancel, .appCancel:
            return .cancelled
        case .passcodeNotSet:
            return .failed("Set a macOS account password or Touch ID to authenticate.")
        case .biometryLockout:
            return .failed("Touch ID is locked. Use your Mac password to authenticate.")
        default:
            return .failed(error.localizedDescription)
        }
    }
}

/// Coordinates `LocalAuthentication` before reading or rotating Keychain secrets
/// so secrets stay hidden whenever authentication is cancelled or fails.
enum DriveRecoveryAuthGate {
    enum RevealOutcome: Equatable, Sendable {
        case revealed(code: String, method: DeviceOwnerAuthenticationMethod)
        case unavailable(String)
        case denied(String)
    }

    enum ActionOutcome: Equatable, Sendable {
        case authorized(DeviceOwnerAuthenticationMethod)
        case denied(String)
    }

    static func revealSecret(
        using authenticator: any DeviceOwnerAuthenticating,
        reason: String = "reveal your Labyrinth recovery code",
        fetchSecret: () async throws -> String?
    ) async throws -> RevealOutcome {
        switch await authenticator.authenticate(reason: reason) {
        case .authenticated(let method):
            guard let secret = try await fetchSecret(), !secret.isEmpty else {
                return .unavailable("No recovery code is stored in this Mac’s Keychain.")
            }
            return .revealed(code: secret, method: method)
        case .cancelled:
            return .denied("Authentication was cancelled. Your recovery code remains hidden.")
        case .failed(let message):
            return .denied("Authentication failed: \(message) Your recovery code remains hidden.")
        }
    }

    static func authorizeAction(
        using authenticator: any DeviceOwnerAuthenticating,
        reason: String
    ) async -> ActionOutcome {
        switch await authenticator.authenticate(reason: reason) {
        case .authenticated(let method):
            return .authorized(method)
        case .cancelled:
            return .denied("Authentication was cancelled.")
        case .failed(let message):
            return .denied("Authentication failed: \(message)")
        }
    }
}

/// Refined circular vault emblem matching DESIGN.md Prompt 3 and the approved desktop canvas.
struct LabyrinthVaultEmblem: View {
    var systemImage: String = "lock.shield.fill"
    var accent: Color = .indigo

    var body: some View {
        ZStack {
            Circle()
                .fill(accent.opacity(0.22))
                .frame(width: 64, height: 64)
                .blur(radius: 14)
            Circle()
                .fill(.quaternary.opacity(0.55))
                .frame(width: 56, height: 56)
                .overlay(
                    Circle()
                        .strokeBorder(.separator, lineWidth: 1)
                )
            Image(systemName: systemImage)
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(accent.gradient)
        }
        .accessibilityHidden(true)
    }
}

/// Reusable 8x5 segmented monospaced recovery-code input control with smart paste,
/// uppercase normalization, auto-advance, cross-segment backspace, and inline validation.
struct LabyrinthRecoveryCodeField: View {
    @Binding var code: LabyrinthRecoveryCode
    @Binding var validationMessage: String?
    var disabled: Bool = false
    var autoFocus: Bool = true
    var onSubmitComplete: (() -> Void)?

    @FocusState private var focusedSegment: Int?
    @State private var invalidSegment: Int?

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 4)

    var body: some View {
        VStack(spacing: 8) {
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(0..<LabyrinthRecoveryCode.segmentCount, id: \.self) { index in
                    segmentBox(at: index)
                }
            }
            .padding(14)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(.separator, lineWidth: 1)
            )

            Text("\(code.enteredCharacterCount) of \(LabyrinthRecoveryCode.totalCharacterCount) characters entered")
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .accessibilityLabel("\(code.enteredCharacterCount) of \(LabyrinthRecoveryCode.totalCharacterCount) characters entered")

            if let validationMessage {
                Text(validationMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear {
            if autoFocus && !disabled {
                focusedSegment = firstIncompleteSegment
            }
        }
        .onChange(of: code) { _, updated in
            if updated.isEmpty {
                invalidSegment = nil
            }
        }
    }

    private var firstIncompleteSegment: Int {
        for index in 0..<LabyrinthRecoveryCode.segmentCount {
            if !code.isSegmentComplete(at: index) {
                return index
            }
        }
        return LabyrinthRecoveryCode.segmentCount - 1
    }

    private func segmentBox(at index: Int) -> some View {
        let isFocused = focusedSegment == index
        let isComplete = code.isSegmentComplete(at: index)
        let isInvalid = invalidSegment == index
        let isEmpty = code.segment(at: index).isEmpty

        let borderColor: Color = if isInvalid {
            .red
        } else if isFocused {
            .accentColor
        } else if isComplete {
            .secondary.opacity(0.45)
        } else {
            .secondary.opacity(0.22)
        }

        let binding = Binding<String>(
            get: { code.segment(at: index) },
            set: { newValue in
                guard newValue != code.segment(at: index) else { return }
                let result = code.applyEdit(newValue, at: index)
                validationMessage = result.issue?.message
                if case .invalidCharacters(let segment, _) = result.issue {
                    invalidSegment = segment
                } else {
                    invalidSegment = nil
                }
                if let next = result.nextFocusSegment, next != focusedSegment {
                    focusedSegment = next
                }
            }
        )

        return TextField("", text: binding)
            .textFieldStyle(.plain)
            .font(.system(.body, design: .monospaced).weight(.medium))
            .monospacedDigit()
            .multilineTextAlignment(.center)
            .autocorrectionDisabled(true)
            .disabled(disabled)
            .focused($focusedSegment, equals: index)
            .padding(.vertical, 9)
            .padding(.horizontal, 6)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color(nsColor: .textBackgroundColor).opacity(isEmpty && !isFocused ? 0.55 : 0.92))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(borderColor, lineWidth: isFocused || isInvalid ? 2 : 1)
            )
            .shadow(color: isFocused ? Color.accentColor.opacity(0.22) : .clear, radius: 3)
            .onKeyPress(.delete) {
                guard !disabled, code.segment(at: index).isEmpty, index > 0 else {
                    return .ignored
                }
                if let previous = code.handleBackwardDeleteFromEmptySegment(at: index) {
                    focusedSegment = previous
                    validationMessage = nil
                    invalidSegment = nil
                    return .handled
                }
                return .ignored
            }
            .onSubmit {
                if code.isValid {
                    onSubmitComplete?()
                } else if index + 1 < LabyrinthRecoveryCode.segmentCount {
                    focusedSegment = index + 1
                }
            }
            .accessibilityLabel("Recovery code group \(index + 1) of \(LabyrinthRecoveryCode.segmentCount)")
            .privacySensitive()
    }
}

/// Imports a saved Labyrinth recovery card or recovery-kit text file via NSOpenPanel.
@MainActor
enum LabyrinthRecoveryFileImporter {
    private static let maximumFileBytes = 256 * 1024

    static func importRecoveryCode() -> Result<LabyrinthRecoveryCode, ImportError>? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.plainText, .text]
        panel.prompt = "Import"
        panel.message = "Choose a saved Labyrinth recovery card or recovery-kit text file."
        guard panel.runModal() == .OK, let url = panel.url else {
            return nil
        }

        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            if let fileSize = attributes[.size] as? Int, fileSize > maximumFileBytes {
                return .failure(.fileTooLarge)
            }
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            guard data.count <= maximumFileBytes else {
                return .failure(.fileTooLarge)
            }
            guard let contents = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .ascii) else {
                return .failure(.unreadable)
            }
            guard let parsed = LabyrinthRecoveryCode.extract(fromFileContents: contents) else {
                return .failure(.noCodeFound)
            }
            return .success(parsed)
        } catch {
            return .failure(.unreadable)
        }
    }

    enum ImportError: Error, Equatable {
        case fileTooLarge
        case unreadable
        case noCodeFound

        var message: String {
            switch self {
            case .fileTooLarge:
                return "That file is too large to be a recovery card. Choose a plain-text recovery file."
            case .unreadable:
                return "ATProtoDrive could not read that text file."
            case .noCodeFound:
                return LabyrinthRecoveryCode.ValidationIssue.malformedImport.message
            }
        }
    }
}

/// Exports or prints a formatted plain-text Labyrinth recovery card on macOS.
@MainActor
enum LabyrinthRecoveryCardExporter {
    @discardableResult
    static func saveCard(
        code: LabyrinthRecoveryCode,
        accountHandle: String? = nil,
        spaceURI: String? = nil,
        archiveFilename: String? = nil
    ) -> Bool {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = defaultFilename(accountHandle: accountHandle, archiveFilename: archiveFilename)
        panel.prompt = "Save Recovery Card"
        panel.message = archiveFilename != nil
            ? "Save this recovery card somewhere separate from your .atdlock backup file."
            : "Save your Labyrinth recovery card somewhere separate from this Mac."
        guard panel.runModal() == .OK, let url = panel.url else {
            return false
        }
        do {
            try writeCard(
                code: code,
                accountHandle: accountHandle,
                spaceURI: spaceURI,
                archiveFilename: archiveFilename,
                to: url
            )
            return true
        } catch {
            return false
        }
    }

    nonisolated static func writeCard(
        code: LabyrinthRecoveryCode,
        accountHandle: String? = nil,
        spaceURI: String? = nil,
        archiveFilename: String? = nil,
        to url: URL
    ) throws {
        let text = LabyrinthRecoveryCode.formatRecoveryCardText(
            code: code,
            accountHandle: accountHandle,
            spaceURI: spaceURI,
            archiveFilename: archiveFilename
        )
        try PrivateFileStorage.writePrivateFile(
            Data(text.utf8),
            to: url,
            hardenDirectory: false
        )
    }

    nonisolated static func defaultFilename(
        accountHandle: String? = nil,
        archiveFilename: String? = nil
    ) -> String {
        if let archiveFilename = archiveFilename?.trimmingCharacters(in: .whitespacesAndNewlines),
           !archiveFilename.isEmpty {
            let withoutExtension = archiveFilename.lowercased().hasSuffix(".\(DriveArchive.fileExtension)")
                ? String(archiveFilename.dropLast(DriveArchive.fileExtension.count + 1))
                : archiveFilename
            let sanitized = withoutExtension
                .replacingOccurrences(of: "/", with: "-")
                .replacingOccurrences(of: ":", with: "-")
            return "\(sanitized)-Recovery-Card.txt"
        }
        let sanitizedHandle = accountHandle?
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        return sanitizedHandle.map { "ATProtoDrive-Recovery-\($0).txt" } ?? "ATProtoDrive-Recovery-Card.txt"
    }

    @discardableResult
    static func printCard(
        code: LabyrinthRecoveryCode,
        accountHandle: String? = nil,
        spaceURI: String? = nil,
        archiveFilename: String? = nil
    ) -> Bool {
        let text = LabyrinthRecoveryCode.formatRecoveryCardText(
            code: code,
            accountHandle: accountHandle,
            spaceURI: spaceURI,
            archiveFilename: archiveFilename
        )
        let printInfo = (NSPrintInfo.shared.copy() as? NSPrintInfo) ?? NSPrintInfo.shared
        printInfo.topMargin = 54
        printInfo.bottomMargin = 54
        printInfo.leftMargin = 54
        printInfo.rightMargin = 54
        let printableWidth = max(360, printInfo.paperSize.width - printInfo.leftMargin - printInfo.rightMargin)
        let printableHeight = max(480, printInfo.paperSize.height - printInfo.topMargin - printInfo.bottomMargin)

        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: printableWidth, height: printableHeight))
        textView.isEditable = false
        textView.drawsBackground = true
        textView.backgroundColor = .white
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
            .foregroundColor: NSColor.black,
        ]
        textView.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: attributes))
        textView.sizeToFit()

        let operation = NSPrintOperation(view: textView, printInfo: printInfo)
        operation.showsPrintPanel = true
        operation.showsProgressPanel = true
        return operation.run()
    }
}

/// Tactile recessed recovery card used during My Drive Labyrinth setup,
/// plaintext-to-Labyrinth upgrades, key rotation, and `.atdlock` backup creation,
/// pairing Copy / Save / Print actions with a compact two-segment verification step.
struct LabyrinthRecoveryCardView: View {
    let code: LabyrinthRecoveryCode
    let challenge: LabyrinthRecoveryVerificationChallenge
    var accountHandle: String? = nil
    var spaceURI: String? = nil
    var archiveFilename: String? = nil
    @Binding var firstAnswer: String
    @Binding var secondAnswer: String
    @Binding var hasRecordedCard: Bool
    var disabled: Bool = false

    @State private var copyFeedback = DriveCodeCopyFeedback()
    @State private var savedConfirmation: String?

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 4)

    @discardableResult
    nonisolated static func copyRecoveryCode(
        _ code: String,
        clearAfter: TimeInterval = TimeInterval(DriveCodeCopyFeedback.lifetime),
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

    var isReady: Bool {
        hasRecordedCard && challenge.isSatisfied(first: firstAnswer, second: secondAnswer)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: 10) {
                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(0..<LabyrinthRecoveryCode.segmentCount, id: \.self) { index in
                        let highlighted = challenge.promptedIndices.contains(index)
                        VStack(spacing: 2) {
                            Text("Group \(index + 1)")
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(highlighted ? Color.accentColor : Color.secondary)
                            Text(code.segment(at: index))
                                .font(.system(.callout, design: .monospaced).weight(.semibold))
                                .monospacedDigit()
                                .textSelection(.enabled)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .padding(.horizontal, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(Color(nsColor: .textBackgroundColor).opacity(0.85))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(
                                    highlighted ? Color.accentColor.opacity(0.75) : Color.secondary.opacity(0.25),
                                    lineWidth: highlighted ? 1.5 : 1
                                )
                        )
                    }
                }
                .privacySensitive()

                HStack(spacing: 8) {
                    Button(
                        copyFeedback.generation == nil ? "Copy Code" : "Copied",
                        systemImage: copyFeedback.generation == nil ? "doc.on.doc" : "checkmark"
                    ) {
                        let generation = Self.copyRecoveryCode(code.groupedHyphenated)
                        copyFeedback.record(generation)
                        if generation != nil {
                            hasRecordedCard = true
                            savedConfirmation = "Copied to clipboard"
                        }
                    }
                    .task(id: copyFeedback.generation) {
                        guard let generation = copyFeedback.generation else { return }
                        while copyFeedback.generation == generation {
                            do { try await Task.sleep(for: .seconds(1)) } catch { return }
                            copyFeedback.refresh(observing: generation, current: NSPasteboard.general.changeCount)
                        }
                    }

                    Button("Save Card…", systemImage: "square.and.arrow.down") {
                        if LabyrinthRecoveryCardExporter.saveCard(
                            code: code,
                            accountHandle: accountHandle,
                            spaceURI: spaceURI,
                            archiveFilename: archiveFilename
                        ) {
                            hasRecordedCard = true
                            savedConfirmation = "Recovery card saved"
                        }
                    }

                    Button("Print…", systemImage: "printer") {
                        if LabyrinthRecoveryCardExporter.printCard(
                            code: code,
                            accountHandle: accountHandle,
                            spaceURI: spaceURI,
                            archiveFilename: archiveFilename
                        ) {
                            hasRecordedCard = true
                            savedConfirmation = "Recovery card printed"
                        }
                    }

                    Spacer(minLength: 0)
                }
                .controlSize(.small)
                .disabled(disabled)

                if let savedConfirmation {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text(savedConfirmation)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                }
            }
            .padding(12)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(.separator, lineWidth: 1)
            )

            VStack(alignment: .leading, spacing: 8) {
                Text(
                    hasRecordedCard
                        ? "Confirm the two highlighted groups from your recovery card:"
                        : "Copy, save, or print your recovery card, then confirm the two highlighted groups:"
                )
                .font(.caption)
                .foregroundStyle(.secondary)

                HStack(spacing: 12) {
                    verificationField(
                        groupNumber: challenge.firstIndex + 1,
                        text: $firstAnswer,
                        matches: challenge.matchesFirst(firstAnswer)
                    )
                    verificationField(
                        groupNumber: challenge.secondIndex + 1,
                        text: $secondAnswer,
                        matches: challenge.matchesSecond(secondAnswer)
                    )
                }
            }
        }
    }

    private func verificationField(groupNumber: Int, text: Binding<String>, matches: Bool) -> some View {
        let normalized = LabyrinthRecoveryVerificationChallenge.normalizeAnswer(text.wrappedValue)
        let showsMismatch = normalized.count == LabyrinthRecoveryCode.segmentLength && !matches

        let sanitizedBinding = Binding<String>(
            get: { text.wrappedValue },
            set: { text.wrappedValue = LabyrinthRecoveryVerificationChallenge.normalizeAnswer($0) }
        )

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text("Group \(groupNumber)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                if matches {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                } else if showsMismatch {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            TextField("XXXXX", text: sanitizedBinding)
                .textFieldStyle(.plain)
                .font(.system(.body, design: .monospaced).weight(.medium))
                .monospacedDigit()
                .multilineTextAlignment(.center)
                .autocorrectionDisabled(true)
                .disabled(disabled)
                .padding(.vertical, 7)
                .padding(.horizontal, 8)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color(nsColor: .textBackgroundColor).opacity(0.9))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(
                            matches ? Color.green.opacity(0.8) : (showsMismatch ? Color.red : Color.secondary.opacity(0.35)),
                            lineWidth: (matches || showsMismatch) ? 1.5 : 1
                        )
                )
                .accessibilityLabel("Confirm recovery code group \(groupNumber)")
                .privacySensitive()
        }
        .frame(maxWidth: .infinity)
    }
}
