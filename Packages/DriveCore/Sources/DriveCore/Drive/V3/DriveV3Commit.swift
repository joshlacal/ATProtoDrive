import Foundation

public struct DriveV3Edits: Sendable {
    public var put: [DriveV3Item]
    /// Items already gone are skipped.
    public var remove: Set<UUID>
    /// New content records, each used by an item in `put`.
    public var contents: [DriveV3Sealed]
    /// Keys of content records that no version needs any more.
    public var dropContents: Set<String>

    public init(
        put: [DriveV3Item],
        remove: Set<UUID>,
        contents: [DriveV3Sealed],
        dropContents: Set<String>
    ) {
        self.put = put
        self.remove = remove
        self.contents = contents
        self.dropContents = dropContents
    }
}

/// Writes that are valid on their own, so an interruption after any batch leaves a usable drive.
public struct DriveV3Batch: Sendable {
    public fileprivate(set) var contents: [DriveV3Sealed] = []
    public fileprivate(set) var put: [DriveV3Item] = []
    public fileprivate(set) var remove: Set<UUID> = []
    public fileprivate(set) var dropContents: Set<String> = []
    fileprivate var sealed: [DriveV3Sealed] = []
    fileprivate var bytes = 0

    /// Dropping contents moves the head too, so another Mac can never bring back an item whose contents are going.
    public var movesHead: Bool { !put.isEmpty || !remove.isEmpty || !dropContents.isEmpty }
    fileprivate var writes: Int { contents.count + put.count + remove.count + dropContents.count }
}

public enum DriveV3Batches {
    public static let maximumWrites = 200
    public static let maximumBytes = 900_000
    /// Room for the request itself and the head swap.
    private static let reservedWrites = 2
    private static let reservedBytes = 4_000

    public static func plan(_ edits: DriveV3Edits, on state: DriveV3State, _ keys: DriveV3Keys) throws -> [DriveV3Batch] {
        var parents = state.entries.mapValues { entry -> UUID? in
            if case .item(let item) = entry { item.parent } else { nil }
        }
        let before = parents
        for item in edits.put { parents[item.id] = .some(item.parent) }
        for id in edits.remove.union(edits.put.map(\.id)) {
            if case .unknown = state.entries[id] { throw DriveError.readOnly }
        }
        guard edits.remove.isDisjoint(with: edits.put.map(\.id)) else { throw DriveError.invalidData }

        // A record the drive already refers to needs no second upload.
        let referenced = state.contentDigests
        // Contents never change under their key: Macs still on the old item would lose them.
        guard edits.contents.allSatisfy({ referenced[$0.key] == nil || referenced[$0.key] == $0.hash }) else {
            throw DriveError.invalidData
        }
        // Items from a newer version may use contents this version can't see.
        let hasUnknown = state.entries.values.contains { if case .unknown = $0 { true } else { false } }
        guard !hasUnknown || edits.dropContents.allSatisfy({ referenced[$0] != nil }) else { throw DriveError.readOnly }
        var contents = Dictionary(edits.contents.map { ($0.key, $0) }, uniquingKeysWith: { $1 })
        var builder = Builder()

        // Folders come before what they hold, and an item in the same batch as its contents or after it.
        let ordered = try edits.put.map { ($0, $0.kind == .folder ? try depth(of: $0.id, parents) : Int.max) }
            .sorted { $0.1 < $1.1 }
        for (item, _) in ordered {
            var needed: [(DriveV3Sealed, Int)] = []
            for ref in item.versions.flatMap(\.content) {
                guard let content = contents.removeValue(forKey: ref.key) else {
                    // Another Mac may have deleted this version for good.
                    guard ref.repo != nil || referenced[ref.key] == ref.digest else { throw DriveError.missing }
                    continue
                }
                guard content.hash == ref.digest else { throw DriveError.invalidData }
                if referenced[ref.key] != ref.digest { try needed.append((content, size(content))) }
            }
            let sealed = try DriveV3Codec.seal(.item(item), keys)
            let itemBytes = try size(sealed), all = needed.reduce(itemBytes) { $0 + $1.1 }
            if !Builder.fits(writes: needed.count + 1, bytes: all) {
                builder.flush()
                for (content, bytes) in needed {
                    try builder.add(writes: 1, bytes: bytes) { $0.contents.append(content) }
                }
                builder.flush()
                needed = []
            }
            try builder.add(writes: needed.count + 1, bytes: needed.reduce(itemBytes) { $0 + $1.1 }) {
                $0.contents += needed.map(\.0)
                $0.put.append(item)
                $0.sealed.append(sealed)
            }
        }
        guard contents.isEmpty else { throw DriveError.invalidData }

        var final = state
        for item in edits.put { final.entries[item.id] = .item(item) }
        for id in edits.remove { final.entries[id] = nil }
        guard edits.dropContents.isDisjoint(with: final.contentDigests.keys) else { throw DriveError.invalidData }

        // What a folder holds goes before the folder.
        let removed = try edits.remove.filter { state.entries[$0] != nil }
            .map { ($0, try depth(of: $0, before)) }.sorted { $0.1 > $1.1 }
        for (id, _) in removed { try builder.add(writes: 1, bytes: deleteBytes) { $0.remove.insert(id) } }
        for key in edits.dropContents.sorted() {
            try builder.add(writes: 1, bytes: deleteBytes) { $0.dropContents.insert(key) }
        }
        builder.flush()
        return builder.batches
    }

