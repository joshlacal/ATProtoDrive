import DriveLabyrinth
import Foundation
import Testing
@testable import ATProtoDrive
@testable import DriveCore

struct DriveV3KeysTests {
    private let spaceA = "at:space/did:plc:alice/blue.catbird.drive.library/main"
    private let spaceB = "at:space/did:plc:bob/blue.catbird.drive.library/main"

    @Test func recordsOnlyOpenAtTheirOwnAddress() throws {
        let keys = DriveV3Keys.generate(space: spaceA)
        let id = UUID(), key = try keys.recordKey(.item, id: id)
        let sealed = try keys.seal(Data("x".utf8), .item, key: key)
        #expect(key.count == 64)
        #expect(try keys.open(sealed, .item, key: key) == Data("x".utf8))
        #expect(throws: DriveError.invalidData) { try keys.open(sealed, .content, key: key) }
        #expect(throws: DriveError.invalidData) { try keys.open(sealed, .item, key: String(repeating: "0", count: 64)) }
        #expect(try keys.recordKey(.item, id: id) != keys.recordKey(.content, id: id))
        #expect(throws: DriveError.invalidData) { try keys.recordKey(.head, id: id) }
    }

    @Test func aDriveKeyOnlyWorksInItsOwnSpace() throws {
        let drive = Data(repeating: 9, count: 32)
        let first = try DriveV3Keys(drive: drive, space: spaceA)
        let second = try DriveV3Keys(drive: drive, space: spaceB)
        let sealed = try first.seal(Data("x".utf8), .head, key: "000000000001")
        #expect(throws: DriveError.invalidData) { try second.open(sealed, .head, key: "000000000001") }
        #expect(throws: DriveError.invalidData) { try DriveV3Keys(drive: drive.dropLast(), space: spaceA) }
    }

    @Test func vaultOpensWithItsCodeOnly() throws {
        let code = try DriveSpaceCipher.generateRecoveryCode(), keys = DriveV3Keys.generate(space: spaceA)
        let vault = try DriveV3Vault.fromRecord(keys.vault(recoveryCode: code).toRecord())
        let opened = try vault.open(space: spaceA, recoveryCode: " \(code)\n")
        let id = UUID()
        #expect(try opened.recordKey(.item, id: id) == keys.recordKey(.item, id: id))
        #expect(throws: DriveError.invalidCode) { try vault.open(space: spaceB, recoveryCode: code) }
        #expect(throws: DriveError.invalidCode) {
            try vault.open(space: spaceA, recoveryCode: DriveSpaceCipher.generateRecoveryCode())
        }
        #expect(throws: DriveError.invalidCode) { try keys.vault(recoveryCode: "not a code") }
    }

    @Test func aPartOpensAnywhereWithItsKey() throws {
        let plain = Data(repeating: 5, count: 3_932_160)
        let key = Data(repeating: 1, count: 32)
        let sealed = try DriveV3Part.seal(plain, key: key)
        #expect(sealed.count == plain.count + DriveSpaceCipher.overhead)
        #expect(try DriveV3Part.open(sealed, key: key) == plain)
        #expect(throws: DriveError.invalidData) { try DriveV3Part.open(sealed, key: Data(repeating: 2, count: 32)) }
    }

    @Test func journalKeysBindToSpaceAndVersion() throws {
        let drive = Data(repeating: 7, count: 32)
        let keysA = try DriveV3Keys(drive: drive, space: spaceA)
        let keysB = try DriveV3Keys(drive: drive, space: spaceB)
        let otherDrive = try DriveV3Keys(drive: Data(repeating: 8, count: 32), space: spaceA)
        let versionA = UUID(), versionB = UUID()
        let partKey = Data((0..<32).map { UInt8($0 + 1) })

        let sealed = try keysA.sealJournal(partKey, version: versionA)
        #expect(sealed != partKey)
        #expect(try keysA.openJournal(sealed, version: versionA) == partKey)
        #expect(throws: DriveError.invalidData) { try keysA.openJournal(sealed, version: versionB) }
        #expect(throws: DriveError.invalidData) { try keysB.openJournal(sealed, version: versionA) }
        #expect(throws: DriveError.invalidData) { try otherDrive.openJournal(sealed, version: versionA) }
    }

    @Test func vaultRejectsOversizedRecoveryCodes() throws {
        let code = try DriveSpaceCipher.generateRecoveryCode()
        let keys = DriveV3Keys.generate(space: spaceA)
        let vault = try keys.vault(recoveryCode: code)
        let oversized = String(repeating: "A", count: 512)

        #expect(throws: DriveError.invalidCode) { try keys.vault(recoveryCode: oversized) }
        #expect(throws: DriveError.invalidCode) { try vault.open(space: spaceA, recoveryCode: oversized) }
    }

    @Test func partRejectsNon32ByteKeys() throws {
        let plain = Data("hello".utf8)
        let validKey = Data(repeating: 3, count: 32)
        let sealed = try DriveV3Part.seal(plain, key: validKey)

        for invalidKey in [Data(), Data(repeating: 3, count: 31), Data(repeating: 3, count: 33)] {
            #expect(throws: DriveError.invalidData) { try DriveV3Part.seal(plain, key: invalidKey) }
            #expect(throws: DriveError.invalidData) { try DriveV3Part.open(sealed, key: invalidKey) }
        }
    }

    @Test func labyrinthClearScrubsBuffersLargerThan256Bytes() {
        var buffer = [UInt8](repeating: 0x5A, count: 512)
        buffer.withUnsafeMutableBufferPointer { atd_labyrinth_clear($0.baseAddress, $0.count) }
        #expect(buffer.allSatisfy { $0 == 0 })
    }
}
