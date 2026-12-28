import AppKit
import FileProvider
import Foundation
import Network

/// Coordinates background synchronization for all enabled ATProtoDrive cloud domains.
/// Used by `ATProtoDriveSyncAgent` when `ATProtoDrive.app` is closed, and directly
/// testable in `ATProtoDriveTests`.
actor DriveBackgroundSyncRunner {
    static let defaultMaxConcurrentAccounts = 4

    let configStore: DriveSharedConfigStore
    let signalLedger: DriveSignalLedger
    let offlineRoot: URL
    let locksRoot: URL
    let vaultStore: any DriveVaultKeyStore
    let maxConcurrentAccounts: Int
    let storageFactory: @Sendable (String) async throws -> any DriveStorage
    let teamStorageFactory: @Sendable (DrivePersistedTeamDriveRecord) async throws -> any DriveStorage
    let signalDomain: @Sendable (NSFileProviderDomain) async -> Void
    let invalidateAuthCache: @Sendable (String?) async -> Void

    private struct AccountSyncOutcome: Sendable {
        let index: Int
        let status: DriveDomainSyncStatus?
        let sawTransientFailure: Bool
    }

    private var consecutiveFailures = 0
    private var monitor: NWPathMonitor?
    private var signalTokens: [DriveSignalObserverToken] = []
    private var workspaceTokens: [NSObjectProtocol] = []
    private var wakeupTask: Task<Void, Never>?
    private var wakeupWaiter: CheckedContinuation<Void, Never>?

    init(
        configStore: DriveSharedConfigStore = DriveSharedConfigStore(),
        signalLedger: DriveSignalLedger? = nil,
        offlineRoot: URL = DriveSharedContainer.offlineRootURL(),
        locksRoot: URL = DriveSharedContainer.locksRootURL(),
        vaultStore: any DriveVaultKeyStore = KeychainDriveVaultKeyStore(),
        maxConcurrentAccounts: Int = DriveBackgroundSyncRunner.defaultMaxConcurrentAccounts,
        storageFactory: @escaping @Sendable (String) async throws -> any DriveStorage = { did in
            try await DriveSharedAuthClient.makePersonalStorage(
                for: did,
                replica: DriveReplica(root: DriveSharedContainer.offlineRootURL(), account: did),
                acquireAuthLock: false
            )
        },
        teamStorageFactory: @escaping @Sendable (DrivePersistedTeamDriveRecord) async throws -> any DriveStorage = { record in
            try await DriveSharedAuthClient.makeTeamDriveStorage(
                spaceURI: record.spaceURI,
                groupDID: record.groupDID,
                accountDID: record.accountDID,
                replica: DriveReplica(
                    root: DriveSharedContainer.offlineRootURL(),
                    account: TeamDriveMetadata.replicaKey(for: record.spaceURI)
                )
            )
        },
        signalDomain: (@Sendable (NSFileProviderDomain) async -> Void)? = nil,
        invalidateAuthCache: @escaping @Sendable (String?) async -> Void = { accountDID in
            if let accountDID {
                await DriveSharedAuthClient.invalidateCachedStorage(for: accountDID)
            } else {
                await DriveSharedAuthClient.invalidateAllCachedStorage()
            }
        }
    ) {
        let resolvedLedger = signalLedger ?? DriveSignalLedger(root: configStore.root)
        self.configStore = configStore
        self.signalLedger = resolvedLedger
        self.offlineRoot = offlineRoot
        self.locksRoot = locksRoot
        self.vaultStore = vaultStore
        self.maxConcurrentAccounts = max(1, maxConcurrentAccounts)
        self.storageFactory = storageFactory
        self.teamStorageFactory = teamStorageFactory
        self.signalDomain = signalDomain ?? { domain in
            if let manager = NSFileProviderManager(for: domain) {
                try? await manager.signalEnumerator(for: .workingSet)
            }
            resolvedLedger.record(.driveDidChange, scope: .domain(domain.identifier.rawValue))
        }
        self.invalidateAuthCache = invalidateAuthCache
    }

    private enum SyncWorkItem: Sendable {
        case account(index: Int, did: String, record: DrivePersistedAccountRecord?, fallbackHandle: String)
        case team(index: Int, record: DrivePersistedTeamDriveRecord)
    }

    @discardableResult
    func syncAll(force: Bool = false) async -> [DriveDomainSyncStatus] {
        let config = configStore.loadConfig()
        let accounts = configStore.loadAccounts()
        let accountMap = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
        let orderedAccounts: [(did: String, record: DrivePersistedAccountRecord?)] = config.enabledAccountDIDs
            .sorted()
            .map { did in (did, accountMap[did]) }
        let orderedTeamDrives: [DrivePersistedTeamDriveRecord] = config.enabledTeamDrives
            .sorted { $0.spaceURI < $1.spaceURI }

        var workItems: [SyncWorkItem] = []
        workItems.reserveCapacity(orderedAccounts.count + orderedTeamDrives.count)
        for item in orderedAccounts {
            workItems.append(.account(
                index: workItems.count,
                did: item.did,
                record: item.record,
                fallbackHandle: config.accountHandles[item.did] ?? ""
            ))
        }
        for teamRecord in orderedTeamDrives {
            workItems.append(.team(index: workItems.count, record: teamRecord))
        }

        guard !workItems.isEmpty else {
            consecutiveFailures = 0
            return []
        }

        let limit = max(1, maxConcurrentAccounts)
        let configStore = self.configStore
        let offlineRoot = self.offlineRoot
        let locksRoot = self.locksRoot
        let vaultStore = self.vaultStore
        let storageFactory = self.storageFactory
        let teamStorageFactory = self.teamStorageFactory
        let signalDomain = self.signalDomain

        var outcomes: [AccountSyncOutcome] = []
        outcomes.reserveCapacity(workItems.count)

        await withTaskGroup(of: AccountSyncOutcome.self) { group in
            var nextIndex = 0

            func enqueueNext(into group: inout TaskGroup<AccountSyncOutcome>) {
                guard nextIndex < workItems.count, !Task.isCancelled else { return }
                let item = workItems[nextIndex]
                nextIndex += 1
                group.addTask {
                    switch item {
                    case .account(let index, let did, let record, let fallbackHandle):
                        return await Self.syncAccount(
                            index: index,
                            did: did,
                            record: record,
                            fallbackHandle: fallbackHandle,
                            syncPaused: config.isPaused(accountDID: did),
                            force: force,
                            configStore: configStore,
                            offlineRoot: offlineRoot,
                            locksRoot: locksRoot,
                            vaultStore: vaultStore,
                            storageFactory: storageFactory,
                            signalDomain: signalDomain
                        )
                    case .team(let index, let teamRecord):
                        return await Self.syncTeamDrive(
                            index: index,
                            teamRecord: teamRecord,
                            syncPaused: config.isPaused(accountDID: teamRecord.accountDID),
                            force: force,
                            configStore: configStore,
                            offlineRoot: offlineRoot,
                            locksRoot: locksRoot,
                            vaultStore: vaultStore,
                            teamStorageFactory: teamStorageFactory,
                            signalDomain: signalDomain
                        )
                    }
                }
            }

            for _ in 0..<min(limit, workItems.count) {
                enqueueNext(into: &group)
            }

            while let outcome = await group.next() {
                outcomes.append(outcome)
                enqueueNext(into: &group)
            }
        }

        let sortedOutcomes = outcomes.sorted { $0.index < $1.index }
        let sawTransientFailure = sortedOutcomes.contains(where: \.sawTransientFailure)
        let results = sortedOutcomes.compactMap(\.status)

        consecutiveFailures = sawTransientFailure ? min(consecutiveFailures + 1, 6) : 0
        return results
    }

    private static func syncAccount(
        index: Int,
        did: String,
        record: DrivePersistedAccountRecord?,
        fallbackHandle: String,
        syncPaused: Bool,
        force: Bool,
        configStore: DriveSharedConfigStore,
        offlineRoot: URL,
        locksRoot: URL,
        vaultStore: any DriveVaultKeyStore,
        storageFactory: @escaping @Sendable (String) async throws -> any DriveStorage,
        signalDomain: @escaping @Sendable (NSFileProviderDomain) async -> Void
    ) async -> AccountSyncOutcome {
        guard !Task.isCancelled else {
            return AccountSyncOutcome(index: index, status: nil, sawTransientFailure: false)
        }
        let handle = record?.handle ?? fallbackHandle
        let domain = DriveDomainDescriptor.makeAccountDomain(did: did, handle: handle)
        let domainID = domain.identifier.rawValue
        let replica = DriveReplica(root: offlineRoot, account: did)
        let stateStore = DriveDomainStateStore(domainID: domainID, root: configStore.root)

        let priorStatus = configStore.loadStatus(for: domainID)
        guard record != nil else {
            await DriveSharedAuthClient.invalidateCachedStorage(for: did)
            let status = DriveDomainSyncStatus(
                domainID: domainID,
                accountDID: did,
                displayName: priorStatus?.displayName ?? domain.displayName,
                state: .authRequired,
                lastCheckedAt: Date(),
                lastSyncedAt: priorStatus?.lastSyncedAt,
                pendingChangesCount: priorStatus?.pendingChangesCount ?? 0,
                remoteRevision: priorStatus?.remoteRevision,
                localGeneration: priorStatus?.localGeneration,
                lastError: DriveSyncAuthError.authenticationRequired.localizedDescription,
                transferItems: priorStatus?.transferItems ?? []
            )
            try? configStore.saveStatus(status)
            if priorStatus?.state != .authRequired {
                await signalDomain(domain)
            }
            return AccountSyncOutcome(index: index, status: status, sawTransientFailure: false)
        }
        if let spaceURI = try? SpaceDriveStorage.personalSpaceURI(forAccountDID: did) {
            do {
                try vaultStore.requireNotLocked(for: spaceURI)
            } catch {
                SpaceVaultLockRegistry.shared.lockSpace(spaceURI)
                await DriveSharedAuthClient.invalidateCachedStorage(for: did)
                let status = DriveDomainSyncStatus(
                    domainID: domainID,
                    accountDID: did,
                    displayName: domain.displayName,
                    state: .vaultLocked,
                    lastCheckedAt: Date(),
                    lastSyncedAt: priorStatus?.lastSyncedAt,
                    pendingChangesCount: 0,
                    remoteRevision: priorStatus?.remoteRevision,
                    localGeneration: nil,
                    lastError: error.localizedDescription
                )
                try? configStore.saveStatus(status)
                if priorStatus?.state != .vaultLocked {
                    await signalDomain(domain)
                }
                return AccountSyncOutcome(index: index, status: status, sawTransientFailure: false)
            }
        }

        if syncPaused && !force {
            let local = try? await replica.readState()
            let pendingIDs = local?.pendingItemIDs ?? []
            let transferItems = DriveFileProviderEngine.makeTransferItems(
                from: local?.snapshot.catalog,
                pendingIDs: pendingIDs,
                state: .pending
            )
            let status = DriveDomainSyncStatus(
                domainID: domainID,
                accountDID: did,
                displayName: domain.displayName,
                state: .paused,
                lastCheckedAt: Date(),
                lastSyncedAt: priorStatus?.lastSyncedAt,
                pendingChangesCount: pendingIDs.count,
                remoteRevision: local?.baseRevision,
                localGeneration: local?.snapshot.catalog.revision,
                transferItems: transferItems
            )
            try? configStore.saveStatus(status)
            return AccountSyncOutcome(index: index, status: status, sawTransientFailure: false)
        }

        let engine = DriveFileProviderEngine(
            domainID: domainID,
            displayName: domain.displayName,
            backend: .cloud(
                accountDID: did,
                replica: replica,
                remoteProvider: { try await storageFactory(did) },
                remoteLockURL: DriveCrossProcessLock.remoteLockURL(forAccountDID: did, locksRoot: locksRoot)
            ),
            stateStore: stateStore,
            configStore: configStore,
            vaultStore: vaultStore,
            onNotifyChange: { _, _ in }
        )

        do {
            let changed = try await engine.syncWithRemote(force: force)
            let updatedStatus = configStore.loadStatus(for: domainID)
            if changed || priorStatus?.state != updatedStatus?.state {
                await signalDomain(domain)
            }
            return AccountSyncOutcome(index: index, status: updatedStatus, sawTransientFailure: false)
        } catch DriveError.offlineConflict {
            let updatedStatus = configStore.loadStatus(for: domainID)
            if priorStatus?.state != .conflict {
                await signalDomain(domain)
            }
            return AccountSyncOutcome(index: index, status: updatedStatus, sawTransientFailure: false)
        } catch DriveError.vaultLocked {
            await DriveSharedAuthClient.invalidateCachedStorage(for: did)
            let updatedStatus = configStore.loadStatus(for: domainID)
            if priorStatus?.state != .vaultLocked {
                await signalDomain(domain)
            }
            return AccountSyncOutcome(index: index, status: updatedStatus, sawTransientFailure: false)
        } catch {
            let updatedStatus = configStore.loadStatus(for: domainID)
            if priorStatus?.state != updatedStatus?.state {
                await signalDomain(domain)
            }
            return AccountSyncOutcome(
                index: index,
                status: updatedStatus,
                sawTransientFailure: !DriveSharedAuthClient.isAuthError(error)
            )
        }
    }

    private static func syncTeamDrive(
        index: Int,
        teamRecord: DrivePersistedTeamDriveRecord,
        syncPaused: Bool,
        force: Bool,
        configStore: DriveSharedConfigStore,
        offlineRoot: URL,
        locksRoot: URL,
        vaultStore: any DriveVaultKeyStore,
        teamStorageFactory: @escaping @Sendable (DrivePersistedTeamDriveRecord) async throws -> any DriveStorage,
        signalDomain: @escaping @Sendable (NSFileProviderDomain) async -> Void
    ) async -> AccountSyncOutcome {
        guard !Task.isCancelled else {
            return AccountSyncOutcome(index: index, status: nil, sawTransientFailure: false)
        }
        let domain = DriveDomainDescriptor.makeTeamDomain(
            spaceURI: teamRecord.spaceURI,
            groupDID: teamRecord.groupDID,
            accountDID: teamRecord.accountDID,
            displayName: teamRecord.displayName
        )
        let domainID = domain.identifier.rawValue
        let replica = DriveReplica(
            root: offlineRoot,
            account: TeamDriveMetadata.replicaKey(for: teamRecord.spaceURI)
        )
        let stateStore = DriveDomainStateStore(domainID: domainID, root: configStore.root)

        let priorStatus = configStore.loadStatus(for: domainID)
        do {
            try vaultStore.requireNotLocked(for: teamRecord.spaceURI)
        } catch {
            SpaceVaultLockRegistry.shared.lockSpace(teamRecord.spaceURI)
            let status = DriveDomainSyncStatus(
                domainID: domainID,
                accountDID: teamRecord.accountDID,
                displayName: domain.displayName,
                state: .vaultLocked,
                lastCheckedAt: Date(),
                lastSyncedAt: priorStatus?.lastSyncedAt,
                pendingChangesCount: 0,
                remoteRevision: priorStatus?.remoteRevision,
                localGeneration: nil,
                lastError: error.localizedDescription
            )
            try? configStore.saveStatus(status)
            if priorStatus?.state != .vaultLocked {
                await signalDomain(domain)
            }
            return AccountSyncOutcome(index: index, status: status, sawTransientFailure: false)
        }

        if syncPaused && !force {
            let local = try? await replica.readState()
            let pendingIDs = local?.pendingItemIDs ?? []
            let transferItems = DriveFileProviderEngine.makeTransferItems(
                from: local?.snapshot.catalog,
                pendingIDs: pendingIDs,
                state: .pending
            )
            let status = DriveDomainSyncStatus(
                domainID: domainID,
                accountDID: teamRecord.accountDID,
                displayName: domain.displayName,
                state: .paused,
                lastCheckedAt: Date(),
                lastSyncedAt: priorStatus?.lastSyncedAt,
                pendingChangesCount: pendingIDs.count,
                remoteRevision: local?.baseRevision,
                localGeneration: local?.snapshot.catalog.revision,
                transferItems: transferItems
            )
            try? configStore.saveStatus(status)
            return AccountSyncOutcome(index: index, status: status, sawTransientFailure: false)
        }

        let engine = DriveFileProviderEngine(
            domainID: domainID,
            displayName: domain.displayName,
            backend: .cloud(
                accountDID: teamRecord.accountDID,
                replica: replica,
                remoteProvider: { try await teamStorageFactory(teamRecord) },
                remoteLockURL: DriveCrossProcessLock.remoteLockURL(forTeamSpaceURI: teamRecord.spaceURI, locksRoot: locksRoot)
            ),
            stateStore: stateStore,
            configStore: configStore,
            vaultStore: vaultStore,
            onNotifyChange: { _, _ in }
        )

        do {
            let changed = try await engine.syncWithRemote(force: force)
            let updatedStatus = configStore.loadStatus(for: domainID)
            if changed || priorStatus?.state != updatedStatus?.state {
                await signalDomain(domain)
            }
            return AccountSyncOutcome(index: index, status: updatedStatus, sawTransientFailure: false)
        } catch DriveError.offlineConflict {
            let updatedStatus = configStore.loadStatus(for: domainID)
            if priorStatus?.state != .conflict {
                await signalDomain(domain)
            }
            return AccountSyncOutcome(index: index, status: updatedStatus, sawTransientFailure: false)
        } catch DriveError.vaultLocked {
            let updatedStatus = configStore.loadStatus(for: domainID)
            if priorStatus?.state != .vaultLocked {
                await signalDomain(domain)
            }
            return AccountSyncOutcome(index: index, status: updatedStatus, sawTransientFailure: false)
        } catch {
            let updatedStatus = configStore.loadStatus(for: domainID)
            if priorStatus?.state != updatedStatus?.state {
                await signalDomain(domain)
            }
            return AccountSyncOutcome(
                index: index,
                status: updatedStatus,
                sawTransientFailure: !DriveSharedAuthClient.isAuthError(error)
            )
        }
    }

    private func triggerWakeup() {
        if let waiter = wakeupWaiter {
            wakeupWaiter = nil
            waiter.resume()
        }
    }

    private func waitForNextCycle(interval: TimeInterval) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                try? await Task.sleep(for: .seconds(interval))
            }
            group.addTask {
                await withCheckedContinuation { continuation in
                    Task { await self.setWakeupWaiter(continuation) }
                }
            }
            await group.next()
            group.cancelAll()
            await self.clearWakeupWaiter()
        }
    }

    private func setWakeupWaiter(_ continuation: CheckedContinuation<Void, Never>) {
        if let existing = wakeupWaiter {
            existing.resume()
        }
        wakeupWaiter = continuation
    }

    private func clearWakeupWaiter() {
        if let existing = wakeupWaiter {
            wakeupWaiter = nil
            existing.resume()
        }
    }

    /// Wakes when a server's limit ends, and not before then if every account is waiting for one.
    func nextPollInterval(after statuses: [DriveDomainSyncStatus], now: Date = Date()) -> TimeInterval {
        let ends = statuses.compactMap { $0.state == .limited ? $0.resumesAt : nil }
        guard let first = ends.min() else { return usualPollInterval() }
        let left = max(1, first.timeIntervalSince(now))
        return ends.count == statuses.count ? left : min(usualPollInterval(), left)
    }

    private func usualPollInterval() -> TimeInterval {
        let base = TimeInterval(configStore.loadConfig().clampedPollIntervalSeconds)
        if consecutiveFailures == 0 { return base }
        let multiplier = min(pow(2.0, Double(consecutiveFailures - 1)), 5.0)
        return min(max(base, 30) * multiplier, 300)
    }

    func handleVerifiedSignal(_ entry: DriveSignalEntry) async {
        switch entry.kind {
        case .authResolved:
            switch entry.scope {
            case .global:
                await invalidateAuthCache(nil)
            case .domain(let domainID):
                if let accountDID = resolveAccountDID(forDomainID: domainID) {
                    await invalidateAuthCache(accountDID)
                }
            }
            triggerWakeup()
        case .syncRequested, .configDidChange:
            triggerWakeup()
        case .driveDidChange:
            break
        }
    }

    private func resolveAccountDID(forDomainID domainID: String) -> String? {
        if let matched = configStore.loadAccounts().first(where: {
            DriveDomainDescriptor.domainRawID(forAccountDID: $0.id) == domainID
        }) {
            return matched.id
        }
        let config = configStore.loadConfig()
        if let matched = config.enabledAccountDIDs.first(where: {
            DriveDomainDescriptor.domainRawID(forAccountDID: $0) == domainID
        }) {
            return matched
        }
        if let team = config.enabledTeamDrives.first(where: {
            DriveDomainDescriptor.domainRawID(forTeamSpaceURI: $0.spaceURI) == domainID
        }) {
            return team.accountDID
        }
        return configStore.loadStatus(for: domainID)?.accountDID
    }

    func stop() {
        monitor?.cancel()
        monitor = nil
        for token in signalTokens {
            token.invalidate()
        }
        signalTokens.removeAll()
        for token in workspaceTokens {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        workspaceTokens.removeAll()
        wakeupTask?.cancel()
        wakeupTask = nil
        clearWakeupWaiter()
    }

    func runDaemon() async {
        let pathMonitor = NWPathMonitor()
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied, let self else { return }
            Task { await self.triggerWakeup() }
        }
        pathMonitor.start(queue: DispatchQueue(label: "blue.catbird.atprotodrive.syncagent.network"))
        self.monitor = pathMonitor

        let signalToken = signalLedger.observe(kinds: [.syncRequested, .configDidChange, .authResolved]) { [weak self] entry in
            guard let self else { return }
            Task {
                await self.handleVerifiedSignal(entry)
            }
        }
        signalTokens.append(signalToken)

        let wakeToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            Task { await self.triggerWakeup() }
        }
        workspaceTokens.append(wakeToken)

        defer { stop() }

        while !Task.isCancelled {
            let interval = await nextPollInterval(after: syncAll(force: false))
            await waitForNextCycle(interval: interval)
        }
    }
}
