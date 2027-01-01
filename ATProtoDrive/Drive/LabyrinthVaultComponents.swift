import AppKit
import DriveCore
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
struct LocalDeviceOwnerAuthenticator: DeviceOwnerAuthenticating {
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
        isolation: isolated (any Actor)? = #isolation,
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
    var size: CGFloat = 56

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        ZStack {
            if !reduceTransparency {
                Circle()
                    .fill(accent.opacity(0.20))
                    .frame(width: size + 10, height: size + 10)
                    .blur(radius: size * 0.24)
            }
            Circle()
                .fill(reduceTransparency ? AnyShapeStyle(DriveTheme.inputSurface) : AnyShapeStyle(.quaternary.opacity(0.55)))
                .frame(width: size, height: size)
                .overlay(
                    Circle()
                        .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
                )
            Image(systemName: systemImage)
                .font(.system(size: size * 0.46, weight: .semibold))
                .foregroundStyle(accent.gradient)
        }
        .accessibilityHidden(true)
    }
}

/// Calm cryptographic boundary summary explaining what stays private on this Mac vs. what the Space host can observe.
struct LabyrinthTrustSummaryCard: View {
    var isTeamDrive: Bool = false
    var compact: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 10) {
            HStack(spacing: 6) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(DriveTheme.vaultIndigoGradient)
                Text("Privacy Boundary")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
                Text("End-to-End Encrypted")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(DriveTheme.encryptedGreen)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(DriveTheme.encryptedGreen.opacity(0.12), in: Capsule())
            }

            Divider()

            VStack(alignment: .leading, spacing: compact ? 7 : 9) {
                boundaryRow(
                    icon: "lock.fill",
                    tint: DriveTheme.encryptedGreen,
                    title: "Host cannot see",
                    detail: "File contents, filenames, folder names, folder tree, and version history are encrypted on this Mac before upload."
                )
                boundaryRow(
                    icon: "eye",
                    tint: .secondary,
                    title: "Host can see",
                    detail: isTeamDrive
                        ? "Ciphertext byte sizes, opaque record keys, sync timestamps, and the Atmosphere Group access policy."
                        : "Ciphertext byte sizes, opaque record keys, sync timestamps, and Space membership permissions."
                )
            }
        }
        .padding(compact ? 11 : 13)
        .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
        )
    }

    private func boundaryRow(icon: String, tint: Color, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(tint)
                .frame(width: 14, alignment: .center)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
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
            .padding(12)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.tile))
            .overlay(
                RoundedRectangle(cornerRadius: DriveTheme.Radius.tile)
                    .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
            )

            HStack(spacing: 10) {
                HStack(spacing: 5) {
                    if code.isValid {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(DriveTheme.encryptedGreen)
                    }
                    Text(
                        code.isValid
                            ? "\(LabyrinthRecoveryCode.totalCharacterCount) of \(LabyrinthRecoveryCode.totalCharacterCount) characters · Ready"
                            : "\(code.enteredCharacterCount) of \(LabyrinthRecoveryCode.totalCharacterCount) characters entered"
                    )
                    .font(.caption)
                    .foregroundStyle(code.isValid ? DriveTheme.encryptedGreen : .secondary)
                    .monospacedDigit()
                }
                .accessibilityLabel("\(code.enteredCharacterCount) of \(LabyrinthRecoveryCode.totalCharacterCount) characters entered")

                Spacer(minLength: 4)

                Button("Paste", systemImage: "doc.on.clipboard") {
                    pasteFromClipboard()
                }
                .buttonStyle(.borderless)
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.accentColor)
                .disabled(disabled)
                .help("Paste a 40-character recovery code from the clipboard")

                if !code.isEmpty {
                    Button("Clear") {
                        code.clear()
                        validationMessage = nil
                        invalidSegment = nil
                        if !disabled {
                            focusedSegment = 0
                        }
                    }
                    .buttonStyle(.borderless)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .disabled(disabled)
                    .help("Clear all entered recovery code groups")
                }
            }
            .padding(.horizontal, 2)

            if let validationMessage {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(DriveTheme.destructiveRed)
                        .padding(.top, 1)
                    Text(validationMessage)
                        .font(.callout)
                        .foregroundStyle(DriveTheme.destructiveRed)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(DriveTheme.destructiveRed.opacity(0.09), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        .strokeBorder(DriveTheme.destructiveRed.opacity(0.28), lineWidth: 1)
                )
            }
        }
        .onAppear {
            requestInitialFocusIfNeeded()
        }
        .task(id: autoFocus) {
            await Task.yield()
            requestInitialFocusIfNeeded()
        }
        .onChange(of: code) { _, updated in
            if updated.isEmpty {
                invalidSegment = nil
            }
        }
    }

    private func requestInitialFocusIfNeeded() {
        guard autoFocus, !disabled, focusedSegment == nil else { return }
        focusedSegment = firstIncompleteSegment
    }

    private func pasteFromClipboard() {
        guard !disabled else { return }
        guard let raw = PasteboardHelper.readString(),
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            validationMessage = "Your clipboard is empty. Copy your 40-character recovery code, then click Paste."
            return
        }
        let targetIndex = focusedSegment ?? firstIncompleteSegment
        let result = code.applyEdit(raw, at: targetIndex)
        validationMessage = result.issue?.message
        if case .invalidCharacters(let segment, _) = result.issue {
            invalidSegment = segment
        } else {
            invalidSegment = nil
        }
        if let next = result.nextFocusSegment {
            focusedSegment = next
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
            DriveTheme.destructiveRed
        } else if isFocused {
            DriveTheme.systemAccent
        } else if isComplete {
            DriveTheme.encryptedGreen.opacity(0.55)
        } else {
            DriveTheme.hairlineDivider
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

        return VStack(spacing: 2) {
            Text("\(index + 1)")
                .font(.system(size: 9, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(isFocused ? Color.accentColor : Color.secondary.opacity(0.75))
                .accessibilityHidden(true)

            TextField("•••••", text: binding)
                .textFieldStyle(.plain)
                .font(.system(.body, design: .monospaced).weight(.medium))
                .monospacedDigit()
                .multilineTextAlignment(.center)
                .autocorrectionDisabled(true)
                .disabled(disabled)
                .focused($focusedSegment, equals: index)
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
        .padding(.vertical, 6)
        .padding(.horizontal, 6)
        .background(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                .fill(DriveTheme.inputSurface.opacity(isEmpty && !isFocused ? 0.65 : 0.96))
        )
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                .strokeBorder(borderColor, lineWidth: isFocused || isInvalid ? 2 : 1)
        )
    }
}

/// Imports a saved Labyrinth recovery card or recovery-kit text file via NSOpenPanel.
@MainActor
enum LabyrinthRecoveryFileImporter {
    private static let maximumFileBytes = 256 * 1024

    static func importRecoveryCard() -> Result<LabyrinthRecoveryCard, ImportError>? {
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
            guard let card = LabyrinthRecoveryCard.parse(contents) else {
                return .failure(.noCodeFound)
            }
            guard card.kind != .catbirdChat else { return .failure(.catbirdChatCode) }
            return .success(card)
        } catch {
            return .failure(.unreadable)
        }
    }

    enum ImportError: Error, Equatable {
        case fileTooLarge
        case unreadable
        case noCodeFound
        case catbirdChatCode

        var message: String {
            switch self {
            case .fileTooLarge:
                return "That file is too large to be a recovery card. Choose a plain-text recovery file."
            case .unreadable:
                return "ATProtoDrive could not read that text file."
            case .noCodeFound:
                return LabyrinthRecoveryCode.ValidationIssue.malformedImport.message
            case .catbirdChatCode:
                return LabyrinthRecoveryCard.catbirdChatMessage
            }
        }
    }
}

