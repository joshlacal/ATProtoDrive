import Foundation

struct DriveV3Edits: Sendable {
    var put: [DriveV3Item]
    /// Items already gone are skipped.
    var remove: Set<UUID>
    /// New content records, each used by an item in `put`.
    var contents: [DriveV3Sealed]
    /// Keys of content records that no version needs any more.
    var dropContents: Set<String>
}

/// Writes that are valid on their own, so an interruption after any batch leaves a usable drive.
struct DriveV3Batch: Sendable {
    fileprivate(set) var contents: [DriveV3Sealed] = []
    fileprivate(set) var put: [DriveV3Item] = []
    fileprivate(set) var remove: Set<UUID> = []
    fileprivate(set) var dropContents: Set<String> = []
    fileprivate var sealed: [DriveV3Sealed] = []
    fileprivate var bytes = 0

    /// Dropping contents moves the head too, so another Mac can never bring back an item whose contents are going.
    var movesHead: Bool { !put.isEmpty || !remove.isEmpty || !dropContents.isEmpty }
    fileprivate var writes: Int { contents.count + put.count + remove.count + dropContents.count }
}

enum DriveV3Batches {
    static let maximumWrites = 200
    static let maximumBytes = 900_000
    /// Room for the request itself and the head swap.
    private static let reservedWrites = 2
    private static let reservedBytes = 4_000

    static func plan(_ edits: DriveV3Edits, on state: DriveV3State, _ keys: DriveV3Keys) throws -> [DriveV3Batch] {
        try plan(edits, on: state, DriveV3KeyRing(single: keys))
    }