    private static let deleteBytes = 220

    private static func size(_ sealed: DriveV3Sealed) throws -> Int {
        try JSONEncoder().encode(sealed.record).count + deleteBytes
    }

    private static func depth(of id: UUID, _ parents: [UUID: UUID?]) throws -> Int {
        var depth = 0, current = parents[id].flatMap { $0 }
        while let parent = current {
            depth += 1
            guard depth <= DriveFormat.maximumDepth else { throw DriveError.invalidLocation }
            current = parents[parent].flatMap { $0 }
        }
        return depth
    }

    private struct Builder {
        var batches: [DriveV3Batch] = []
        private var current = DriveV3Batch()

        static func fits(writes: Int, bytes: Int) -> Bool {
            writes + reservedWrites <= maximumWrites && bytes + reservedBytes <= maximumBytes
        }

        mutating func add(writes: Int, bytes: Int, _ change: (inout DriveV3Batch) -> Void) throws {
            guard Self.fits(writes: writes, bytes: bytes) else { throw DriveError.tooLarge }
            if !Self.fits(writes: current.writes + writes, bytes: current.bytes + bytes) { flush() }
            change(&current)
            current.bytes += bytes
        }

        mutating func flush() {
            if current.writes > 0 { batches.append(current) }
            current = DriveV3Batch()
        }
    }
}

extension DriveV3State {
    /// Every content record this state refers to, by key.
    public var contentDigests: [String: Data] {
        var found: [String: Data] = [:]
        for case .item(let item) in entries.values {
            for ref in item.versions.flatMap(\.content) where ref.repo == nil { found[ref.key] = ref.digest }
        }
        return found
    }
}

extension DriveV3Store {
    /// Throws `DriveError.conflict` when another Mac committed first. The caller syncs, merges and tries again.
    /// A large change takes several batches, and an error can leave the earlier ones stored.
    public func commit(_ edits: DriveV3Edits, on state: DriveV3State) async throws -> DriveV3State {
        let keys = try await keys()
        var state = state
        for batch in try DriveV3Batches.plan(edits, on: state, keys) {
            try await verifyPolicy()
            state = try await store(batch, on: state, keys)
        }
        return state
    }

    /// Makes an older copy current again. Its next head goes one past what this Mac has seen, and nothing else changes.
    /// Throws `.conflict` when the server no longer has that copy.
    public func accept(_ older: DriveV3State) async throws -> DriveV3State {
        let keys = try await keys()
        var next = older
        next.sequence = try mark(ahead: older).sequence + 1
        let digest = older.mark.digest
        next.history = older.history.adding(digest, at: older.sequence, next: next.sequence)
        let head = DriveV3Head(sequence: next.sequence, count: next.hashes.count, digest: digest, commit: UUID(), history: next.history)
        let sealed = try DriveV3Codec.seal(head, keys)
        try await verifyPolicy(forceRefresh: true)
        do {
            try await host.apply([.delete(.head, key: DriveV3Codec.headKey(older.sequence)), .create(.head, key: sealed.key, sealed.record)])
        } catch {
            invalidatePolicyCacheIfNeeded(for: error)
            // The answer may be lost, or the reason unnamed.
            try Task.checkCancellation()
            let found: DriveV3Head?
            do { found = try await currentHead(keys) } catch _ { throw error }
            if found?.commit != head.commit {
                throw found?.sequence == older.sequence && found?.digest == head.digest ? error : DriveError.conflict
            }
        }
        try marks.advance(to: DriveV3Mark(sequence: next.sequence, digest: head.digest), for: space)
        return next
    }

    /// Deletes contents that this Mac has seen unused for a week, such as those of an upload that never finished.
    /// The deletion moves the head, so it fails if another Mac starts using one meanwhile.
    public func removeUnused(on state: DriveV3State, seen: inout [String: Date], now: Date) async throws -> DriveV3State {
        // An item this app can't read may use any of them.
        guard state.newerItems == 0 else { return state }
        let used = state.contentDigests
        let unused = Set(try await host.list(.content, values: false).map(\.key)).filter { used[$0] == nil }
        // A date from a clock that ran ahead must not delay this.
        let known = seen
        seen = Dictionary(uniqueKeysWithValues: unused.map { ($0, min(known[$0] ?? now, now)) })
        let old = Set(seen.filter { now.timeIntervalSince($0.value) >= 7 * 24 * 60 * 60 }.keys)
        guard !old.isEmpty else { return state }
        let next = try await commit(DriveV3Edits(put: [], remove: [], contents: [], dropContents: old), on: state)
        for key in old { seen[key] = nil }
        return next
    }

