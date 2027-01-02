import Foundation
import Petrel

/// Waits, or stops, when the server says the account has sent too much. A server that answers 429 has done
/// nothing, so the same request can be sent again. No other error is repeated here.
public struct DriveV3PacedHost: DriveV3Host {
    public enum Policy: Sendable {
        /// Told when Drive will continue, then nil once nothing waits any more.
        case wait(@Sendable (Date?) async -> Void)
        case stop
    }

    /// Set while something holds a lock that others need. Waiting could take hours.
    @TaskLocal public static var neverWaits = false

    private let host: any DriveV3Host
    private let pace: DriveV3Pace

    public init(
        _ host: any DriveV3Host, policy: Policy, clock: any Clock<Duration> = ContinuousClock(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.host = host
        pace = DriveV3Pace(policy: policy, clock: clock, now: now)
    }

    private func paced<T: Sendable>(_ request: @Sendable () async throws -> T) async throws -> T {
        while true {
            let turn = try await pace.turn()
            do {
                let answer = try await request()
                await pace.answered(turn)
                return answer
            } catch let error as any DriveV3ServerError where error.statusCode == 429 {
                await pace.refused(turn, headers: error.headers)
            }
        }
    }

    public func checkPolicy() async throws { try await paced { try await host.checkPolicy() } }

    public func list(_ kind: DriveV3Kind, values: Bool) async throws -> [DriveV3Listed] {
        try await paced { try await host.list(kind, values: values) }
    }

    public func read(_ kind: DriveV3Kind, key: String) async throws -> ATProtocolUnknown? {
        try await paced { try await host.read(kind, key: key) }
    }

    public func changes(since rev: String) async throws -> Set<String>? { try await paced { try await host.changes(since: rev) } }

    public func latestRev() async throws -> String? { try await paced { try await host.latestRev() } }

    public func apply(_ writes: [DriveV3Write]) async throws { try await paced { try await host.apply(writes) } }

    public func upload(_ bytes: Data) async throws -> Blob { try await paced { try await host.upload(bytes) } }

    public func download(_ cid: String) async throws -> Data { try await paced { try await host.download(cid) } }
}

/// One limit shared by every request of a drive, such as uploads running at once.
private actor DriveV3Pace {
    /// Used when the server gives no time.
    private static let waits: [TimeInterval] = [5 * 60, 15 * 60, 60 * 60]
    private static let longest: TimeInterval = 24 * 60 * 60

    private let policy: DriveV3PacedHost.Policy
    private let clock: any Clock<Duration>
    private let now: @Sendable () -> Date
    private var until = Date.distantPast
    /// Counts the pauses. Requests sent before the latest one say nothing new when they are refused too.
    private var turns = 0
    private var refusals = 0
    private var waiting = 0
    private var shown: Date?
    private var lastNote: Task<Void, Never>?

    init(policy: DriveV3PacedHost.Policy, clock: any Clock<Duration>, now: @escaping @Sendable () -> Date) {
        self.policy = policy
        self.clock = clock
        self.now = now
    }

    /// Returns once a request may be sent.
    func turn() async throws -> Int {
        guard until > now() else { return turns }
        guard case .wait = policy, !DriveV3PacedHost.neverWaits else { throw DriveError.paused(until: until) }
        waiting += 1
        do {
            while until > now() {
                await show(until)
                try await clock.sleep(for: .seconds(max(0, until.timeIntervalSince(now()))))
            }
        } catch {
            await leave()
            throw error
        }
        await leave()
        return turns
    }

    func answered(_ turn: Int) {
        if turn == turns { refusals = 0 }
    }

    func refused(_ turn: Int, headers: [String: String]) {
        let now = now()
        func number(_ name: String) -> TimeInterval? {
            headers[name].flatMap { TimeInterval($0.trimmingCharacters(in: .whitespaces)) }
        }
        let given = [number("retry-after"), number("ratelimit-reset").map { $0 - now.timeIntervalSince1970 }]
            .compactMap { $0 }.filter { $0 > 0 }.max()
        if turn == turns {
            turns += 1
            until = now + min(given ?? Self.waits[min(refusals, Self.waits.count - 1)], Self.longest)
            refusals += 1
        } else if let given {
            until = max(until, now + min(given, Self.longest))
        }
    }

    private func leave() async {
        waiting -= 1
        if waiting == 0 { await show(nil) }
    }

    /// Notes arrive one at a time and in order.
    private func show(_ date: Date?) async {
        guard case .wait(let note) = policy, shown != date else { return }
        shown = date
        let before = lastNote
        let task = Task {
            await before?.value
            await note(date)
        }
        lastNote = task
        await task.value
    }
}
