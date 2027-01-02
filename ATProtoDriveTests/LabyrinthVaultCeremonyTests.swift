import AppKit
import Foundation
import os
import Petrel
import SwiftUI
import Testing
@testable import ATProtoDrive
@testable import DriveCore

struct LabyrinthVaultCeremonyTests {
    private static let sampleSpaceURI = "at:space/did:plc:alice/blue.catbird.drive.library/self"
    private static let sampleSpaceGroupedCode = "20LC ZD9E E37Z W3DN TV6M E8H6 TKNT D46N C9P1 2TJQ"
    private static let sampleHyphenGroupedCode = "20LCZ-D9EE3-7ZW3D-NTV6M-E8H6T-KNTD4-6NC9P-12TJQ"
    private static let sampleContiguousCode = "20LCZD9EE37ZW3DNTV6ME8H6TKNTD46NC9P12TJQ"

    @Test func parsesSpaceGroupedHyphenGroupedAndContiguousCodesIdentically() throws {
        let fromSpace = try #require(LabyrinthRecoveryCode.parse(Self.sampleSpaceGroupedCode))
        let fromHyphen = try #require(LabyrinthRecoveryCode.parse(Self.sampleHyphenGroupedCode))
        let fromContiguous = try #require(LabyrinthRecoveryCode.parse(Self.sampleContiguousCode))
        let fromLowercase = try #require(LabyrinthRecoveryCode.parse("  \(Self.sampleHyphenGroupedCode.lowercased()) \n"))

        #expect(fromSpace == fromHyphen)
        #expect(fromSpace == fromContiguous)
        #expect(fromSpace == fromLowercase)
        #expect(fromSpace.isComplete)
        #expect(fromSpace.isValid)
        #expect(fromSpace.enteredCharacterCount == 40)
        #expect(fromSpace.segments == ["20LCZ", "D9EE3", "7ZW3D", "NTV6M", "E8H6T", "KNTD4", "6NC9P", "12TJQ"])
        #expect(fromSpace.groupedHyphenated == Self.sampleHyphenGroupedCode)
        #expect(fromSpace.canonicalV2Code == Self.sampleSpaceGroupedCode)
        #expect(fromSpace.canonicalV2Code.utf8.count == 49)
    }

    @Test func rejectsInvalidOrIncompleteCodes() {
        #expect(LabyrinthRecoveryCode.parse("") == nil)
        #expect(LabyrinthRecoveryCode.parse("20LCZ-D9EE3") == nil)
        #expect(LabyrinthRecoveryCode.parse(Self.sampleContiguousCode + "A") == nil)
        #expect(LabyrinthRecoveryCode.parse("20LCZ-D9EE3-7ZW3D-NTV6M-E8H6T-KNTD4-6NC9P-12TJ!") == nil)
    }

    @Test func smartPasteIntoAnySegmentPopulatesAllEightSegments() {
        for pasteTarget in [0, 3, 7] {
            var field = LabyrinthRecoveryCode()
            let result = field.applyEdit(Self.sampleSpaceGroupedCode, at: pasteTarget)
            #expect(result.issue == nil)
            #expect(result.nextFocusSegment == 7)
            #expect(field.isValid)
            #expect(field.groupedHyphenated == Self.sampleHyphenGroupedCode)
            #expect(field.canonicalV2Code == Self.sampleSpaceGroupedCode)
        }
    }

    @Test func typingAutoAdvancesSpillsOverAndFlagsInvalidCharacters() {
        var field = LabyrinthRecoveryCode()

        let step1 = field.applyEdit("a7f9k", at: 0)
        #expect(field.segment(at: 0) == "A7F9K")
        #expect(step1.nextFocusSegment == 1)
        #expect(step1.issue == nil)

        let step2 = field.applyEdit("m2p8q-x4l", at: 1)
        #expect(field.segment(at: 1) == "M2P8Q")
        #expect(field.segment(at: 2) == "X4L")
        #expect(step2.nextFocusSegment == 2)
        #expect(step2.issue == nil)

        let step3 = field.applyEdit("X4L9$", at: 2)
        #expect(field.segment(at: 2) == "X4L9")
        #expect(step3.issue == .invalidCharacters(segment: 2, characters: "$"))
        #expect(field.enteredCharacterCount == 14)
        #expect(!field.isValid)
    }

