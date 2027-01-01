import Foundation

/// What the interface needs from either kind of cloud drive.
protocol DriveCloudStorage: DriveStorage {
    var spaceURI: String { get }
    func isEncrypted() async throws -> Bool
    func unlock(with recoveryCode: String) async throws
    func lockLocally() async throws
    nonisolated func invalidateUnlockedCache()
    func storedRecoveryCode() async throws -> String?
    /// The server's current revision, without reading file lists when it matches what is known.
    func latestRevision() async throws -> Int
}

extension SpaceDriveStorage: DriveCloudStorage {}

/// A storage v3 drive behind the interface every other drive uses.
actor DriveV3Storage: DriveCloudStorage, SpaceVaultLockParticipant {
    /// With their contents records and the head, this many files fit in one batch.
    private static let filesAtOnce = 99
    /// Sealed contents held in memory before they are committed.
    private static let bytesAtOnce = 600_000
    private static let keptContents = 4

    nonisolated let spaceURI: String
    nonisolated var v3Space: String? { spaceURI }

    let store: DriveV3Store
    private let vaultStore: any DriveVaultKeyStore
    private let journal: DriveV3Journal
    private let known: DriveV3StateFile?
    private let lockRegistry: SpaceVaultLockRegistry
    private let cacheEpoch = AtomicEpoch()
    private var state: DriveV3State?
    private var versions: [UUID: DriveV3Version] = [:]
    /// Recently used contents records, oldest first.
    private var contents: [(version: UUID, records: [DriveV3Content])] = []
    private var stateLocalEpoch: UInt64 = 0
    private var stateRegistryEpoch: UInt64 = 0

    init(
        store: DriveV3Store,
        vaultStore: any DriveVaultKeyStore,
        journal: DriveV3Journal,
        known: DriveV3StateFile?,
        lockRegistry: SpaceVaultLockRegistry? = nil
    ) {
        let resolvedRegistry = lockRegistry ?? store.lockRegistry
        spaceURI = store.space
        self.store = store
        self.vaultStore = vaultStore
        self.journal = journal
        self.known = known
        self.lockRegistry = resolvedRegistry
        resolvedRegistry.register(self, for: store.space)
    }

    deinit {
        lockRegistry.unregister(id: ObjectIdentifier(self), for: spaceURI)
    }

    // MARK: The drive

    func create(recoveryCode: String) async throws -> DriveCatalog {
        purgeStaleCachedMetadataIfNeeded()
        let epochs = currentCacheEpochs()
        let created = try await store.create(recoveryCode: recoveryCode)
        try rememberIfUnlocked(created, epochs: epochs)
        return try created.catalog()
    }

    func load() async throws -> DriveCatalog { try await current().catalog() }

    /// For an offline copy, which also needs to know where the state came from and how it is stored.
    func received() async throws -> DriveV3State { try await current() }

    /// Nil when something newer has been read meanwhile.
    func mark(of revision: Int) -> DriveV3Mark? {
        purgeStaleCachedMetadataIfNeeded()
        return state?.sequence == revision ? state?.mark : nil
    }

    func latestRevision() async throws -> Int { try await current().sequence }

    func newerItems() async throws -> Int { try await latest().newerItems }

    /// The newest catalog already received. Asks the server nothing.
    func lastSeen() -> DriveCatalog? {
        purgeStaleCachedMetadataIfNeeded()
        return try? state?.catalog()
    }

    func isEncrypted() -> Bool { true }

    func unlock(with recoveryCode: String) async throws { try await store.unlock(recoveryCode: recoveryCode) }

    func storedRecoveryCode() throws -> String? { try vaultStore.recoveryCode(for: spaceURI) }

    func lockLocally() async throws {
        let removeError: (any Error)?
        do {
            try vaultStore.removeRecoveryCode(for: spaceURI)
            removeError = nil
        } catch {
            removeError = error
        }
        cacheEpoch.bump()
        lockRegistry.lockSpace(spaceURI)
        await store.lock()
        (state, versions, contents) = (nil, [:], [])
        // It holds names.
        let stateFileError: (any Error)?
        do {
            try known?.remove()
            stateFileError = nil
        } catch {
            stateFileError = error
        }
        if let removeError { throw removeError }
        if let stateFileError { throw stateFileError }
    }

    nonisolated func invalidateUnlockedCache() {
        cacheEpoch.bump()
        store.invalidateUnlocked()
        Task { [weak self] in await self?.evictUnlockedMemory() }
    }

    nonisolated func invalidateUnlocked() {
        invalidateUnlockedCache()
    }

    nonisolated func invalidateAll() {
        invalidateUnlockedCache()
    }

    private func evictUnlockedMemory() {
        purgeStaleCachedMetadataIfNeeded()
    }

    private func purgeStaleCachedMetadataIfNeeded() {
        let currentLocal = cacheEpoch.current()
        let currentRegistry = lockRegistry.currentEpoch(for: spaceURI)
        if stateLocalEpoch != currentLocal || stateRegistryEpoch != currentRegistry {
            (state, versions, contents) = (nil, [:], [])
        }
    }

    private func currentCacheEpochs() -> (local: UInt64, registry: UInt64) {
        (cacheEpoch.current(), lockRegistry.currentEpoch(for: spaceURI))
    }

    private func rememberIfUnlocked(
        _ next: DriveV3State,
        unchanged: Bool = false,
        epochs: (local: UInt64, registry: UInt64)
    ) throws {
        guard cacheEpoch.current() == epochs.local,
              lockRegistry.currentEpoch(for: spaceURI) == epochs.registry else {
            throw DriveError.vaultLocked
        }
        remember(next, unchanged: unchanged, localEpoch: epochs.local, registryEpoch: epochs.registry)
    }

    private func current() async throws -> DriveV3State {
        purgeStaleCachedMetadataIfNeeded()
        let epochs = currentCacheEpochs()
        let before = state ?? known?.read()
        let next = try await store.sync(from: before)
        try rememberIfUnlocked(
            next,
            unchanged: before?.sequence == next.sequence && before?.rev == next.rev,
            epochs: epochs
        )
        return next
    }

    private func latest() async throws -> DriveV3State {
        purgeStaleCachedMetadataIfNeeded()
        if let state { return state }
        return try await current()
    }

    func remember(
        _ next: DriveV3State,
        unchanged: Bool = false,
        localEpoch: UInt64? = nil,
        registryEpoch: UInt64? = nil
    ) {
        purgeStaleCachedMetadataIfNeeded()
        let currentLocal = cacheEpoch.current()
        let currentRegistry = lockRegistry.currentEpoch(for: spaceURI)
        if let localEpoch, localEpoch != currentLocal { return }
        if let registryEpoch, registryEpoch != currentRegistry { return }
        // Another call may have seen something newer meanwhile.
        if let state, state.sequence > next.sequence || (unchanged && state.sequence == next.sequence) { return }
        state = next
        versions = next.storedVersions
        stateLocalEpoch = localEpoch ?? currentLocal
        stateRegistryEpoch = registryEpoch ?? currentRegistry
        // Without the file, the next launch reads the whole list again.
        if !unchanged { try? known?.write(next) }
    }

#if DEBUG
    var hasCachedStateForTesting: Bool { state != nil }
    var cachedVersionCountForTesting: Int { versions.count }
    var cachedContentCountForTesting: Int { contents.count }
#endif

    // MARK: Cleaning up

    private struct Unused: Codable {
        var checked: Date
        var contents: [String: Date]
    }

    /// Once a day, removes contents on the server that nothing has used for a week. `file` keeps the dates.
    /// Returns nil when it is too early.
    func cleanUp(seen file: URL, now: Date = Date()) async throws -> DriveCatalog? {
        var unused = (try? JSONDecoder().decode(Unused.self, from: Data(contentsOf: file))) ?? Unused(checked: .distantPast, contents: [:])
        guard abs(now.timeIntervalSince(unused.checked)) >= 24 * 60 * 60 else { return nil }
        unused.checked = now
        // Also after a failure, which can wait for tomorrow.
        defer { try? JSONEncoder().encode(unused).writePrivately(to: file) }
        let base = try await latest()
        let epochs = currentCacheEpochs()
        let next = try await store.removeUnused(on: base, seen: &unused.contents, now: now)
        try rememberIfUnlocked(next, epochs: epochs)
        return try next.catalog()
    }

    // MARK: Reading

    func blocks(of version: DriveVersion) async throws -> [String] {
        if let blocks = version.blocks { return blocks }
        return try await records(of: version).flatMap { record in
            stride(from: 0, to: record.hashes.count, by: 32).map { start in
                record.hashes.dropFirst(start).prefix(32).map { String(format: "%02x", $0) }.joined()
            }
        }
    }

    func get(_ block: DriveBlock) async throws -> Data {
        try await store.block(block.index, of: records(of: block.version), size: block.version.size)
    }

    private func records(of version: DriveVersion) async throws -> [DriveV3Content] {
        purgeStaleCachedMetadataIfNeeded()
        if state == nil { _ = try await current() }
        guard let stored = versions[version.id] ?? version.copyOf.flatMap({ versions[$0] }), stored.size == version.size else {
            throw DriveError.invalidBlock
        }
        return try await records(of: stored)
    }

    private func records(of version: DriveV3Version) async throws -> [DriveV3Content] {
        purgeStaleCachedMetadataIfNeeded()
        let localBefore = cacheEpoch.current()
        let registryBefore = lockRegistry.currentEpoch(for: spaceURI)
        if let known = contents.first(where: { $0.version == version.id }) { return known.records }
        let found = try await store.content(of: version)
        guard cacheEpoch.current() == localBefore,
              lockRegistry.currentEpoch(for: spaceURI) == registryBefore else {
            throw DriveError.vaultLocked
        }
        contents.removeAll { $0.version == version.id }
        contents.append((version.id, found))
        if contents.count > Self.keptContents { contents.removeFirst() }
        return found
    }

    // MARK: Saving

    /// Folders and small changes go first, then new files a few at a time, then deletions. Whatever was saved
    /// before an interruption is whole, and stays.
    func commit(_ catalog: DriveCatalog, replacing before: DriveCatalog, from source: any DriveReadable,
                progress: @escaping DriveProgress) async throws -> DriveCatalog {
        try catalog.validate()
        var state = try await latest()
        if state.sequence < before.revision { state = try await current() }
        guard state.sequence == before.revision else { throw DriveError.conflict }

        let changes = try DriveV3Changes(from: state.catalog(), to: catalog, state: state)
        var stored = state.storedVersions
        var edits = DriveV3Edits(put: try (changes.folders + changes.items).map { try Self.item($0, stored) },
                                 remove: [], contents: [], dropContents: [])
        if !changes.uploads.isEmpty {
            if !edits.put.isEmpty {
                let epochs = currentCacheEpochs()
                state = try await store.commit(edits, on: state)
                try rememberIfUnlocked(state, epochs: epochs)
                edits.put = []
            }
            let originals = Dictionary(catalog.items.values.flatMap(\.versions).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var sizes: [UUID: Int64] = [:]
            for version in changes.uploads.flatMap(\.new) { sizes[version.id] = version.size }
            let total = sizes.values.reduce(0, +)
            var done: Int64 = 0, waiting = changes.uploads
            progress(0, total)
            while !waiting.isEmpty {
                let group = Self.nextGroup(&waiting, stored)
                var versions: [DriveV3NewVersion] = []
                for (item, new) in group {
                    for version in new {
                        try await versions.append(prepare(originals[version.id] ?? version, stored: version, of: item, in: state, from: source))
                    }
                }
                let start = done, known = stored
                let epochs = currentCacheEpochs()
                let next = try await store.save(versions, journal: journal, on: state, progress: { sent, _ in
                    progress(start + sent, total)
                }, edits: { prepared in
                    var known = known
                    for new in prepared { known[new.version.id] = new.version }
                    return DriveV3Edits(put: try group.map { try Self.item($0.item, known) }, remove: [],
                                        contents: prepared.flatMap(\.contents), dropContents: [])
                })
                try rememberIfUnlocked(next, epochs: epochs)
                state = next
                stored = next.storedVersions
                done += versions.reduce(0) { $0 + $1.size }
            }
        }
        edits.remove = changes.remove
        edits.dropContents = changes.dropContents
        if !edits.put.isEmpty || !edits.remove.isEmpty || !edits.dropContents.isEmpty {
            let epochs = currentCacheEpochs()
            state = try await store.commit(edits, on: state)
            try rememberIfUnlocked(state, epochs: epochs)
        }
        return try state.catalog()
    }

    /// New contents belong to the first item that uses them. Others that share them wait for the next batch.
    private static func nextGroup(
        _ waiting: inout [(item: DriveItem, new: [DriveVersion])], _ stored: [UUID: DriveV3Version]
    ) -> [(item: DriveItem, new: [DriveVersion])] {
        var group: [(item: DriveItem, new: [DriveVersion])] = [], later: [(item: DriveItem, new: [DriveVersion])] = []
        var claimed = Set<UUID>(), bytes = 0, taken = 0
        for next in waiting {
            guard group.count < filesAtOnce, bytes < bytesAtOnce else { break }
            taken += 1
            let new = next.new.filter { stored[$0.id] == nil }
            guard claimed.isDisjoint(with: new.map(\.id)) else {
                later.append(next)
                continue
            }
            claimed.formUnion(new.map(\.id))
            bytes += new.reduce(0) { $0 + sealedSize($1) }
            group.append((next.item, new))
        }
        waiting.replaceSubrange(0..<taken, with: later)
        return group
    }

    /// About how much a version's contents records take. Only one-block files carry their bytes in them.
    private static func sealedSize(_ version: DriveVersion) -> Int {
        version.blockCount == 1 ? Int(version.size) * 4 / 3 : version.blockCount * 90
    }

    private func prepare(_ original: DriveVersion, stored version: DriveVersion, of item: DriveItem, in state: DriveV3State,
                         from source: any DriveReadable) async throws -> DriveV3NewVersion {
        let parts = try await source.parts(of: original)
        var earlier: [DriveV3Content] = []
        if version.blockCount > 1, case .item(let old) = state.entries[item.id],
           let last = old.versions.last(where: { $0.size > Int64(DriveFormat.blockSize) }) {
            // Only saves uploading unchanged parts again.
            earlier = (try? await records(of: last)) ?? []
            try Task.checkCancellation()
        }
        return DriveV3NewVersion(version: version.id, date: version.date, size: version.size,
                                 hashes: try Self.hashes(parts), reusing: earlier) { index in
            try await source.verified(parts[index])
        }
    }

    private static func hashes(_ parts: [DriveBlock]) throws -> Data {
        var bytes = Data(capacity: parts.count * 32)
        for part in parts {
            var digits = part.key.utf8.makeIterator()
            while let high = digits.next(), let low = digits.next() {
                guard let byte = UInt8(String(decoding: [high, low], as: UTF8.self), radix: 16) else { throw DriveError.invalidBlock }
                bytes.append(byte)
            }
        }
        return bytes
    }

    func loadPinStore() async throws -> DrivePinStore {
        try await store.loadPinStore()
    }

    func persistPinRecords(_ sealedPins: [DriveV3Sealed]) async throws {
        try await store.persistPins(sealedPins)
    }

    /// Collects all `DriveV3Content` records (with their per-version index) for active descendant files
    /// inside `folderID`, enabling zero-reupload content reuse when promoting a folder to a shared Space.
    func contentRecordsForFolder(_ folderID: UUID) async throws -> [(content: DriveV3Content, index: Int)] {
        let currentState = try await latest()
        let catalog = try currentState.catalog()
        guard let folder = catalog.items[folderID], folder.isFolder, !catalog.isTrashed(folder) else {
            return []
        }
        let descendantIDs = Set(
            catalog.items.values.compactMap { item -> UUID? in
                guard !item.isFolder, !catalog.isTrashed(item) else { return nil }
                return catalog.ancestors(of: item).contains(where: { $0.id == folderID }) ? item.id : nil
            }
        )
        var collected: [(content: DriveV3Content, index: Int)] = []
        var seenVersionIDs: Set<UUID> = []
        for id in descendantIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard case .item(let v3Item) = currentState.entries[id] else { continue }
            for version in v3Item.versions where version.size > 0 && seenVersionIDs.insert(version.id).inserted {
                try Task.checkCancellation()
                let contentRecords = try await records(of: version)
                for (index, content) in contentRecords.enumerated() {
                    collected.append((content: content, index: index))
                }
            }
        }
        return collected
    }

    private static func item(_ item: DriveItem, _ stored: [UUID: DriveV3Version]) throws -> DriveV3Item {
        DriveV3Item(id: item.id, parent: item.parent, name: item.name, kind: item.kind, created: item.created,
                    modified: item.modified, starred: item.starred, trashedAt: item.trashedAt,
                    versions: try item.versions.map { version in
            guard version.size > 0 else { return .init(id: version.id, date: version.date, size: 0, content: []) }
            guard let same = stored[version.id] ?? version.copyOf.flatMap({ stored[$0] }), same.size == version.size else {
                throw DriveError.invalidData
            }
            return .init(id: version.id, date: version.date, size: version.size, content: same.content)
        }, sharedMount: item.sharedMount)
    }
}
