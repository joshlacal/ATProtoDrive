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
    let offlineRoot: URL
    let locksRoot: URL
    let vaultStore: any DriveVaultKeyStore
    let maxConcurrentAccounts: Int
    let storageFactory: @Sendable (String) async throws -> any DriveStorage
    let signalDomain: @Sendable (NSFileProviderDomain) async -> Void

    private struct AccountSyncOutcome: Sendable {
        let index: Int
        let status: DriveDomainSyncStatus?
        let sawTransientFailure: Bool
    }

    private var consecutiveFailures = 0
    private var monitor: NWPathMonitor?
    private var notificationTokens: [NSObjectProtocol] = []
    private var wakeupTask: Task<Void, Never>?
    private var wakeupWaiter: CheckedContinuation<Void, Never>?

    init(
        configStore: DriveSharedConfigStore = DriveSharedConfigStore(),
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
        signalDomain: @escaping @Sendable (NSFileProviderDomain) async -> Void = { domain in
            if let manager = NSFileProviderManager(for: domain) {
                try? await manager.signalEnumerator(for: .workingSet)
            }
            DriveDistributedSignals.post(DriveDistributedSignals.driveDidChange, domainID: domain.identifier.rawValue)
        }
    ) {
        self.configStore = configStore
        self.offlineRoot = offlineRoot
        self.locksRoot = locksRoot
        self.vaultStore = vaultStore
        self.maxConcurrentAccounts = max(1, maxConcurrentAccounts)
        self.storageFactory = storageFactory
        self.signalDomain = signalDomain
    }

    @discardableResult
    func syncAll(force: Bool = false) async -> [DriveDomainSyncStatus] {
        let config = configStore.loadConfig()
        let accounts = configStore.loadAccounts()
        let accountMap = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
        let orderedAccounts: [(index: Int, did: String, record: DrivePersistedAccountRecord)] = config.enabledAccountDIDs
            .sorted()
            .compactMap { did in accountMap[did].map { (did, $0) } }
            .enumerated()
            .map { (index: $0.offset, did: $0.element.0, record: $0.element.1) }

        guard !orderedAccounts.isEmpty else {
            consecutiveFailures = 0
            return []
        }

        let limit = max(1, maxConcurrentAccounts)
        let configStore = self.configStore
        let offlineRoot = self.offlineRoot
        let locksRoot = self.locksRoot
        let vaultStore = self.vaultStore
        let storageFactory = self.storageFactory
        let signalDomain = self.signalDomain

        var outcomes: [AccountSyncOutcome] = []
        outcomes.reserveCapacity(orderedAccounts.count)

        await withTaskGroup(of: AccountSyncOutcome.self) { group in
            var nextIndex = 0

            func enqueueNext(into group: inout TaskGroup<AccountSyncOutcome>) {
                guard nextIndex < orderedAccounts.count, !Task.isCancelled else { return }
                let item = orderedAccounts[nextIndex]
                nextIndex += 1
                let accountPaused = config.isPaused(accountDID: item.did)
                group.addTask {
                    await Self.syncAccount(
                        index: item.index,
                        did: item.did,
                        record: item.record,
                        syncPaused: accountPaused,
                        force: force,
                        configStore: configStore,
                        offlineRoot: offlineRoot,
                        locksRoot: locksRoot,
                        vaultStore: vaultStore,
                        storageFactory: storageFactory,
                        signalDomain: signalDomain
                    )
                }
            }

            for _ in 0..<min(limit, orderedAccounts.count) {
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
        record: DrivePersistedAccountRecord,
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
        let domain = DriveDomainDescriptor.makeAccountDomain(did: did, handle: record.handle)
        let domainID = domain.identifier.rawValue
        let replica = DriveReplica(root: offlineRoot, account: did)
        let stateStore = DriveDomainStateStore(domainID: domainID, root: configStore.root)

        let priorStatus = configStore.loadStatus(for: domainID)
        if let spaceURI = try? SpaceDriveStorage.personalSpaceURI(forAccountDID: did) {
            do {
                try vaultStore.requireNotLocked(for: spaceURI)
            } catch {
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
            let snap = try? await replica.snapshot()
            let pendingIDs = (try? await replica.pendingItemIDs()) ?? []
            let transferItems = DriveFileProviderEngine.makeTransferItems(
                from: snap?.catalog,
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
                remoteRevision: try? await replica.baseRevision(),
                localGeneration: snap?.catalog.revision,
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
            return AccountSyncOutcome(index: index, status: updatedStatus, sawTransientFailure: true)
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

    func stop() {
        monitor?.cancel()
        monitor = nil
        for token in notificationTokens {
            DriveDistributedSignals.removeObserver(token)
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        notificationTokens.removeAll()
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

        for name in [DriveDistributedSignals.syncRequested, DriveDistributedSignals.configDidChange, DriveDistributedSignals.authResolved] {
            let token = DriveDistributedSignals.observe(name) { [weak self] _ in
                guard let self else { return }
                Task {
                    if name == DriveDistributedSignals.authResolved {
                        await DriveSharedAuthClient.invalidateAllCachedStorage()
                    }
                    await self.triggerWakeup()
                }
            }
            notificationTokens.append(token)
        }

        let wakeToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            Task { await self.triggerWakeup() }
        }
        notificationTokens.append(wakeToken)

        defer { stop() }

        while !Task.isCancelled {
            let interval = await nextPollInterval(after: syncAll(force: false))
            await waitForNextCycle(interval: interval)
        }
    }
}