    @Test func backwardDeleteFromEmptySegmentCrossesBoundary() {
        var field = LabyrinthRecoveryCode()
        field.applyEdit("A7F9K", at: 0)
        field.applyEdit("M2", at: 1)

        #expect(field.handleBackwardDeleteFromEmptySegment(at: 0) == nil)
        #expect(field.handleBackwardDeleteFromEmptySegment(at: 1) == nil)

        let previous = field.handleBackwardDeleteFromEmptySegment(at: 2)
        #expect(previous == 1)
        #expect(field.segment(at: 1) == "M")
    }

    @Test func clearWipesAllSegments() throws {
        var field = try #require(LabyrinthRecoveryCode.parse(Self.sampleSpaceGroupedCode))
        #expect(field.isValid)
        field.clear()
        #expect(field.isEmpty)
        #expect(!field.isComplete)
        #expect(!field.isValid)
        #expect(field.rawCode.isEmpty)
    }

    @Test func extractsRecoveryCodeFromFormattedCardAndKitText() throws {
        let original = try #require(LabyrinthRecoveryCode.parse(Self.sampleSpaceGroupedCode))
        let cardText = LabyrinthRecoveryCode.formatRecoveryCardText(
            code: original,
            accountHandle: "alice.bsky.social",
            spaceURI: Self.sampleSpaceURI
        )
        #expect(cardText.contains("alice.bsky.social"))
        #expect(cardText.contains(Self.sampleSpaceURI))
        #expect(cardText.contains(Self.sampleHyphenGroupedCode))

        let extractedFromCard = try #require(LabyrinthRecoveryCode.extract(fromFileContents: cardText))
        #expect(extractedFromCard == original)

        let kitText = """
        ATProtoDrive offline recovery kit
        Only this public sample uses the following test code.

        \(Self.sampleSpaceGroupedCode)

        Keep this code separate.
        """
        let extractedFromKit = try #require(LabyrinthRecoveryCode.extract(fromFileContents: kitText))
        #expect(extractedFromKit == original)

        #expect(LabyrinthRecoveryCode.extract(fromFileContents: "No recovery code in this file.") == nil)
    }

    @Test func twoSegmentChallengeRequiresBothHighlightedGroups() throws {
        let code = try #require(LabyrinthRecoveryCode.parse(Self.sampleSpaceGroupedCode))
        let challenge = try #require(LabyrinthRecoveryVerificationChallenge(code: code))

        #expect((0..<4).contains(challenge.firstIndex))
        #expect((4..<8).contains(challenge.secondIndex))
        #expect(challenge.firstIndex != challenge.secondIndex)
        #expect(challenge.promptedIndices.count == 2)

        let first = code.segment(at: challenge.firstIndex)
        let second = code.segment(at: challenge.secondIndex)

        #expect(!challenge.isSatisfied(first: "", second: ""))
        #expect(!challenge.isSatisfied(first: first, second: "WRONG"))
        #expect(!challenge.isSatisfied(first: "WRONG", second: second))
        #expect(challenge.isSatisfied(first: first.lowercased(), second: " \(second.lowercased()) "))
    }

