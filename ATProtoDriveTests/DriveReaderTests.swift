import Foundation
import Petrel
import Testing
@testable import ATProtoDrive
@testable import DriveCore

private actor DriveTestMembers {
    typealias Member = ComAtprotoMemberspaceDefs.Member
    var grants: [Member] = []

    func replace(with members: [Member]) { grants = members }

    func list(_ input: ComAtprotoMemberspaceListMembers.Parameters) -> ComAtprotoMemberspaceListMembers.Output {
        if input.cursor == nil, grants.count > 1 {
            return .init(cursor: "remaining", members: Array(grants.prefix(1)))
        }
        return .init(cursor: nil, members: Array(grants.dropFirst(input.cursor == nil ? 0 : 1)))
    }
}

@Suite("Sharing current copies with a reviewed set of readers")
struct DriveReaderTests {
    static let owner = "did:plc:abcdefghijklmnopqrstuvwx"
    static let first = "did:plc:bcdefghijklmnopqrstuvwxy"
    static let second = "did:plc:cdefghijklmnopqrstuvwxyz"

    private func access(_ store: DriveTestMembers) throws -> DriveShareAccess {
        let ref = try SpaceRef(spaceDID: Self.owner, spaceType: SpaceDriveStorage.shareType, skey: "test")
        return try DriveShareAccess(ref: ref, owner: Self.owner, validate: {}, list: { await store.list($0) },
                                    remove: { _ in Issue.record("Unexpected removal") })
    }

    @Test func recipientReviewBindsHandlesToUniqueIdentifiersAndSender() async throws {
        let readers = try await DriveReaders.resolve("  @bob.test,\n \(Self.second) ", owner: Self.owner) { name in
            #expect(name == "bob.test")
            return Self.first
        }
        #expect(readers.people.map(\.entered) == ["@bob.test", Self.second])
        #expect(readers.people.map(\.did) == [Self.first, Self.second])
        for unsupported in [" , ", "@", Self.owner, "bob.test, \(Self.first)", "\(Self.first) \(Self.first)",
                            Array(repeating: "bob.test", count: 101).joined(separator: ",")] {
            await #expect(throws: DriveError.invalidReaders) {
                try await DriveReaders.resolve(unsupported, owner: Self.owner) { _ in Self.first }
            }
        }
        let wrong = try await DriveReaders.resolve(Self.first, owner: Self.second) { _ in Self.first }
        let target = try access(DriveTestMembers())
        await #expect(throws: DriveError.accountChanged) {
            try await target.grantInitialAccess(wrong) { _ in Issue.record("Account mismatch must fail before any write") }
        }
    }

    @Test func aLostGrantReplyNeedsAnExactPaginatedReadback() async throws {
        let server = DriveTestMembers()
        let target = try access(server)
        let readers = try await DriveReaders.resolve("\(Self.first),\(Self.second)", owner: Self.owner) { _ in Self.first }
        let granted = try await target.grantInitialAccess(readers) { input in
            #expect(input.space == target.ref)
            #expect(input.members.map { $0.did.description } == [Self.first, Self.second])
            #expect(input.members.allSatisfy { $0.read && !$0.write })
            await server.replace(with: input.members)
            throw URLError(.networkConnectionLost)
        }
        #expect(granted.map(\.did) == [Self.first, Self.second])
        await #expect(throws: DriveError.wrongPolicy) {
            try await target.grantInitialAccess(readers) { _ in Issue.record("Existing copy must stay unchanged") }
        }
    }

    @Test func missingExtraOrWritableRecipientsCannotBeReportedAsSuccessful() async throws {
        let server = DriveTestMembers()
        let target = try access(server)
        let readers = try await DriveReaders.resolve(Self.first, owner: Self.owner) { _ in Self.first }
        let bob = try DID(didString: Self.first), another = try DID(didString: Self.second)
        let wanted = DriveTestMembers.Member(did: bob, read: true, write: false)
        let notAllowed: [[DriveTestMembers.Member]] = [
            [], [wanted, .init(did: another, read: true, write: false)],
            [.init(did: bob, read: false, write: false)], [.init(did: bob, read: true, write: true)]
        ]
        for actual in notAllowed {
            await server.replace(with: [])
            await #expect(throws: DriveError.unconfirmedShare) {
                try await target.grantInitialAccess(readers) { _ in await server.replace(with: actual) }
            }
        }
    }

    @Test func incompleteOrPreviouslyUsedDestinationsCannotAcquireReaders() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let persisted = try await DriveFiles.text("secret", named: "Journal", parent: nil, catalog: DriveCatalog(), storage: folder.disk)
        let readers = try await DriveReaders.resolve(Self.first, owner: Self.owner) { _ in Self.first }
        let server = DriveTestMembers()
        let access = try access(server)
        let storage = DriveTestSpace()
        await storage.usePolicy(.memberList(publicRead: false, publicWrite: false, allowedApps: [], publishPolicy: false, publishMembers: false))
        let target = storage.drive(.outgoing)
        var starred = persisted.catalog
        try starred.star(persisted.selection, value: true)
        await #expect(throws: DriveError.wrongPolicy) {
            try await access.publish(starred, from: folder.disk, to: target, readers: readers) { _ in Issue.record("Unexpected grant") }
        }
        let clean = try persisted.catalog.projection(of: persisted.selection)
        await storage.refuseWrites(after: 1)
        await #expect(throws: (any Error).self) {
            try await access.publish(clean, from: folder.disk, to: target, readers: readers) { _ in Issue.record("Partial upload") }
        }
        #expect(try await access.members().isEmpty)
        await storage.refuseWrites(after: nil)
        _ = try await target.save(DriveCatalog())
        await #expect(throws: DriveError.wrongPolicy) {
            try await access.publish(clean, from: folder.disk, to: target, readers: readers) { _ in Issue.record("Stale copy") }
        }
    }
}
