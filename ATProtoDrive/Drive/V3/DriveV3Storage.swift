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
    let sharedCoordinator: DriveSharedFolderCoordinator?
    private let vaultStore: any DriveVaultKeyStore
    private let journal: DriveV3Journal
    private let known: DriveV3StateFile?
    private let lockRegistry: SpaceVaultLockRegistry
    private let cacheEpoch = AtomicEpoch()
    private var state: DriveV3State?
    private var versions: [UUID: DriveV3Version] = [:]
    /// Recently used contents records, oldest first.
    private var contents: [(version: UUID, records: [DriveV3Content])] = []
    private var pinStoreCache: DrivePinStore?
    private var persistedPinKeys: Set<String> = []
    private var stateLocalEpoch: UInt64 = 0
    private var stateRegistryEpoch: UInt64 = 0

    init(
        store: DriveV3Store,
        vaultStore: any DriveVaultKeyStore,
        journal: DriveV3Journal,
        known: DriveV3StateFile?,
        lockRegistry: SpaceVaultLockRegistry? = nil,
        sharedCoordinator: DriveSharedFolderCoordinator? = nil
    ) {
        let resolvedRegistry = lockRegistry ?? store.lockRegistry
        spaceURI = store.space
        self.store = store
        self.sharedCoordinator = sharedCoordinator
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

    func load() async throws -> DriveCatalog {
        let currentState = try await current()
        return try await catalogWithOverlay(for: currentState)
    }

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
        await sharedCoordinator?.invalidate()
        (state, versions, contents, pinStoreCache, persistedPinKeys) = (nil, [:], [], nil, [])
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

    private func evictUnlockedMemory() async {
        purgeStaleCachedMetadataIfNeeded()
        await sharedCoordinator?.invalidate()
    }

    private func purgeStaleCachedMetadataIfNeeded() {
        let currentLocal = cacheEpoch.current()
        let currentRegistry = lockRegistry.currentEpoch(for: spaceURI)
        if stateLocalEpoch != currentLocal || stateRegistryEpoch != currentRegistry {
            (state, versions, contents, pinStoreCache, persistedPinKeys) = (nil, [:], [], nil, [])
            if let coordinator = sharedCoordinator {
                Task { await coordinator.invalidate() }
            }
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
        if let personal = try await personalRecordsIfPresent(of: version) {
            return personal.flatMap { record in
                stride(from: 0, to: record.hashes.count, by: 32).map { start in
                    record.hashes.dropFirst(start).prefix(32).map { String(format: "%02x", $0) }.joined()
                }
            }
        }
        if let sharedCoordinator, let sharedBlocks = try await sharedCoordinator.blocks(of: version) {
            return sharedBlocks
        }
        throw DriveError.invalidBlock
    }

    func get(_ block: DriveBlock) async throws -> Data {
        if let personal = try await personalRecordsIfPresent(of: block.version) {
            return try await store.block(block.index, of: personal, size: block.version.size)
        }
        if let sharedCoordinator, let data = try await sharedCoordinator.readBlock(block) {
            return data
        }
        throw DriveError.invalidBlock
    }

    private func personalRecordsIfPresent(of version: DriveVersion) async throws -> [DriveV3Content]? {
        purgeStaleCachedMetadataIfNeeded()
        if state == nil { _ = try await current() }
        guard let stored = versions[version.id] ?? version.copyOf.flatMap({ versions[$0] }), stored.size == version.size else {
            return nil
        }
        return try await records(of: stored)
    }

    private func records(of version: DriveVersion) async throws -> [DriveV3Content] {
        guard let found = try await personalRecordsIfPresent(of: version) else {
            throw DriveError.invalidBlock
        }
        return found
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

    // MARK: TOFU Pin Store & Shared Folder Mounts

    /// Loads and decrypts all persisted `blue.catbird.drive.pin` records from this personal v3 Space.
    func loadPinStore() async throws -> DrivePinStore {
        purgeStaleCachedMetadataIfNeeded()
        if let cached = pinStoreCache { return cached }
        let epochs = currentCacheEpochs()
        let keys = try await store.keys()
        let listed = try await store.host.list(.pin, values: true)
        var pins: [String: DriveContactPin] = [:]
        var hashes: [String: Data] = [:]
        var rkeys = Set<String>()
        for entry in listed {
            guard let raw = entry.record else { continue }
            do {
                let (pin, hash) = try DriveContactPin.open(raw, key: entry.key, with: keys)
                pins[pin.did] = pin
                hashes[DrivePinStore.digestKey(for: entry.key)] = hash
                rkeys.insert(entry.key)
            } catch {
                // Skip unreadable or future-version pin records rather than breaking unrelated contacts.
                continue
            }
        }
        guard cacheEpoch.current() == epochs.local,
              lockRegistry.currentEpoch(for: spaceURI) == epochs.registry else {
            throw DriveError.vaultLocked
        }
        let loaded = DrivePinStore(pins: pins, sealedHashes: hashes)
        pinStoreCache = loaded
        persistedPinKeys = rkeys
        return loaded
    }

    /// Persists one or more sealed `blue.catbird.drive.pin` records into this personal v3 Space.
    func savePins(_ pins: [DriveV3Sealed], updating pinStore: DrivePinStore? = nil) async throws {
        purgeStaleCachedMetadataIfNeeded()
        guard !pins.isEmpty else {
            if let pinStore { pinStoreCache = pinStore }
            return
        }
        if pinStoreCache == nil {
            _ = try? await loadPinStore()
        }
        let epochs = currentCacheEpochs()
        var writes: [DriveV3Write] = []
        var knownKeys = persistedPinKeys
        for sealed in pins {
            if knownKeys.contains(sealed.key) {
                writes.append(.update(.pin, key: sealed.key, sealed.record))
            } else {
                writes.append(.create(.pin, key: sealed.key, sealed.record))
                knownKeys.insert(sealed.key)
            }
        }
        let chunkSize = 180
        var start = 0
        while start < writes.count {
            let end = min(start + chunkSize, writes.count)
            try await store.host.apply(Array(writes[start..<end]))
            start = end
        }
        guard cacheEpoch.current() == epochs.local,
              lockRegistry.currentEpoch(for: spaceURI) == epochs.registry else {
            throw DriveError.vaultLocked
        }
        persistedPinKeys = knownKeys
        if let pinStore {
            pinStoreCache = pinStore
        } else {
            pinStoreCache = nil
        }
    }

    func savePin(_ pin: DriveV3Sealed, updating pinStore: DrivePinStore? = nil) async throws {
        try await savePins([pin], updating: pinStore)
    }

    /// Active per-mount sync or security warnings from the last shared folder sync.
    func sharedMountWarnings() async -> [UUID: DriveSharedMountSyncWarning] {
        guard let sharedCoordinator else { return [:] }
        return await sharedCoordinator.activeWarnings()
    }

    /// Collects all existing descendant items and their decrypted `DriveV3Content` records inside a
    /// regular My Drive folder so `DriveSharedFolderService.createSharedFolder` can move them into a
    /// new shared Space with zero blob re-uploads.
    func collectSubtreeForSharing(
        folderID: UUID
    ) async throws -> (items: [DriveV3Item], contents: [UUID: [DriveV3Content]]) {
        let currentState = try await latest()
        let stored = currentState.storedItems
        guard let folder = stored[folderID], folder.kind == .folder, folder.trashedAt == nil else {
            throw DriveError.invalidLocation
        }
        guard !Self.hasSharedAncestor(folderID, in: stored) else {
            throw DriveError.invalidLocation
        }

        var childrenByParent: [UUID: [UUID]] = [:]
        for item in stored.values where item.trashedAt == nil {
            if let parent = item.parent {
                childrenByParent[parent, default: []].append(item.id)
            }
        }

        var descendantIDs: [UUID] = []
        var queue = childrenByParent[folderID] ?? []
        var visited: Set<UUID> = [folderID]
        while !queue.isEmpty {
            let nextID = queue.removeFirst()
            guard visited.insert(nextID).inserted else { continue }
            guard let candidate = stored[nextID] else { continue }
            // Disallow nesting a shared folder inside another shared folder.
            guard candidate.kind != .shared else { throw DriveError.invalidLocation }
            descendantIDs.append(nextID)
            if let kids = childrenByParent[nextID] {
                queue.append(contentsOf: kids)
            }
        }

        var movedItems: [DriveV3Item] = []
        var movedContents: [UUID: [DriveV3Content]] = [:]
        for id in descendantIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard case .item(let entry) = currentState.entries[id] else { continue }
            let remappedParent: UUID? = (entry.parent == folderID) ? nil : entry.parent
            let remapped = DriveV3Item(
                id: entry.id,
                parent: remappedParent,
                name: entry.name,
                kind: entry.kind,
                created: entry.created,
                modified: entry.modified,
                starred: entry.starred,
                trashedAt: entry.trashedAt,
                versions: entry.versions,
                sharedMount: nil
            )
            movedItems.append(remapped)
            for version in entry.versions where version.size > 0 && movedContents[version.id] == nil {
                movedContents[version.id] = try await records(of: version)
            }
        }
        return (movedItems, movedContents)
    }

    /// Converts an existing personal folder to `.shared` with `mount` and removes the moved subtree
    /// items from the personal Space in a single atomic v3 commit.
    func convertFolderToShared(
        folderID: UUID,
        mount: DriveSharedMount,
        removingMovedIDs movedIDs: Set<UUID>
    ) async throws -> DriveCatalog {
        var currentState = try await latest()
        let stored = currentState.storedItems
        guard case .item(let existing) = currentState.entries[folderID],
              existing.kind == .folder,
              existing.trashedAt == nil,
              !Self.hasSharedAncestor(folderID, in: stored) else {
            throw DriveError.invalidLocation
        }

        let updatedFolder = DriveV3Item(
            id: existing.id,
            parent: existing.parent,
            name: existing.name,
            kind: .shared,
            created: existing.created,
            modified: Date(),
            starred: existing.starred,
            trashedAt: nil,
            versions: [],
            sharedMount: mount
        )

        var removedIDs = movedIDs
        removedIDs.remove(folderID)

        var stillUsedContentKeys = Set<String>()
        for (id, entry) in currentState.entries where id != folderID && !removedIDs.contains(id) {
            if case .item(let item) = entry {
                for version in item.versions {
                    for ref in version.content {
                        stillUsedContentKeys.insert(ref.key)
                    }
                }
            }
        }
        var dropContents = Set<String>()
        for id in removedIDs {
            if case .item(let item) = currentState.entries[id] {
                for version in item.versions {
                    for ref in version.content where !stillUsedContentKeys.contains(ref.key) {
                        dropContents.insert(ref.key)
                    }
                }
            }
        }

        let edits = DriveV3Edits(
            put: [updatedFolder],
            remove: Array(removedIDs),
            contents: [],
            dropContents: Array(dropContents)
        )
        let epochs = currentCacheEpochs()
        currentState = try await store.commit(edits, on: currentState)
        try rememberIfUnlocked(currentState, epochs: epochs)
        return try await catalogWithOverlay(for: currentState)
    }

    /// Inserts a new `.shared` mount folder into My Drive (or updates an existing active mount for the same Space).
    func mountSharedFolder(
        name: String,
        parent: UUID?,
        mount: DriveSharedMount
    ) async throws -> (folder: DriveItem, catalog: DriveCatalog) {
        var currentState = try await latest()
        let stored = currentState.storedItems
        if let parent {
            guard let targetParent = stored[parent],
                  targetParent.kind == .folder,
                  targetParent.trashedAt == nil,
                  !Self.hasSharedAncestor(parent, in: stored) else {
                throw DriveError.invalidLocation
            }
        }

        // If this Space is already mounted (non-trashed), update its mount metadata in place.
        if let existing = stored.values.first(where: {
            $0.kind == .shared && $0.trashedAt == nil && $0.sharedMount?.spaceURI == mount.spaceURI
        }) {
            let catalog = try await updateSharedMount(folderID: existing.id, mount: mount)
            let updatedFolder = catalog.items[existing.id] ?? existing
            return (updatedFolder, catalog)
        }

        let takenNames = Set(
            stored.values
                .filter { $0.parent == parent && $0.trashedAt == nil }
                .map { DriveFormat.nameKey($0.name) }
        )
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = cleaned.isEmpty ? "Shared Folder" : cleaned
        let resolvedName = try DriveCatalog.uniqueName(baseName, excluding: takenNames)
        let now = Date()
        let mounted = DriveV3Item(
            id: UUID(),
            parent: parent,
            name: resolvedName,
            kind: .shared,
            created: now,
            modified: now,
            starred: false,
            trashedAt: nil,
            versions: [],
            sharedMount: mount
        )
        let edits = DriveV3Edits(put: [mounted], remove: [], contents: [], dropContents: [])
        let epochs = currentCacheEpochs()
        currentState = try await store.commit(edits, on: currentState)
        try rememberIfUnlocked(currentState, epochs: epochs)
        let catalog = try await catalogWithOverlay(for: currentState)
        return (catalog.items[mounted.id] ?? DriveItem(mounted), catalog)
    }

    /// Persists updated `DriveSharedMount` metadata (key version, role, member count) on an existing mounted folder.
    func updateSharedMount(folderID: UUID, mount: DriveSharedMount) async throws -> DriveCatalog {
        var currentState = try await latest()
        guard case .item(let existing) = currentState.entries[folderID],
              existing.kind == .shared else {
            throw DriveError.invalidLocation
        }
        let updated = DriveV3Item(
            id: existing.id,
            parent: existing.parent,
            name: existing.name,
            kind: .shared,
            created: existing.created,
            modified: Date(),
            starred: existing.starred,
            trashedAt: existing.trashedAt,
            versions: [],
            sharedMount: mount
        )
        let edits = DriveV3Edits(put: [updated], remove: [], contents: [], dropContents: [])
        let epochs = currentCacheEpochs()
        currentState = try await store.commit(edits, on: currentState)
        try rememberIfUnlocked(currentState, epochs: epochs)
        return try await catalogWithOverlay(for: currentState)
    }

    private func catalogWithOverlay(for currentState: DriveV3State) async throws -> DriveCatalog {
        guard let sharedCoordinator else { return try currentState.catalog() }
        let active = Self.activeMounts(in: currentState)
        guard !active.isEmpty else {
            await sharedCoordinator.invalidate()
            return try currentState.catalog()
        }
        let driveKeys = try await store.keys()
        let pinStore = try? await loadPinStore()
        let overlaid = await sharedCoordinator.syncMounts(active, driveKeys: driveKeys, pinStore: pinStore)
        return try Self.overlayCatalog(from: currentState, overlaidItems: overlaid)
    }

    private static func activeMounts(in state: DriveV3State) -> [(folderID: UUID, mount: DriveSharedMount)] {
        state.storedItems.values
            .filter { $0.kind == .shared && $0.trashedAt == nil }
            .sorted { $0.id.uuidString < $1.id.uuidString }
            .compactMap { item in
                guard let mount = item.sharedMount else { return nil }
                return (folderID: item.id, mount: mount)
            }
    }

    private static func overlayCatalog(from state: DriveV3State, overlaidItems: [DriveItem]) throws -> DriveCatalog {
        var merged = state.storedItems
        for item in overlaidItems where merged[item.id] == nil {
            merged[item.id] = item
        }
        let catalog = try DriveCatalog(revision: state.sequence, items: DriveV3State.settled(merged))
        try catalog.validate()
        return catalog
    }

    private static func owningMount(of id: UUID, in items: [UUID: DriveItem], mountIDs: Set<UUID>) -> UUID? {
        var cursor = items[id]?.parent
        var steps = 0
        while let parent = cursor, steps <= DriveFormat.maximumDepth + 2 {
            if mountIDs.contains(parent) { return parent }
            cursor = items[parent]?.parent
            steps += 1
        }
        return nil
    }

    private static func hasSharedAncestor(_ id: UUID, in items: [UUID: DriveItem]) -> Bool {
        var cursor = items[id]?.parent
        var steps = 0
        while let parent = cursor, steps <= DriveFormat.maximumDepth + 2 {
            if items[parent]?.kind == .shared { return true }
            cursor = items[parent]?.parent
            steps += 1
        }
        return false
    }

    private static func validateNoNestedSharedFolders(in items: [UUID: DriveItem]) throws {
        for item in items.values where item.kind == .shared {
            if hasSharedAncestor(item.id, in: items) {
                throw DriveError.invalidLocation
            }
        }
    }

    // MARK: Saving

    /// Folders and small changes go first, then new files a few at a time, then deletions. Whatever was saved
    /// before an interruption is whole, and stays.
    func commit(_ catalog: DriveCatalog, replacing before: DriveCatalog, from source: any DriveReadable,
                progress: @escaping DriveProgress) async throws -> DriveCatalog {
        try catalog.validate()
        try Self.validateNoNestedSharedFolders(in: catalog.items)
        var state = try await latest()
        if state.sequence < before.revision { state = try await current() }
        guard state.sequence == before.revision else { throw DriveError.conflict }

        let active = Self.activeMounts(in: state)
        let mountIDs = Set(active.map(\.folderID))

        var personalDraftItems: [UUID: DriveItem] = [:]
        var draftByMount: [UUID: [UUID: DriveItem]] = [:]
        for (id, item) in catalog.items {
            if let mountID = Self.owningMount(of: id, in: catalog.items, mountIDs: mountIDs) {
                draftByMount[mountID, default: [:]][id] = item
            } else {
                personalDraftItems[id] = item
            }
        }

        var beforeByMount: [UUID: [UUID: DriveItem]] = [:]
        for (id, item) in before.items {
            if let mountID = Self.owningMount(of: id, in: before.items, mountIDs: mountIDs) {
                beforeByMount[mountID, default: [:]][id] = item
            }
        }

        // Commit edited mounted shared-folder subtrees via DriveSharedFolderCoordinator.
        // Untouched mounts are never contacted, so an unreachable foreign PDS does not block personal commits.
        if !active.isEmpty {
            for (folderID, mount) in active {
                let mountBefore = beforeByMount[folderID] ?? [:]
                let mountDraft = draftByMount[folderID] ?? [:]
                guard mountBefore != mountDraft else { continue }
                guard let sharedCoordinator else { throw DriveError.readOnly }
                let driveKeys = try await store.keys()
                let pinStore = try? await loadPinStore()
                _ = try await sharedCoordinator.commitSubtree(
                    folderID: folderID,
                    mount: mount,
                    beforeItems: mountBefore,
                    draftItems: mountDraft,
                    from: source,
                    driveKeys: driveKeys,
                    pinStore: pinStore
                )
            }
        }

        let personalCatalog = DriveCatalog(revision: catalog.revision, items: personalDraftItems)
        let changes = try DriveV3Changes(from: state.catalog(), to: personalCatalog, state: state)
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
            let originals = Dictionary(personalCatalog.items.values.flatMap(\.versions).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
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
        guard let sharedCoordinator else { return try state.catalog() }
        let remainingActive = Self.activeMounts(in: state)
        guard !remainingActive.isEmpty else { return try state.catalog() }
        let overlaid = await sharedCoordinator.cachedOverlayItems(for: remainingActive)
        return try Self.overlayCatalog(from: state, overlaidItems: overlaid)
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