    static func plan(_ edits: DriveV3Edits, on state: DriveV3State, _ keyRing: DriveV3KeyRing) throws -> [DriveV3Batch] {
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
            let sealed = try DriveV3Codec.seal(.item(item), keyRing.activeKeys, keyVersion: keyRing.activeVersion)
            let oldKey = keyRing.existingItemRecordKey(for: item.id, in: state.hashes)
            let replacesDifferentEpochKey = oldKey != nil && oldKey != sealed.key
            let itemWrites = replacesDifferentEpochKey ? 2 : 1
            let itemBytes = try size(sealed) + (replacesDifferentEpochKey ? deleteBytes : 0)
            let all = needed.reduce(itemBytes) { $0 + $1.1 }
            if !Builder.fits(writes: needed.count + itemWrites, bytes: all) {
                builder.flush()
                for (content, bytes) in needed {
                    try builder.add(writes: 1, bytes: bytes) { $0.contents.append(content) }
                }
                builder.flush()
                needed = []
            }
            try builder.add(writes: needed.count + itemWrites, bytes: needed.reduce(itemBytes) { $0 + $1.1 }) {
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
        var depth = 0, current = parents[id] ?? nil
        while let parent = current {
            depth += 1
            guard depth <= DriveFormat.maximumDepth else { throw DriveError.invalidLocation }
            current = parents[parent] ?? nil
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
    var contentDigests: [String: Data] {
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
    func commit(_ edits: DriveV3Edits, on state: DriveV3State) async throws -> DriveV3State {
        let keyRing = try await keyRing()
        var state = state
        for batch in try DriveV3Batches.plan(edits, on: state, keyRing) {
            try await host.checkPolicy()
            state = try await store(batch, on: state, keyRing)
        }
        return state
    }

    /// Advances the head by one sequence sealed under the active key epoch (e.g., immediately after key rotation)
    /// so removed members without the new epoch key can no longer decrypt the current drive head.
    func sealHeadUnderActiveKey() async throws -> DriveV3State {
        let keyRing = try await keyRing()
        let current = try await sync(from: nil)
        var next = current
        next.sequence += 1
        let digest = current.mark.digest
        next.history = current.history.adding(digest, at: current.sequence, next: next.sequence)
        let head = DriveV3Head(
            sequence: next.sequence,
            count: next.hashes.count,
            digest: digest,
            commit: UUID(),
            history: next.history
        )
        let sealed = try DriveV3Codec.seal(head, keyRing.activeKeys, keyVersion: keyRing.activeVersion)
        try await host.checkPolicy()
        try await host.apply([
            .delete(.head, key: DriveV3Codec.headKey(current.sequence)),
            .create(.head, key: sealed.key, sealed.record),
        ])
        try marks.advance(to: DriveV3Mark(sequence: next.sequence, digest: head.digest), for: space)
        return next
    }

    /// Makes an older copy current again. Its next head goes one past what this Mac has seen, and nothing else changes.
    /// Throws `.conflict` when the server no longer has that copy.
    func accept(_ older: DriveV3State) async throws -> DriveV3State {
        let keyRing = try await keyRing()
        var next = older
        next.sequence = try mark(ahead: older).sequence + 1
        let digest = older.mark.digest
        next.history = older.history.adding(digest, at: older.sequence, next: next.sequence)
        let head = DriveV3Head(sequence: next.sequence, count: next.hashes.count, digest: digest, commit: UUID(), history: next.history)
        let sealed = try DriveV3Codec.seal(head, keyRing.activeKeys, keyVersion: keyRing.activeVersion)
        try await host.checkPolicy()
        do {
            try await host.apply([.delete(.head, key: DriveV3Codec.headKey(older.sequence)), .create(.head, key: sealed.key, sealed.record)])
        } catch {
            // The answer may be lost, or the reason unnamed.
            try Task.checkCancellation()
            let found: DriveV3Head?
            do { found = try await currentHead(keyRing) } catch _ { throw error }
            if found?.commit != head.commit {
                throw found?.sequence == older.sequence && found?.digest == head.digest ? error : DriveError.conflict
            }
        }
        try marks.advance(to: DriveV3Mark(sequence: next.sequence, digest: head.digest), for: space)
        return next
    }

    /// Deletes contents that this Mac has seen unused for a week, such as those of an upload that never finished.
    /// The deletion moves the head, so it fails if another Mac starts using one meanwhile.
    func removeUnused(on state: DriveV3State, seen: inout [String: Date], now: Date) async throws -> DriveV3State {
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

    private func store(_ batch: DriveV3Batch, on state: DriveV3State, _ keyRing: DriveV3KeyRing) async throws -> DriveV3State {
        // A batch that moves the head fails by itself when the head has moved.
        if !batch.movesHead { try await requireCurrent(state) }
        var batch = batch
        // Contents of items this state already lists. Anything else is found after a refusal.
        var stored = Set(state.contentDigests.keys)
        let (next, head) = try advance(state, by: batch, keyRing)
        var retried = false
        while true {
            do {
                try await host.apply(writes(batch, on: state, next, head, stored: stored, keyRing))
            } catch {
                // The answer may be lost, or the reason unnamed. Only the head says what happened.
                try Task.checkCancellation()
                let found: DriveV3Head?
                do { found = try await currentHead(keyRing) } catch _ { throw error }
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
        _ state: DriveV3State, by batch: DriveV3Batch, _ keyRing: DriveV3KeyRing
    ) throws -> (DriveV3State, head: (plain: DriveV3Head, sealed: DriveV3Sealed)?) {
        guard batch.movesHead else { return (state, nil) }
        var next = state
        next.sequence += 1
        next.history = state.history.adding(state.mark.digest, at: state.sequence, next: next.sequence)
        for sealed in batch.sealed {
            // Read back what other Macs will see, such as dates in whole milliseconds.
            let (entry, hash) = try DriveV3Codec.entry(sealed.record, key: sealed.key, keyRing)
            if let oldKey = keyRing.existingItemRecordKey(for: entry.id, in: next.hashes), oldKey != sealed.key {
                next.hashes[oldKey] = nil
            }
            next.entries[entry.id] = entry
            next.hashes[sealed.key] = hash
        }
        for id in batch.remove {
            next.entries[id] = nil
            let recordKey = try keyRing.existingItemRecordKey(for: id, in: next.hashes)
                ?? keyRing.activeKeys.recordKey(.item, id: id)
            next.hashes[recordKey] = nil
        }
        let head = DriveV3Head(
            sequence: next.sequence, count: next.hashes.count,
            digest: DriveV3Codec.stateDigest(next.hashes), commit: UUID(), history: next.history
        )
        return try (next, (head, DriveV3Codec.seal(head, keyRing.activeKeys, keyVersion: keyRing.activeVersion)))
    }

    private func writes(
        _ batch: DriveV3Batch, on state: DriveV3State, _ next: DriveV3State,
        _ head: (plain: DriveV3Head, sealed: DriveV3Sealed)?, stored: Set<String>, _ keyRing: DriveV3KeyRing
    ) throws -> [DriveV3Write] {
        var writes: [DriveV3Write] = batch.contents.map {
            stored.contains($0.key)
                ? .update(.content, key: $0.key, $0.record) : .create(.content, key: $0.key, $0.record)
        }
        for (item, sealed) in zip(batch.put, batch.sealed) {
            if let oldKey = keyRing.existingItemRecordKey(for: item.id, in: state.hashes), oldKey != sealed.key {
                writes.append(.delete(.item, key: oldKey))
                writes.append(.create(.item, key: sealed.key, sealed.record))
            } else if state.hashes[sealed.key] == nil {
                writes.append(.create(.item, key: sealed.key, sealed.record))
            } else {
                writes.append(.update(.item, key: sealed.key, sealed.record))
            }
        }
        writes += try batch.remove.map { id in
            let recordKey = try keyRing.existingItemRecordKey(for: id, in: state.hashes)
                ?? keyRing.activeKeys.recordKey(.item, id: id)
            return .delete(.item, key: recordKey)
        }
        writes += batch.dropContents.map { .delete(.content, key: $0) }
        if let head {
            writes.append(.delete(.head, key: DriveV3Codec.headKey(state.sequence)))
            writes.append(.create(.head, key: head.sealed.key, head.sealed.record))
        }
        return writes
    }
}