    private func store(_ batch: DriveV3Batch, on state: DriveV3State, _ keys: DriveV3Keys) async throws -> DriveV3State {
        // A batch that moves the head fails by itself when the head has moved.
        if !batch.movesHead { try await requireCurrent(state) }
        var batch = batch
        // Contents of items this state already lists. Anything else is found after a refusal.
        var stored = Set(state.contentDigests.keys)
        let (next, head) = try advance(state, by: batch, keys)
        var retried = false
        while true {
            do {
                try await host.apply(writes(batch, on: state, next, head, stored: stored, keys))
            } catch {
                invalidatePolicyCacheIfNeeded(for: error)
                // The answer may be lost, or the reason unnamed. Only the head says what happened.
                try Task.checkCancellation()
                let found: DriveV3Head?
                do { found = try await currentHead(keys) } catch _ { throw error }
                guard let found else { throw DriveError.conflict }
                if let head, found.commit == head.plain.commit { break }
                guard found.sequence == state.sequence, found.digest == DriveV3Codec.stateDigest(state.hashes) else {
                    throw DriveError.conflict
                }
                // An earlier attempt may have stored some of these records already.
                guard !retried, try await reconcile(&batch, &stored) else { throw error }
                retried = true
                if batch.writes == 0 { return state }
                continue
            }
            break
        }
        if let head {
            try marks.advance(to: DriveV3Mark(sequence: next.sequence, digest: head.plain.digest), for: space)
        }
        return next
    }

    private enum ReconcileProbe: Sendable {
        case content(String)
        case drop(String)

        var key: String {
            switch self {
            case .content(let key), .drop(let key): key
            }
        }
    }

    private struct ReconcileResult: Sendable {
        let probe: ReconcileProbe
        let exists: Bool
    }

    /// Compares the batch with what the server has. Returns whether anything differed from what was assumed.
    private func reconcile(_ batch: inout DriveV3Batch, _ stored: inout Set<String>) async throws -> Bool {
        let host = host
        let probes = batch.contents.map { ReconcileProbe.content($0.key) }
            + batch.dropContents.map { ReconcileProbe.drop($0) }
        var changed = false
        try await DriveBlockRunner.run(
            probes,
            operation: { probe in
                let exists = try await host.read(.content, key: probe.key) != nil
                return ReconcileResult(probe: probe, exists: exists)
            },
            onComplete: { result in
                switch result.probe {
                case .content(let key):
                    guard result.exists != stored.contains(key) else { return }
                    if result.exists { stored.insert(key) } else { stored.remove(key) }
                    changed = true
                case .drop(let key):
                    guard !result.exists else { return }
                    batch.dropContents.remove(key)
                    changed = true
                }
            }
        )
        return changed
    }

    private func advance(
        _ state: DriveV3State, by batch: DriveV3Batch, _ keys: DriveV3Keys
    ) throws -> (DriveV3State, head: (plain: DriveV3Head, sealed: DriveV3Sealed)?) {
        guard batch.movesHead else { return (state, nil) }
        var next = state
        next.sequence += 1
        next.history = state.history.adding(state.mark.digest, at: state.sequence, next: next.sequence)
        for sealed in batch.sealed {
            // Read back what other Macs will see, such as dates in whole milliseconds.
            let (entry, hash) = try DriveV3Codec.entry(sealed.record, key: sealed.key, keys)
            next.entries[entry.id] = entry
            next.hashes[sealed.key] = hash
        }
        for id in batch.remove {
            next.entries[id] = nil
            next.hashes[try keys.recordKey(.item, id: id)] = nil
        }
        let head = DriveV3Head(
            sequence: next.sequence, count: next.hashes.count,
            digest: DriveV3Codec.stateDigest(next.hashes), commit: UUID(), history: next.history
        )
        return try (next, (head, DriveV3Codec.seal(head, keys)))
    }

    private func writes(
        _ batch: DriveV3Batch, on state: DriveV3State, _ next: DriveV3State,
        _ head: (plain: DriveV3Head, sealed: DriveV3Sealed)?, stored: Set<String>, _ keys: DriveV3Keys
    ) throws -> [DriveV3Write] {
        var writes: [DriveV3Write] = batch.contents.map {
            stored.contains($0.key)
                ? .update(.content, key: $0.key, $0.record) : .create(.content, key: $0.key, $0.record)
        }
        writes += batch.sealed.map {
            state.hashes[$0.key] == nil
                ? .create(.item, key: $0.key, $0.record) : .update(.item, key: $0.key, $0.record)
        }
        writes += try batch.remove.map { .delete(.item, key: try keys.recordKey(.item, id: $0)) }
        writes += batch.dropContents.map { .delete(.content, key: $0) }
        if let head {
            writes.append(.delete(.head, key: DriveV3Codec.headKey(state.sequence)))
            writes.append(.create(.head, key: head.sealed.key, head.sealed.record))
        }
        return writes
    }
}
