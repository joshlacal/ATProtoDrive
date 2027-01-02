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

    @Test func resolveRunsConcurrentlyPreservesOrderRejectsDuplicatesAndPropagatesCancellation() async throws {
        actor LookupTracker {
            private var active = 0
            private var peak = 0
            private var started = 0
            private var waitTarget = 0
            private var waitContinuation: CheckedContinuation<Void, Never>?

            func enter() -> Int {
                started += 1
                active += 1
                peak = max(peak, active)
                if waitTarget > 0, started >= waitTarget, let continuation = waitContinuation {
                    waitContinuation = nil
                    waitTarget = 0
                    continuation.resume()
                }
                return started
            }

            func leave() { active -= 1 }
            func stats() -> (peak: Int, started: Int) { (peak, started) }

            func waitForStarted(_ target: Int) async {
                if started >= target { return }
                waitTarget = target
                await withCheckedContinuation { continuation in
                    if started >= target {
                        continuation.resume()
                    } else {
                        waitContinuation = continuation
                    }
                }
            }
        }

        let mapping: [(entered: String, handle: String, did: String)] = (0..<8).map { index in
            let pad = String(repeating: Character(UnicodeScalar(97 + index)!), count: 24)
            return ("@user\(index).test", "user\(index).test", "did:plc:\(pad)")
        }
        let didByHandle = Dictionary(uniqueKeysWithValues: mapping.map { ($0.handle, $0.did) })
        let delayByHandle = Dictionary(uniqueKeysWithValues: mapping.enumerated().map { index, item in
            // Earlier handles take longer so lookups finish out of order.
            (item.handle, Duration.milliseconds(10 + (7 - index) * 8))
        })

        let tracker = LookupTracker()
        let input = mapping.map(\.entered).joined(separator: ", ")
        let resolved = try await DriveReaders.resolve(input, owner: Self.owner) { handle in
            _ = await tracker.enter()
            do {
                try await Task.sleep(for: delayByHandle[handle] ?? .milliseconds(10))
                await tracker.leave()
                return didByHandle[handle] ?? ""
            } catch {
                await tracker.leave()
                throw error
            }
        }
        let stats = await tracker.stats()
        #expect(stats.peak > 1)
        #expect(stats.peak <= DriveBlockRunner.defaultMaxConcurrency)
        #expect(resolved.people.map(\.entered) == mapping.map(\.entered))
        #expect(resolved.people.map(\.did) == mapping.map(\.did))

        // Duplicate DIDs resolved from distinct handles still fail with .invalidReaders.
        await #expect(throws: DriveError.invalidReaders) {
            try await DriveReaders.resolve("@a.test, @b.test", owner: Self.owner) { _ in Self.first }
        }

        // Invalid DIDs returned by lookup fail with .invalidReaders.
        await #expect(throws: DriveError.invalidReaders) {
            try await DriveReaders.resolve("@a.test, @b.test", owner: Self.owner) { handle in
                handle == "a.test" ? Self.first : "not-a-did"
            }
        }

        // Cancellation propagates promptly and stops queued lookups.
        let cancelTracker = LookupTracker()
        let task = Task {
            try await DriveReaders.resolve(input, owner: Self.owner) { handle in
                _ = await cancelTracker.enter()
                try await Task.sleep(for: .seconds(5))
                return didByHandle[handle] ?? ""
            }
        }
        await cancelTracker.waitForStarted(2)
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // Expected cancellation propagation.
        }
        #expect(await cancelTracker.stats().started <= DriveBlockRunner.defaultMaxConcurrency)
    }
}