    @Test func generatedRecoveryCodeRoundTripsThroughSegmentedModelAndCipherVerify() throws {
        let generated = try DriveSpaceCipher.generateRecoveryCode()
        #expect(generated.utf8.count == 49)

        let parsed = try #require(LabyrinthRecoveryCode.parse(generated))
        #expect(parsed.isValid)
        #expect(parsed.canonicalV2Code == generated)

        let descriptor = try DriveSpaceCipher.makeDescriptor(
            spaceURI: Self.sampleSpaceURI,
            recoveryCode: parsed.canonicalV2Code
        )

        var entered = LabyrinthRecoveryCode()
        entered.applyEdit(parsed.groupedHyphenated, at: 0)
        #expect(entered.isValid)

        try DriveSpaceCipher.verify(
            descriptor: descriptor,
            spaceURI: Self.sampleSpaceURI,
            recoveryCode: entered.canonicalV2Code
        )

        let other = try DriveSpaceCipher.generateRecoveryCode()
        let otherParsed = try #require(LabyrinthRecoveryCode.parse(other))
        #expect(throws: DriveError.invalidCode) {
            try DriveSpaceCipher.verify(
                descriptor: descriptor,
                spaceURI: Self.sampleSpaceURI,
                recoveryCode: otherParsed.canonicalV2Code
            )
        }
    }

    private struct StubDeviceOwnerAuthenticator: DeviceOwnerAuthenticating {
        let result: DeviceOwnerAuthenticationResult

        func authenticate(reason: String) async -> DeviceOwnerAuthenticationResult {
            result
        }
    }

    @Test func deviceOwnerAuthGateKeepsSecretHiddenOnCancelAndFailure() async throws {
        let fetchCount = OSAllocatedUnfairLock(initialState: 0)

        let cancelledOutcome = try await DriveRecoveryAuthGate.revealSecret(
            using: StubDeviceOwnerAuthenticator(result: .cancelled),
            fetchSecret: {
                fetchCount.withLock { $0 += 1 }
                return Self.sampleSpaceGroupedCode
            }
        )
        #expect(fetchCount.withLock { $0 } == 0)
        if case .denied(let message) = cancelledOutcome {
            #expect(message.contains("cancelled"))
        } else {
            Issue.record("Expected .denied on cancelled authentication, got \(cancelledOutcome)")
        }

        let failedOutcome = try await DriveRecoveryAuthGate.revealSecret(
            using: StubDeviceOwnerAuthenticator(result: .failed("Biometry unavailable")),
            fetchSecret: {
                fetchCount.withLock { $0 += 1 }
                return Self.sampleSpaceGroupedCode
            }
        )
        #expect(fetchCount.withLock { $0 } == 0)
        if case .denied(let message) = failedOutcome {
            #expect(message.contains("Biometry unavailable"))
        } else {
            Issue.record("Expected .denied on failed authentication, got \(failedOutcome)")
        }

        let actionCancelled = await DriveRecoveryAuthGate.authorizeAction(
            using: StubDeviceOwnerAuthenticator(result: .cancelled),
            reason: "rotate your Labyrinth recovery code"
        )
        if case .denied = actionCancelled {
            // Expected
        } else {
            Issue.record("Expected .denied for cancelled action authorization")
        }
    }

    @Test func deviceOwnerAuthGateRevealsSecretAndAuthorizesActionOnSuccess() async throws {
        let fetchCount = OSAllocatedUnfairLock(initialState: 0)

        let revealed = try await DriveRecoveryAuthGate.revealSecret(
            using: StubDeviceOwnerAuthenticator(result: .authenticated(.touchID)),
            fetchSecret: {
                fetchCount.withLock { $0 += 1 }
                return Self.sampleSpaceGroupedCode
            }
        )
        #expect(fetchCount.withLock { $0 } == 1)
        #expect(revealed == .revealed(code: Self.sampleSpaceGroupedCode, method: .touchID))

        let authorized = await DriveRecoveryAuthGate.authorizeAction(
            using: StubDeviceOwnerAuthenticator(result: .authenticated(.password)),
            reason: "rotate your Labyrinth recovery code"
        )
        #expect(authorized == .authorized(.password))
    }

    @MainActor
    @Test func driveBrowserEnforcesOwnerAuthenticationBoundaryForRecoveryCodeRevealAndRotation() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }

        let host = DriveV3FakeHost()
        let vaultCode = try DriveSpaceCipher.generateRecoveryCode()
        let desk = try DriveV3Desk(host, in: folder.root.appendingPathComponent("BrowserVaultDesk"), code: vaultCode)
        let v3Storage = try desk.storage()
        _ = try await v3Storage.create(recoveryCode: vaultCode)

        let cloudLibrary = DriveLibrary(root: folder.root.appendingPathComponent("BrowserCloudDrive"))
        let browser = DriveBrowser(
            storage: v3Storage,
            library: cloudLibrary,
            queue: .inMemory(),
            locksRoot: folder.root.appendingPathComponent("Locks"),
            syncStateRoot: folder.root.appendingPathComponent("SyncState"),
            vaultKeyStore: InMemoryDriveVaultKeyStore(),
            ownerAuthenticator: StubDeviceOwnerAuthenticator(result: .cancelled)
        )

        // Non-secret presence check works without exposing the secret.
        #expect(try await browser.hasStoredRecoveryCode())

        // Default denying authenticator blocks both reveal and rotation authorization.
        let deniedReveal = try await browser.revealStoredRecoveryCode()
        if case .denied(let message) = deniedReveal {
            #expect(message.contains("cancelled"))
        } else {
            Issue.record("Expected .denied from DriveBrowser.revealStoredRecoveryCode(), got \(deniedReveal)")
        }

        let deniedRotate = await browser.authorizeRecoveryCodeRotation()
        if case .denied = deniedRotate {
            // Expected
        } else {
            Issue.record("Expected .denied from DriveBrowser.authorizeRecoveryCodeRotation(), got \(deniedRotate)")
        }

        // Passing an authenticated owner check reveals the code and authorizes rotation.
        let revealed = try await browser.revealStoredRecoveryCode(
            authenticator: StubDeviceOwnerAuthenticator(result: .authenticated(.touchID))
        )
        #expect(revealed == .revealed(code: vaultCode, method: .touchID))

        let authorized = await browser.authorizeRecoveryCodeRotation(
            authenticator: StubDeviceOwnerAuthenticator(result: .authenticated(.password))
        )
        #expect(authorized == .authorized(.password))
    }

    @Test func archiveRecoveryCardIncludesFilenameAndRoundTripsToCanonicalV2Code() throws {
        let generated = try LabyrinthFrames.generateCode()
        let parsed = try #require(LabyrinthRecoveryCode.parse(generated))
        let archiveFilename = "ATProtoDrive 2026-12-28 1A2B3C4D.atdlock"

        let cardText = LabyrinthRecoveryCode.formatRecoveryCardText(
            code: parsed,
            archiveFilename: archiveFilename
        )
        #expect(cardText.contains("Encrypted Backup Recovery Card"))
        #expect(cardText.contains(archiveFilename))
        #expect(cardText.contains(parsed.groupedHyphenated))

        let defaultCardFile = LabyrinthRecoveryCardExporter.defaultFilename(archiveFilename: archiveFilename)
        #expect(defaultCardFile == "ATProtoDrive 2026-12-28 1A2B3C4D-Recovery-Card.txt")

        let imported = try #require(LabyrinthRecoveryCode.extract(fromFileContents: cardText))
        #expect(imported == parsed)
        #expect(imported.canonicalV2Code == generated)
    }

    @Test func writeCardEnforcesPrivateFilePermissionsAndPreservesParentDirectory() throws {
        let original = try #require(LabyrinthRecoveryCode.parse(Self.sampleSpaceGroupedCode))
        let fm = FileManager.default
        let dir = fm.temporaryDirectory
            .appendingPathComponent("ATProtoDriveRecoveryCardExport-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        let initialParentMode = try fm.attributesOfItem(atPath: dir.path)[.posixPermissions] as? Int
        #expect(initialParentMode == 0o755)

        let cardURL = dir.appendingPathComponent("ATProtoDrive-Recovery-Card.txt", isDirectory: false)
        try LabyrinthRecoveryCardExporter.writeCard(
            code: original,
            accountHandle: "alice.bsky.social",
            spaceURI: Self.sampleSpaceURI,
            to: cardURL
        )

        let contents = try String(contentsOf: cardURL, encoding: .utf8)
        let extracted = try #require(LabyrinthRecoveryCode.extract(fromFileContents: contents))
        #expect(extracted == original)

        let fileMode = try fm.attributesOfItem(atPath: cardURL.path)[.posixPermissions] as? Int
        let fileExcluded = try cardURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        let finalParentMode = try fm.attributesOfItem(atPath: dir.path)[.posixPermissions] as? Int

        #expect(fileMode == 0o600)
        #expect(fileExcluded == true)
        #expect(finalParentMode == initialParentMode)
    }

    /// A save panel lets the sandboxed app write the picked file and nothing beside it.
    /// A folder that refuses new entries stands in for that here.
    @Test func writeCardTouchesOnlyThePickedFile() throws {
        let original = try #require(LabyrinthRecoveryCode.parse(Self.sampleSpaceGroupedCode))
        let fm = FileManager.default
        let dir = fm.temporaryDirectory
            .appendingPathComponent("ATProtoDriveRecoveryCardPicked-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            try? fm.removeItem(at: dir)
        }
        let cardURL = dir.appendingPathComponent("card.txt", isDirectory: false)
        // Longer than a card, so leftovers of the replaced file would show.
        try Data(repeating: 0x78, count: 20_000).write(to: cardURL)
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)

        try LabyrinthRecoveryCardExporter.writeCard(code: original, accountHandle: "alice.bsky.social", to: cardURL)

        let contents = try String(contentsOf: cardURL, encoding: .utf8)
        #expect(!contents.contains("xxxx"))
        #expect(LabyrinthRecoveryCode.extract(fromFileContents: contents) == original)
        #expect(try fm.attributesOfItem(atPath: cardURL.path)[.posixPermissions] as? Int == 0o600)
        #expect(try fm.contentsOfDirectory(atPath: dir.path) == ["card.txt"])

        #expect(throws: (any Error).self) {
            try LabyrinthRecoveryCardExporter.writeCard(code: original, to: dir.appendingPathComponent("refused.txt"))
        }
    }

    @Test func recoveryCardSaysWhenOnlyRecordingItIsLeft() throws {
        let code = try #require(LabyrinthRecoveryCode.parse(Self.sampleSpaceGroupedCode))
        let challenge = try #require(LabyrinthRecoveryVerificationChallenge(code: code))
        func card(second: String, recorded: Bool) -> LabyrinthRecoveryCardView {
            LabyrinthRecoveryCardView(
                code: code,
                challenge: challenge,
                firstAnswer: .constant(challenge.expectedFirst),
                secondAnswer: .constant(second),
                hasRecordedCard: .constant(recorded)
            )
        }
        #expect(card(second: challenge.expectedSecond, recorded: false).needsRecordedCard)
        #expect(!card(second: "", recorded: false).needsRecordedCard)
        #expect(!card(second: challenge.expectedSecond, recorded: true).needsRecordedCard)
        #expect(card(second: challenge.expectedSecond, recorded: true).isReady)
    }

    @Test func copyRecoveryCodeUsesTransientClipboardAndAutoClearDelay() throws {
        final class ScheduledBox: @unchecked Sendable {
            let lock = NSLock()
            var delay: TimeInterval?
            var clear: (@Sendable () -> Void)?
        }

        let pasteboard = InMemoryPasteboard()
        let scheduled = ScheduledBox()

        let generation = PasteboardHelper.copySecret(
            Self.sampleHyphenGroupedCode,
            clearAfter: TimeInterval(DriveCodeCopyFeedback.lifetime),
            pasteboard: pasteboard,
            schedule: { delay, block in
                scheduled.lock.lock()
                scheduled.delay = delay
                scheduled.clear = block
                scheduled.lock.unlock()
            }
        )

        #expect(generation != nil)
        #expect(pasteboard.readString() == Self.sampleHyphenGroupedCode)
        scheduled.lock.lock()
        let delay = scheduled.delay
        let clear = scheduled.clear
        scheduled.lock.unlock()
        #expect(delay == TimeInterval(DriveCodeCopyFeedback.lifetime))
        #expect(DriveCodeCopyFeedback.lifetime == 60)

        clear?()
        #expect(pasteboard.readString() == nil)
    }

    @Test func teamDriveCreationCeremonyParsesGatesChallengeExportsCardAndHandsOffCanonicalV2Code() throws {
        let generated = try DriveSpaceCipher.generateRecoveryCode()
        #expect(generated.utf8.count == 49)

        let prepared = try #require(CreateTeamDriveSheet.prepareRecoveryCeremony(from: generated))
        #expect(prepared.code.isValid)
        #expect(prepared.code.canonicalV2Code == generated)
        #expect(prepared.code.canonicalV2Code.utf8.count == 49)
        #expect(CreateTeamDriveSheet.prepareRecoveryCeremony(from: "not-a-valid-code") == nil)

        // Planned Team Drive space URI updates dynamically when groupDID or skey changes,
        // and returns nil for invalid DIDs or empty skeys.
        let initialSpaceURI = try #require(
            CreateTeamDriveSheet.plannedTeamDriveSpaceURI(
                groupDID: " did:plc:teamgroup1 ",
                skey: " eng-docs "
            )
        )
        #expect(initialSpaceURI == "at:space/did:plc:teamgroup1/\(DriveV3GroupHost.teamDriveSpaceType)/eng-docs")

        let updatedSpaceURI = try #require(
            CreateTeamDriveSheet.plannedTeamDriveSpaceURI(
                groupDID: "did:plc:teamgroup2",
                skey: "design-assets"
            )
        )
        #expect(updatedSpaceURI == "at:space/did:plc:teamgroup2/\(DriveV3GroupHost.teamDriveSpaceType)/design-assets")
        #expect(CreateTeamDriveSheet.plannedTeamDriveSpaceURI(groupDID: "invalid", skey: "eng-docs") == nil)
        #expect(CreateTeamDriveSheet.plannedTeamDriveSpaceURI(groupDID: "did:plc:teamgroup1", skey: "   ") == nil)

        // Two-segment challenge requires both prompted groups to match.
        let challenge = prepared.challenge
        let firstExpected = prepared.code.segment(at: challenge.firstIndex)
        let secondExpected = prepared.code.segment(at: challenge.secondIndex)
        #expect(!challenge.isSatisfied(first: "", second: ""))
        #expect(!challenge.isSatisfied(first: firstExpected, second: ""))
        #expect(!challenge.isSatisfied(first: "", second: secondExpected))
        #expect(challenge.isSatisfied(first: firstExpected.lowercased(), second: secondExpected.lowercased()))

        // Exported recovery card reflects the current Team Drive space URI and round-trips to the same code.
        let cardText = LabyrinthRecoveryCode.formatRecoveryCardText(
            code: prepared.code,
            accountHandle: "alice.bsky.social",
            spaceURI: updatedSpaceURI
        )
        #expect(cardText.contains("alice.bsky.social"))
        #expect(cardText.contains(updatedSpaceURI))
        let extracted = try #require(LabyrinthRecoveryCode.extract(fromFileContents: cardText))
        #expect(extracted == prepared.code)

        // Canonical v2 code hands off cleanly into DriveSpaceCipher for the Team Drive space.
        let descriptor = try DriveSpaceCipher.makeDescriptor(
            spaceURI: updatedSpaceURI,
            recoveryCode: prepared.code.canonicalV2Code
        )
        try DriveSpaceCipher.verify(
            descriptor: descriptor,
            spaceURI: updatedSpaceURI,
            recoveryCode: extracted.canonicalV2Code
        )
    }

    @Test func revealedRecoveryCodeCopyFeedsCopyFeedbackAndClearsOnPasteboardChange() throws {
        let pasteboard = InMemoryPasteboard()
        let scheduledActions = OSAllocatedUnfairLock<[@Sendable () -> Void]>(initialState: [])
        let schedule: SecurePasteboard.Scheduler = { _, action in
            scheduledActions.withLock { $0.append(action) }
        }

        var feedback = DriveCodeCopyFeedback()
        let firstGeneration = try #require(
            PasteboardHelper.copySecret(
                Self.sampleHyphenGroupedCode,
                pasteboard: pasteboard,
                schedule: schedule
            )
        )
        feedback.record(firstGeneration)
        #expect(feedback.generation == firstGeneration)
        #expect(feedback.hasCopied)
        #expect(pasteboard.readString() == Self.sampleHyphenGroupedCode)
        #expect(pasteboard.markerTypes.contains(SecurePasteboard.concealedType))
        #expect(pasteboard.markerTypes.contains(SecurePasteboard.transientType))

        feedback.refresh(observing: firstGeneration, current: PasteboardHelper.changeCount(pasteboard: pasteboard))
        #expect(feedback.generation == firstGeneration)

        // Overwriting the clipboard before expiry clears the transient "Copied" state.
        #expect(PasteboardHelper.copyString("unrelated clipboard entry", pasteboard: pasteboard))
        feedback.refresh(observing: firstGeneration, current: PasteboardHelper.changeCount(pasteboard: pasteboard))
        #expect(feedback.generation == nil)
        #expect(feedback.hasCopied)

        // Copying with DriveCodeCopyFeedback.lifetime also marks concealed/transient and clears on expiry.
        let secondGeneration = try #require(
            PasteboardHelper.copySecret(
                Self.sampleHyphenGroupedCode,
                clearAfter: TimeInterval(DriveCodeCopyFeedback.lifetime),
                pasteboard: pasteboard,
                schedule: schedule
            )
        )
        feedback.record(secondGeneration)
        #expect(feedback.generation == secondGeneration)
        #expect(pasteboard.markerTypes.contains(SecurePasteboard.concealedType))
        #expect(pasteboard.markerTypes.contains(SecurePasteboard.transientType))

        let autoClear = try #require(scheduledActions.withLock { $0.last })
        autoClear()
        #expect(pasteboard.readString() == nil)
        feedback.refresh(observing: secondGeneration, current: PasteboardHelper.changeCount(pasteboard: pasteboard))
        #expect(feedback.generation == nil)
    }

    @MainActor
    @Test func captureVisualVerificationSnapshotsWhenEnabled() async throws {
        let env = ProcessInfo.processInfo.environment
        let outputDir: URL
        if let customPath = env["ATD_CAPTURE_DIR"], !customPath.isEmpty {
            outputDir = URL(fileURLWithPath: customPath, isDirectory: true)
        } else if env["ATD_CAPTURE_VISUALS"] == "1" {
            outputDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("atd-vault-sharing-visuals", isDirectory: true)
        } else {
            return
        }
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        print("ATD_VISUAL_CAPTURE_DIR=\(outputDir.path)")

        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root.appendingPathComponent("Drive"), isSample: true)
        try await DriveSample.seed(library.disk)
        let snapshot = try await library.disk.load()

        let suite = "ATProtoDrive.VisualQA." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let accountStore = AccountStore(userDefaults: defaults)
        let queue = TransferQueue.inMemory()

        // 1. Labyrinth Recovery Card & Code Field (Dark & Light)
        let parsedCode = try #require(LabyrinthRecoveryCode.parse(Self.sampleSpaceGroupedCode))
        let challenge = try #require(LabyrinthRecoveryVerificationChallenge(code: parsedCode))
        let ceremonyView = VStack(spacing: 18) {
            VStack(spacing: 8) {
                LabyrinthVaultEmblem()
                Text("Labyrinth Vault Ceremony")
                    .font(.title2.bold())
                Text("End-to-end encrypted on this Mac before upload.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            LabyrinthTrustSummaryCard(isTeamDrive: false, compact: true)
            LabyrinthRecoveryCardView(
                code: parsedCode,
                challenge: challenge,
                accountHandle: "alice.bsky.social",
                spaceURI: Self.sampleSpaceURI,
                firstAnswer: .constant(parsedCode.segment(at: challenge.firstIndex)),
                secondAnswer: .constant(""),
                hasRecordedCard: .constant(true)
            )
            LabyrinthRecoveryCodeField(
                code: .constant(LabyrinthRecoveryCode(segments: ["20LCZ", "D9EE3", "7ZW", "", "", "", "", ""])),
                validationMessage: .constant(nil),
                autoFocus: false
            )
        }
        .padding(24)
        .frame(width: 460)
        .background(DriveTheme.workspaceCanvas)

        try await renderSnapshot(ceremonyView, size: CGSize(width: 460, height: 820), dark: true, to: outputDir.appendingPathComponent("vault-ceremony-dark.png"))
        try await renderSnapshot(ceremonyView, size: CGSize(width: 460, height: 820), dark: false, to: outputDir.appendingPathComponent("vault-ceremony-light.png"))

        // 2. Reviewed Finder Update Sheet (Dark & Light)
        let noteURL = try folder.file("Design/Color reference.txt", bytes: Data("Updated palette\nAccent Cobalt #0a84ff\nVault Indigo #5e5ce6\n".utf8))
        _ = try folder.file("Design/Sketches/Proposal.txt", bytes: Data("New proposal draft\n".utf8))
        let olderURL = try folder.file("Design/Site outline.md", bytes: Data("# Earlier draft\nOld section\n".utf8))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_500_000_000)], ofItemAtPath: olderURL.path)
        let collisionURL = try folder.file("Receipts", bytes: Data("Folder collision file".utf8))
        let plan = try await DriveFinderUpdate.compare(
            [noteURL.deletingLastPathComponent(), collisionURL],
            into: nil,
            catalog: snapshot,
            storage: library.disk
        )
        let finderBrowser = DriveBrowser(storage: library.disk, library: library, queue: queue)
        await finderBrowser.load()
        let finderSheet = DriveFinderUpdateSheet(plan: plan, model: finderBrowser)
        try await renderSnapshot(finderSheet, size: CGSize(width: 960, height: 620), dark: true, to: outputDir.appendingPathComponent("finder-update-dark.png"))
        try await renderSnapshot(finderSheet, size: CGSize(width: 960, height: 620), dark: false, to: outputDir.appendingPathComponent("finder-update-light.png"))

        // 3. Account Onboarding Sheet (Dark & Light)
        let onboarding = AddAccountView()
            .environment(accountStore)
        try await renderSnapshot(onboarding, size: CGSize(width: 450, height: 470), dark: true, to: outputDir.appendingPathComponent("account-onboarding-dark.png"))
        try await renderSnapshot(onboarding, size: CGSize(width: 450, height: 470), dark: false, to: outputDir.appendingPathComponent("account-onboarding-light.png"))

        // 4. Create Team Drive Sheet & Shared Role Badges (Dark)
        let client = await ATProtoClient(baseURL: URL(string: "https://example.invalid")!)
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: client))
        let credentials = SpaceCredentialManager(client: client, resolver: resolver)
        let synthAccount = AccountStore.Account(
            id: "did:plc:4hqjfn7m6n5hno3doamuhgef",
            handle: "alice.spaces.example",
            client: client,
            credentials: credentials,
            authMode: .cab
        )
        let teamSheet = CreateTeamDriveSheet(account: synthAccount, model: TeamDrivesModel()) { _ in }
            .environment(accountStore)
        try await renderSnapshot(teamSheet, size: CGSize(width: 560, height: 620), dark: true, to: outputDir.appendingPathComponent("team-drive-create-dark.png"))

        // 5. Active Labyrinth Vault Sheet & Offline Conflict Resolution Sheet (Dark & Light)
        let host = DriveV3FakeHost()
        let vaultCode = try DriveSpaceCipher.generateRecoveryCode()
        let desk = try DriveV3Desk(host, in: folder.root.appendingPathComponent("VaultDesk"), code: vaultCode)
        let v3Storage = try desk.storage()
        _ = try await v3Storage.create(recoveryCode: vaultCode)
        let seedFile = try await DriveFiles.text("Initial roadmap\n", named: "Roadmap.md", parent: nil, catalog: v3Storage.load(), storage: v3Storage)
        let roadmapID = try #require(seedFile.selection.first)

        let cloudLibrary = DriveLibrary(root: folder.root.appendingPathComponent("CloudDrive"))
        let replica = cloudLibrary.replica(for: synthAccount.id)
        _ = try await replica.sync(with: v3Storage, owner: synthAccount.id, enable: true)
        _ = try await DriveFiles.text("Local Mac edit\nAdded Q4 launch dates\n", named: "Roadmap.md", parent: nil, catalog: replica.load(), storage: replica, replacing: roadmapID)
        _ = try await DriveFiles.text("Server edit from laptop\nAdjusted milestones\n", named: "Roadmap.md", parent: nil, catalog: v3Storage.load(), storage: v3Storage, replacing: roadmapID)

        let conflictBrowser = DriveBrowser(storage: v3Storage, library: cloudLibrary, account: synthAccount, queue: queue)
        await conflictBrowser.load(synchronize: true)
        let conflictDeadline = ContinuousClock.now.advanced(by: .seconds(10))
        while conflictBrowser.busy != nil && ContinuousClock.now < conflictDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        let conflictSettled = conflictBrowser.busy == nil
        #expect(conflictSettled, "conflictBrowser remained busy: \(String(describing: conflictBrowser.busy))")

        let encryptionSheet = DriveEncryptionSheet(model: conflictBrowser)
        try await renderSnapshot(encryptionSheet, size: CGSize(width: 460, height: 590), dark: true, to: outputDir.appendingPathComponent("vault-encryption-sheet-dark.png"))
        try await renderSnapshot(encryptionSheet, size: CGSize(width: 460, height: 590), dark: false, to: outputDir.appendingPathComponent("vault-encryption-sheet-light.png"))

        let offlineSheet = DriveOfflineSheet(model: conflictBrowser)
        try await renderSnapshot(offlineSheet, size: CGSize(width: 650, height: 560), dark: true, to: outputDir.appendingPathComponent("offline-conflicts-dark.png"))
        try await renderSnapshot(offlineSheet, size: CGSize(width: 650, height: 560), dark: false, to: outputDir.appendingPathComponent("offline-conflicts-light.png"))
    }

    @MainActor
    private func renderSnapshot<V: View>(_ rootView: V, size: CGSize, dark: Bool, to url: URL) async throws {
        ensureAppKitInitialized()
        let appearance = try #require(NSAppearance(named: dark ? .darkAqua : .aqua))
        let hosting = NSHostingView(rootView: rootView.environment(\.colorScheme, dark ? .dark : .light))
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.appearance = appearance

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        window.contentView = hosting
        window.orderBack(nil)
        defer { window.close() }

        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(250))
        hosting.layoutSubtreeIfNeeded()

        let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        #expect(png.count > 4_000)
        try png.write(to: url)
    }
}