/// Exports or prints a formatted plain-text Labyrinth recovery card on macOS.
@MainActor
enum LabyrinthRecoveryCardExporter {
    enum SaveOutcome: Equatable {
        case saved
        case cancelled
        case failed(String)
    }

    static func saveCard(
        code: LabyrinthRecoveryCode,
        accountHandle: String? = nil,
        spaceURI: String? = nil,
        archiveFilename: String? = nil
    ) -> SaveOutcome {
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
            return .cancelled
        }
        do {
            try writeCard(
                code: code,
                accountHandle: accountHandle,
                spaceURI: spaceURI,
                archiveFilename: archiveFilename,
                to: url
            )
            return .saved
        } catch {
            return .failed(saveFailureMessage(for: error))
        }
    }

    nonisolated static func saveFailureMessage(for error: any Error) -> String {
        "The recovery card wasn’t saved. Copy the code or try another folder. (\(error.localizedDescription))"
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
        try PrivateFileStorage.writeUserSelectedPrivateFile(Data(text.utf8), to: url)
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

/// Recessed revealed-code card shared across `DriveEncryptionSheet`, `DriveWorkspaceLensViews`,
/// and `CreateTeamDriveSheet` with live Copy confirmation, 60-second clipboard auto-clear reminder,
/// and Save/Print card export actions.
struct LabyrinthRevealedCodeCard: View {
    let rawCode: String
    let accountHandle: String?
    let spaceURI: String?
    var title: String = "Recovery code (store somewhere separate and safe):"
    var compact: Bool = false
    var onCopied: (() -> Void)?
    var onHide: (() -> Void)?

    @State private var copyFeedback = DriveCodeCopyFeedback()
    @State private var statusMessage: String?
    @State private var saveProblem: String?

    private var parsedCode: LabyrinthRecoveryCode? {
        LabyrinthRecoveryCode.parse(rawCode)
    }

    private var displayCode: String {
        parsedCode?.groupedHyphenated ?? rawCode
    }

    private var gridColumns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 6), count: compact ? 2 : 4)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.callout.weight(.medium))

            if let parsedCode {
                LazyVGrid(columns: gridColumns, spacing: 6) {
                    ForEach(0..<LabyrinthRecoveryCode.segmentCount, id: \.self) { index in
                        VStack(spacing: 1) {
                            Text("Group \(index + 1)")
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(.secondary)
                            Text(parsedCode.segment(at: index))
                                .font(.system(compact ? .caption : .callout, design: .monospaced).weight(.semibold))
                                .monospacedDigit()
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .padding(.horizontal, 4)
                        .background(DriveTheme.inputSurface.opacity(0.9), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control))
                        .overlay(
                            RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
                                .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
                        )
                    }
                }
                .privacySensitive()
            } else {
                Text(displayCode)
                    .font(.system(compact ? .caption : .body, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(DriveTheme.inputSurface, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                    .overlay(
                        RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                            .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
                    )
                    .privacySensitive()
            }

            HStack(spacing: 8) {
                Button(
                    copyFeedback.generation == nil ? "Copy Code" : "Copied",
                    systemImage: copyFeedback.generation == nil ? "doc.on.doc" : "checkmark"
                ) {
                    let generation = PasteboardHelper.copySecret(
                        displayCode,
                        clearAfter: TimeInterval(DriveCodeCopyFeedback.lifetime)
                    )
                    copyFeedback.record(generation)
                    if generation != nil {
                        statusMessage = "Copied — clipboard clears automatically after \(DriveCodeCopyFeedback.lifetime)s."
                        onCopied?()
                    }
                }
                .task(id: copyFeedback.generation) {
                    guard let generation = copyFeedback.generation else { return }
                    while copyFeedback.generation == generation {
                        do { try await Task.sleep(for: .seconds(1)) } catch { return }
                        copyFeedback.refresh(observing: generation, current: PasteboardHelper.changeCount())
                    }
                }

                if let parsedCode, !compact {
                    Button("Save Card…", systemImage: "square.and.arrow.down") {
                        switch LabyrinthRecoveryCardExporter.saveCard(
                            code: parsedCode,
                            accountHandle: accountHandle,
                            spaceURI: spaceURI
                        ) {
                        case .saved:
                            saveProblem = nil
                            statusMessage = "Recovery card saved with private permissions."
                            onCopied?()
                        case .cancelled:
                            break
                        case .failed(let message):
                            statusMessage = nil
                            saveProblem = message
                        }
                    }

                    Button("Print…", systemImage: "printer") {
                        if LabyrinthRecoveryCardExporter.printCard(
                            code: parsedCode,
                            accountHandle: accountHandle,
                            spaceURI: spaceURI
                        ) {
                            statusMessage = "Recovery card sent to printer."
                            onCopied?()
                        }
                    }
                }

                Spacer(minLength: 0)

                if let onHide {
                    Button("Hide Code") {
                        onHide()
                    }
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            if let saveProblem {
                LabyrinthCardSaveProblem(message: saveProblem)
            }

            if let statusMessage {
                HStack(spacing: 5) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(DriveTheme.encryptedGreen)
                    Text(statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("Copied codes clear from the clipboard automatically after \(DriveCodeCopyFeedback.lifetime) seconds.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.tile))
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.tile)
                .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
        )
    }
}

private struct LabyrinthCardSaveProblem: View {
    let message: String

    var body: some View {
        Label(message, systemImage: "exclamationmark.triangle.fill")
            .font(.caption)
            .foregroundStyle(DriveTheme.destructiveRed)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }
}

/// Tactile recessed recovery card used during My Drive Labyrinth setup,
/// plaintext-to-Labyrinth upgrades, key rotation, and `.atdlock` backup creation,
/// pairing Copy / Save / Print actions with a compact two-segment verification step.
struct LabyrinthRecoveryCardView: View {
    let code: LabyrinthRecoveryCode
    let challenge: LabyrinthRecoveryVerificationChallenge
    var accountHandle: String?
    var spaceURI: String?
    var archiveFilename: String?
    @Binding var firstAnswer: String
    @Binding var secondAnswer: String
    @Binding var hasRecordedCard: Bool
    var disabled: Bool = false

    @State private var copyFeedback = DriveCodeCopyFeedback()
    @State private var savedConfirmation: String?
    @State private var saveProblem: String?
    @FocusState private var focusedChallengeField: Int?

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 4)

    var isReady: Bool {
        hasRecordedCard && challenge.isSatisfied(first: firstAnswer, second: secondAnswer)
    }

    /// Both groups match, so recording the card is the only step left.
    var needsRecordedCard: Bool {
        !hasRecordedCard && challenge.isSatisfied(first: firstAnswer, second: secondAnswer)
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
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .padding(.horizontal, 4)
                        .background(
                            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                                .fill(DriveTheme.inputSurface.opacity(0.90))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                                .strokeBorder(
                                    highlighted ? Color.accentColor.opacity(0.75) : DriveTheme.hairlineDivider,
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
                        let generation = PasteboardHelper.copySecret(
                            code.groupedHyphenated,
                            clearAfter: TimeInterval(DriveCodeCopyFeedback.lifetime)
                        )
                        copyFeedback.record(generation)
                        if generation != nil {
                            hasRecordedCard = true
                            savedConfirmation = "Copied — clipboard clears automatically after \(DriveCodeCopyFeedback.lifetime)s."
                            if firstAnswer.isEmpty {
                                focusedChallengeField = 0
                            }
                        }
                    }
                    .task(id: copyFeedback.generation) {
                        guard let generation = copyFeedback.generation else { return }
                        while copyFeedback.generation == generation {
                            do { try await Task.sleep(for: .seconds(1)) } catch { return }
                            copyFeedback.refresh(observing: generation, current: PasteboardHelper.changeCount())
                        }
                    }

                    Button("Save Card…", systemImage: "square.and.arrow.down") {
                        switch LabyrinthRecoveryCardExporter.saveCard(
                            code: code,
                            accountHandle: accountHandle,
                            spaceURI: spaceURI,
                            archiveFilename: archiveFilename
                        ) {
                        case .saved:
                            hasRecordedCard = true
                            saveProblem = nil
                            savedConfirmation = "Recovery card saved with private permissions."
                            if firstAnswer.isEmpty {
                                focusedChallengeField = 0
                            }
                        case .cancelled:
                            break
                        case .failed(let message):
                            savedConfirmation = nil
                            saveProblem = message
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
                            savedConfirmation = "Recovery card sent to printer."
                            if firstAnswer.isEmpty {
                                focusedChallengeField = 0
                            }
                        }
                    }

                    Spacer(minLength: 0)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(disabled)

                if let saveProblem {
                    LabyrinthCardSaveProblem(message: saveProblem)
                }

                if let savedConfirmation {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(DriveTheme.encryptedGreen)
                        Text(savedConfirmation)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                } else {
                    HStack(spacing: 5) {
                        Image(systemName: "clock")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                        Text("Copied codes auto-clear from the clipboard after \(DriveCodeCopyFeedback.lifetime) seconds.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        Spacer(minLength: 0)
                    }
                }
            }
            .padding(12)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.tile))
            .overlay(
                RoundedRectangle(cornerRadius: DriveTheme.Radius.tile)
                    .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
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
                        slot: 0,
                        groupNumber: challenge.firstIndex + 1,
                        text: $firstAnswer,
                        matches: challenge.matchesFirst(firstAnswer)
                    )
                    verificationField(
                        slot: 1,
                        groupNumber: challenge.secondIndex + 1,
                        text: $secondAnswer,
                        matches: challenge.matchesSecond(secondAnswer)
                    )
                }

                if needsRecordedCard {
                    Label("Now copy, save or print your recovery card to continue.", systemImage: "arrow.up.circle.fill")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func verificationField(slot: Int, groupNumber: Int, text: Binding<String>, matches: Bool) -> some View {
        let normalized = LabyrinthRecoveryVerificationChallenge.normalizeAnswer(text.wrappedValue)
        let showsMismatch = normalized.count == LabyrinthRecoveryCode.segmentLength && !matches
        let isFocused = focusedChallengeField == slot

        let sanitizedBinding = Binding<String>(
            get: { text.wrappedValue },
            set: { newValue in
                let cleaned = LabyrinthRecoveryVerificationChallenge.normalizeAnswer(newValue)
                let previous = text.wrappedValue
                text.wrappedValue = cleaned
                if slot == 0,
                   cleaned.count == LabyrinthRecoveryCode.segmentLength,
                   cleaned != previous
                {
                    focusedChallengeField = 1
                }
            }
        )

        let borderColor: Color = if matches {
            DriveTheme.encryptedGreen.opacity(0.85)
        } else if showsMismatch {
            DriveTheme.destructiveRed
        } else if isFocused {
            DriveTheme.systemAccent
        } else {
            DriveTheme.hairlineDivider
        }

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text("Group \(groupNumber)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                if matches {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(DriveTheme.encryptedGreen)
                } else if showsMismatch {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(DriveTheme.destructiveRed)
                }
            }
            TextField("XXXXX", text: sanitizedBinding)
                .textFieldStyle(.plain)
                .font(.system(.body, design: .monospaced).weight(.medium))
                .monospacedDigit()
                .multilineTextAlignment(.center)
                .autocorrectionDisabled(true)
                .disabled(disabled)
                .focused($focusedChallengeField, equals: slot)
                .onSubmit {
                    if slot == 0 {
                        focusedChallengeField = 1
                    }
                }
                .padding(.vertical, 7)
                .padding(.horizontal, 8)
                .background(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        .fill(DriveTheme.inputSurface.opacity(0.95))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        .strokeBorder(
                            borderColor,
                            lineWidth: (isFocused || matches || showsMismatch) ? 1.5 : 1
                        )
                )
                .accessibilityLabel("Confirm recovery code group \(groupNumber)")
                .privacySensitive()
        }
        .frame(maxWidth: .infinity)
    }
}
