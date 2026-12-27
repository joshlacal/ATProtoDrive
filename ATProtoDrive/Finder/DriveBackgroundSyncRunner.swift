import AppKit
import FileProvider
import Foundation
import Network

/// Coordinates background synchronization for all enabled ATProtoDrive cloud domains.
/// Used by `ATProtoDriveSyncAgent` when `ATProtoDrive.app` is closed, and directly
/// testable in `ATProtoDriveTests`.
actor DriveBackgroundSyncRunner {
    let configStore: DriveSharedConfigStore
    let offlineRoot: URL
    let locksRoot: URL
    let storageFactory: @Sendable (String) async throws -> any DriveStorage
    let teamStorageFactory: @Sendable (DrivePersistedTeamDriveRecord) async throws -> any DriveStorage
    let signalDomain: @Sendable (NSFileProviderDomain) async -> Void

    private var consecutiveFailures = 0
    private var monitor: NWPathMonitor?
    private var notificationTokens: [NSObjectProtocol] = []
    private var wakeupTask: Task<Void, Never>?
    private var wakeupWaiter: CheckedContinuation<Void, Never>?

    init(
        configStore: DriveSharedConfigStore = DriveSharedConfigStore(),
        offlineRoot: URL = DriveSharedContainer.offlineRootURL(),
        locksRoot: URL = DriveSharedContainer.locksRootURL(),
        storageFactory: @escaping @Sendable (String) async throws -> any DriveStorage = { did in
            try await DriveSharedAuthClient.makePersonalStorage(for: did)
        },
        teamStorageFactory: @escaping @Sendable (DrivePersistedTeamDriveRecord) async throws -> any DriveStorage = { record in
            try await DriveSharedAuthClient.makeTeamDriveStorage(
                spaceURI: record.spaceURI,
                groupDID: record.groupDID,
                accountDID: record.accountDID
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
        self.storageFactory = storageFactory
        self.teamStorageFactory = teamStorageFactory
        self.signalDomain = signalDomain
    }

    @discardableResult
    func syncAll(force: Bool = false) async -> [DriveDomainSyncStatus] {
        let config = configStore.loadConfig()
        let accounts = configStore.loadAccounts()
        let accountMap = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
        var results: [DriveDomainSyncStatus] = []
        var sawTransientFailure = false

        for did in config.enabledAccountDIDs.sorted() {
            guard !Task.isCancelled else { break }
            guard let record = accountMap[did] else { continue }
            let domain = DriveDomainDescriptor.makeAccountDomain(did: did, handle: record.handle)
            let domainID = domain.identifier.rawValue
            let replica = DriveReplica(root: offlineRoot, account: did)
            let stateStore = DriveDomainStateStore(domainID: domainID, root: configStore.root)

            if config.syncPaused && !force {
                let pending = (try? await replica.pendingItemIDs().count) ?? 0
                let status = DriveDomainSyncStatus(
                    domainID: domainID,
                    accountDID: did,
                    displayName: domain.displayName,
                    state: .paused,
                    lastCheckedAt: Date(),
                    lastSyncedAt: configStore.loadStatus(for: domainID)?.lastSyncedAt,
                    pendingChangesCount: pending,
                    remoteRevision: try? await replica.baseRevision(),
                    localGeneration: try? await replica.snapshot()?.catalog.revision
                )
                try? configStore.saveStatus(status)
                results.append(status)
                continue
            }

            let priorStatus = configStore.loadStatus(for: domainID)
            let engine = DriveFileProviderEngine(
                domainID: domainID,
                displayName: domain.displayName,
                backend: .cloud(
                    accountDID: did,
                    replica: replica,
                    remoteProvider: { [storageFactory] in try await storageFactory(did) },
                    remoteLockURL: DriveCrossProcessLock.remoteLockURL(forAccountDID: did, locksRoot: locksRoot)
                ),
                stateStore: stateStore,
                configStore: configStore,
                onNotifyChange: { _, _ in }
            )

            do {
                let changed = try await engine.syncWithRemote(force: force)
                let updatedStatus = configStore.loadStatus(for: domainID)
                if let updatedStatus {
                    results.append(updatedStatus)
                }
                if changed || priorStatus?.state != updatedStatus?.state {
                    await signalDomain(domain)
                }
            } catch DriveError.offlineConflict {
                if let updatedStatus = configStore.loadStatus(for: domainID) {
                    results.append(updatedStatus)
                }
                if priorStatus?.state != .conflict {
                    await signalDomain(domain)
                }
            } catch {
                sawTransientFailure = true
                let updatedStatus = configStore.loadStatus(for: domainID)
                if let updatedStatus {
                    results.append(updatedStatus)
                }
                if priorStatus?.state != updatedStatus?.state {
                    await signalDomain(domain)
                }
            }
        }

        for teamRecord in config.enabledTeamDrives.sorted(by: { $0.spaceURI < $1.spaceURI }) {
            guard !Task.isCancelled else { break }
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

            if config.syncPaused && !force {
                let pending = (try? await replica.pendingItemIDs().count) ?? 0
                let status = DriveDomainSyncStatus(
                    domainID: domainID,
                    accountDID: teamRecord.accountDID,
                    displayName: domain.displayName,
                    state: .paused,
                    lastCheckedAt: Date(),
                    lastSyncedAt: configStore.loadStatus(for: domainID)?.lastSyncedAt,
                    pendingChangesCount: pending,
                    remoteRevision: try? await replica.baseRevision(),
                    localGeneration: try? await replica.snapshot()?.catalog.revision
                )
                try? configStore.saveStatus(status)
                results.append(status)
                continue
            }

            let priorStatus = configStore.loadStatus(for: domainID)
            let engine = DriveFileProviderEngine(
                domainID: domainID,
                displayName: domain.displayName,
                backend: .cloud(
                    accountDID: teamRecord.accountDID,
                    replica: replica,
                    remoteProvider: { [teamStorageFactory] in try await teamStorageFactory(teamRecord) },
                    remoteLockURL: DriveCrossProcessLock.remoteLockURL(forTeamSpaceURI: teamRecord.spaceURI, locksRoot: locksRoot)
                ),
                stateStore: stateStore,
                configStore: configStore,
                onNotifyChange: { _, _ in }
            )

            do {
                let changed = try await engine.syncWithRemote(force: force)
                let updatedStatus = configStore.loadStatus(for: domainID)
                if let updatedStatus {
                    results.append(updatedStatus)
                }
                if changed || priorStatus?.state != updatedStatus?.state {
                    await signalDomain(domain)
                }
            } catch DriveError.offlineConflict {
                if let updatedStatus = configStore.loadStatus(for: domainID) {
                    results.append(updatedStatus)
                }
                if priorStatus?.state != .conflict {
                    await signalDomain(domain)
                }
            } catch {
                sawTransientFailure = true
                let updatedStatus = configStore.loadStatus(for: domainID)
                if let updatedStatus {
                    results.append(updatedStatus)
                }
                if priorStatus?.state != updatedStatus?.state {
                    await signalDomain(domain)
                }
            }
        }

        consecutiveFailures = sawTransientFailure ? min(consecutiveFailures + 1, 6) : 0
        return results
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

    private func nextPollInterval() -> TimeInterval {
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
                Task { await self.triggerWakeup() }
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
            _ = await syncAll(force: false)
            let interval = nextPollInterval()
            await waitForNextCycle(interval: interval)
        }
    }
}
