import Foundation
import os
import Petrel
import Testing
@testable import ATProtoDrive
@testable import DriveCore

/// Time that passes only when someone sleeps.
final class DriveV3TestClock: Clock {
    struct Instant: InstantProtocol {
        var offset = Duration.zero
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (left: Instant, right: Instant) -> Bool { left.offset < right.offset }
    }

    static let start = Date(timeIntervalSince1970: 1_798_000_000)
    private let state = OSAllocatedUnfairLock(initialState: (now: Instant(), sleeps: 0))

    var now: Instant { state.withLock { $0.now } }
    var sleeps: Int { state.withLock { $0.sleeps } }
    var minimumResolution: Duration { .zero }
    var date: Date { Self.start + now.offset / .seconds(1) }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        try Task.checkCancellation()
        state.withLock { $0 = (max($0.now, deadline), $0.sleeps + 1) }
        await Task.yield()
    }
}

struct DriveV3LimitTests {
    private actor Notes {
        private(set) var pauses: [Date?] = []
        func add(_ date: Date?) { pauses.append(date) }
    }

    private static let start = DriveV3TestClock.start
    private static let reset = String(Int(start.timeIntervalSince1970) + 200)

    private let host = DriveV3FakeHost()
    private let mac = DriveV3Mac()
    private let clock = DriveV3TestClock()
    private let notes = Notes()

    private func paced(stops: Bool = false) -> DriveV3PacedHost {
        let clock = clock, notes = notes
        return DriveV3PacedHost(host, policy: stops ? .stop : .wait { await notes.add($0) }, clock: clock, now: { clock.date })
    }

    private func created() async throws -> (code: String, state: DriveV3State) {
        let code = try DriveSpaceCipher.generateRecoveryCode()
        return try await (code, mac.store(host).create(recoveryCode: code))
    }

    private static func folder(_ name: String) -> DriveV3Edits {
        .init(put: [DriveV3Author.folder(name)], remove: [], contents: [], dropContents: [])
    }

    @Test(arguments: [
        (["retry-after": "90"], 90),
        (["ratelimit-limit": "10", "ratelimit-remaining": "0", "ratelimit-reset": reset], 200),
        (["ratelimit-reset": reset, "retry-after": "90"], 200),
        (["ratelimit-reset": reset, "retry-after": "300"], 300),
        // Neither can be used.
        (["ratelimit-reset": "1", "retry-after": "Wed, 21 Oct 2026 07:28:00 GMT"], 300),
        (["retry-after": "nan"], 300), (["retry-after": "0"], 300),
        // Drive asks again within a day, whatever the server says.
        (["retry-after": "inf"], 86_400), (["retry-after": "9e99"], 86_400),
    ] as [([String: String], Double)])
    func theServersTimeIsUsed(headers: [String: String], seconds: Double) async throws {
        await host.limit("rev", headers: headers)
        _ = try await paced().latestRev()
        #expect(await notes.pauses == [Self.start + seconds, nil])
    }

    @Test func withoutATimeTheWaitGrows() async throws {
        let paced = paced()
        await host.limit("rev", times: 4)
        _ = try await paced.latestRev()
        #expect(await notes.pauses.compactMap { $0 } == [5, 20, 80, 140].map { Self.start + $0 * 60 })
        // It starts over once the server has answered.
        let now = clock.date
        await host.limit("rev")
        _ = try await paced.latestRev()
        #expect(await notes.pauses.compactMap { $0 }.last == now + 300)
    }

