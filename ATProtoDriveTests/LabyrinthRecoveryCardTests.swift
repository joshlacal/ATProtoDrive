import Foundation
import Testing
@testable import ATProtoDrive
@testable import DriveCore

struct LabyrinthRecoveryCardTests {
    private static let code = "20LCZ-D9EE3-7ZW3D-NTV6M-E8H6T-KNTD4-6NC9P-12TJQ"
    private static let newerDrive = "at:space/did:plc:alice/blue.catbird.drive.library/main"
    private static let olderDrive = "at:space/did:plc:alice/blue.catbird.drive.library/self"
    /// The layout Catbird writes for encrypted chat.
    private static let chatCard = """
    Catbird Encrypted Chat Recovery Code
    Account: @alice.example (did:plc:alice)
    Created: 2026-12-09T23:06:39Z

    20LC ZD9E E37Z W3DN TV6M E8H6 TKNT D46N C9P1 2TJQ

    Keep this code in a safe place (such as a password manager or printed copy).
    Anyone with this code can unlock your encrypted chat backup.
    """

    private static func card(handle: String? = nil, space: String? = nil, backup: String? = nil) throws -> LabyrinthRecoveryCard {
        let parsed = try #require(LabyrinthRecoveryCode.parse(code))
        return try #require(LabyrinthRecoveryCard.parse(LabyrinthRecoveryCode.formatRecoveryCardText(
            code: parsed, accountHandle: handle, spaceURI: space, archiveFilename: backup
        )))
    }

    @Test func chatCodesOpenNeitherDrivesNorBackups() throws {
        let card = try #require(LabyrinthRecoveryCard.parse(Self.chatCard))
        #expect(card.kind == .catbirdChat)
        for destination in [LabyrinthRecoveryCard.Destination.drive(handle: "alice.example", spaceURI: Self.newerDrive), .backup] {
            #expect(card.mismatch(with: destination)?.contains("Catbird encrypted chat") == true)
        }
    }

    @Test func pastingAChatCardExplainsItselfAndLeavesTheFieldAlone() {
        var field = LabyrinthRecoveryCode()
        let result = field.applyEdit(Self.chatCard, at: 0)
        #expect(field.isEmpty)
        #expect(result.issue?.message.contains("Catbird encrypted chat") == true)
    }

    @Test func aCardForAnotherAccountNamesBothAccounts() throws {
        let message = try #require(try Self.card(handle: "bob.example")
            .mismatch(with: .drive(handle: "alice.example", spaceURI: Self.newerDrive)))
        #expect(message.contains("bob.example"))
        #expect(message.contains("alice.example"))
    }

    @Test func aBackupCardIsNotForADrive() throws {
        let card = try Self.card(backup: "Photos.atdlock")
        #expect(card.kind == .backup(name: "Photos.atdlock"))
        #expect(card.mismatch(with: .drive(handle: "alice.example", spaceURI: Self.newerDrive))?.contains("Photos.atdlock") == true)
        #expect(card.mismatch(with: .backup) == nil)
    }

    @Test func theSpaceDecidesBeforeTheHandle() throws {
        // The same account can have an older drive with its own code.
        #expect(try Self.card(handle: "alice.example", space: Self.olderDrive)
            .mismatch(with: .drive(handle: "alice.example", spaceURI: Self.newerDrive)) != nil)
        // A renamed account still owns the same drive.
        #expect(try Self.card(handle: "old-name.example", space: Self.newerDrive)
            .mismatch(with: .drive(handle: "alice.example", spaceURI: Self.newerDrive)) == nil)
    }

    @Test func matchingAndUnlabeledCodesGiveNoWarning() throws {
        let drive = LabyrinthRecoveryCard.Destination.drive(handle: "alice.example", spaceURI: Self.newerDrive)
        #expect(try Self.card(handle: "@Alice.Example").mismatch(with: drive) == nil)
        #expect(try Self.card().mismatch(with: drive) == nil)
        let bare = try #require(LabyrinthRecoveryCard.parse(Self.code))
        #expect(bare.kind == .unlabeled)
        #expect(bare.mismatch(with: drive) == nil)
        #expect(LabyrinthRecoveryCard.parse("No code here.") == nil)
    }

    @Test func aWrongCodeIsNotDescribedAsABackupProblem() {
        let message = DriveBrowser.describe(DriveError.invalidCode)
        #expect(!message.contains("came with this backup"))
        #expect(message.contains("doesn’t match"))
        // Screens look for this phrase to offer the unlock action.
        #expect(message.contains("recovery code"))
    }
}
