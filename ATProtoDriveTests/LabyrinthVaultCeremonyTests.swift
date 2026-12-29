import Foundation
import Testing
@testable import ATProtoDrive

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
}