    @Test func anUploadContinuesAfterWaiting() async throws {
        let (_, state) = try await created()
        let files = try DriveTestDirectory()
        defer { files.cleanUp() }
        let id = UUID(), block = DriveFormat.blockSize
        var data = Data(count: 100 * block)
        for index in 0..<100 { data[index * block] = UInt8(index) }
        let bytes = data
        await host.limit("upload", after: 5, headers: ["retry-after": "90"])
        await host.clearRequests()
        let next = try await mac.store(paced()).save(
            version: id, date: Self.start, size: Int64(bytes.count), reusing: [],
            journal: DriveV3Journal(file: files.root.appending(path: "uploads.json")), on: state, progress: { _, _ in },
            block: { bytes.subdata(in: $0 * block..<($0 + 1) * block) }
        ) { prepared in
            .init(put: [DriveV3Item(
                id: id, parent: nil, name: "File", kind: .file, created: Self.start, modified: Self.start,
                starred: false, trashedAt: nil, versions: [prepared.version]
            )], remove: [], contents: prepared.contents, dropContents: [])
        }
        #expect(next.entries.count == 1)
        #expect(await host.blobs.count == 10)
        #expect(await host.requests.filter { $0 == "upload" }.count == 11)
        #expect(await notes.pauses == [Self.start + 90, nil])
    }

    @Test func uploadsAtOnceShareOneWait() async throws {
        let paced = paced()
        await host.limit("upload", times: 4, together: true)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<4 { group.addTask { _ = try await paced.upload(Data([UInt8(index)])) } }
            try await group.waitForAll()
        }
        #expect(await host.blobs.count == 4)
        #expect(await notes.pauses == [Self.start + 300, nil])
    }

    @Test func aCommitContinuesAfterWaiting() async throws {
        let (_, state) = try await created()
        let before = await host.batches.count
        await host.limit("apply", headers: ["retry-after": "90"])
        await host.clearRequests()
        let next = try await mac.store(paced()).commit(Self.folder("One"), on: state)
        #expect(next.sequence == state.sequence + 1)
        #expect(await host.batches.count == before + 1)
        #expect(await host.requests.filter { $0 == "apply" }.count == 2)
    }

    @Test func aCommitDuringTheWaitIsAConflict() async throws {
        let (code, state) = try await created()
        let author = try await DriveV3Author(host, code: code), clock = clock
        let paced = DriveV3PacedHost(host, policy: .wait { until in
            if until != nil { try? await author.put([DriveV3Author.folder("Elsewhere")]) }
        }, clock: clock, now: { clock.date })
        await host.limit("apply")
        await #expect(throws: DriveError.conflict) {
            try await mac.store(paced).commit(Self.folder("Here"), on: state)
        }
        #expect(await host.stored(.item).count == 1)
    }

    @Test func stoppingThrowsAtOnce() async throws {
        let (_, state) = try await created()
        let paced = paced(stops: true), paused = DriveError.paused(until: Self.start + 90)
        await host.limit("apply", headers: ["retry-after": "90"])
        await #expect(throws: paused) { try await mac.store(paced).commit(Self.folder("One"), on: state) }
        // Nothing is sent before then.
        await host.clearRequests()
        await #expect(throws: paused) { try await paced.latestRev() }
        #expect(await host.requests.isEmpty)
        #expect(clock.sleeps == 0)
        #expect(await notes.pauses.isEmpty)
    }

    @Test func waitingCanBeCancelled() async throws {
        let (started, starting) = AsyncStream<Date?>.makeStream()
        let paced = DriveV3PacedHost(host, policy: .wait { starting.yield($0) })
        await host.limit("rev")
        let task = Task { try await paced.latestRev() }
        var pauses = started.makeAsyncIterator()
        let first = await pauses.next()
        #expect(first.flatMap { $0 } != nil)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        // Nobody is waiting any more.
        let second = await pauses.next()
        #expect(second == .some(nil))
        #expect(await host.requests == ["rev"])
    }

    @Test func otherErrorsAreNotRepeated() async throws {
        await host.setBusyUploads(1)
        await #expect(throws: ATProtoXRPCError.self) { try await paced().upload(Data([1])) }
        #expect(await host.requests == ["upload"])
        #expect(clock.sleeps == 0)
    }
}
