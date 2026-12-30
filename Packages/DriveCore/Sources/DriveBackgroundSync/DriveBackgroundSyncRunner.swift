import AppKit
import DriveCore
import FileProvider
import Foundation
import Network
import os

/// Snapshot of system network state tracked by `DriveBackgroundSyncRunner`.
public struct DriveNetworkConditions: Equatable, Sendable {
    public var isSatisfied: Bool
    public var isConstrained: Bool
    public var isExpensive: Bool

    public static let satisfied = DriveNetworkConditions(isSatisfied: true, isConstrained: false, isExpensive: false)
    public static let offline = DriveNetworkConditions(isSatisfied: false, isConstrained: false, isExpensive: false)

    public init(isSatisfied: Bool = true, isConstrained: Bool = false, isExpensive: Bool = false) {
        self.isSatisfied = isSatisfied
        self.isConstrained = isConstrained
        self.isExpensive = isExpensive
    }

    public init(path: NWPath) {
        self.isSatisfied = path.status == .satisfied
        self.isConstrained = path.isConstrained
        self.isExpensive = path.isExpensive
    }
}

/// Diagnostic snapshot of a single configured Finder domain for CLI (`--status`) and UI diagnostics.
public struct DriveSyncDiagnosticDomain: Codable, Equatable, Sendable {
    public let kind: String
    public let domainID: String
    public let displayName: String
    public let accountDID: String?
    public let spaceURI: String?
    public let state: DriveSyncHealthState
    public let isPaused: Bool
    public let pendingChangesCount: Int
    public let lastCheckedAt: Date?
    public let lastSyncedAt: Date?
    public let resumesAt: Date?
    public let remoteRevision: Int?
    public let localGeneration: Int?
    public let activeTransferCount: Int
    public let lastError: String?

    public init(
        kind: String,
        domainID: String,
        displayName: String,
        accountDID: String?,
        spaceURI: String?,
        state: DriveSyncHealthState,
        isPaused: Bool,
        pendingChangesCount: Int,
        lastCheckedAt: Date?,
        lastSyncedAt: Date?,
        resumesAt: Date?,
        remoteRevision: Int?,
        localGeneration: Int?,
        activeTransferCount: Int,
        lastError: String?
    ) {
        self.kind = kind
        self.domainID = domainID
        self.displayName = displayName
        self.accountDID = accountDID
        self.spaceURI = spaceURI
        self.state = state
        self.isPaused = isPaused
        self.pendingChangesCount = pendingChangesCount
        self.lastCheckedAt = lastCheckedAt
        self.lastSyncedAt = lastSyncedAt
        self.resumesAt = resumesAt
        self.remoteRevision = remoteRevision
        self.localGeneration = localGeneration
        self.activeTransferCount = activeTransferCount
        self.lastError = lastError
    }
}

/// Complete non-secret diagnostic snapshot of Finder & Background Sync configuration and status.
public struct DriveSyncDiagnosticReport: Codable, Equatable, Sendable {
    public let generatedAt: Date
    public let appGroupIdentifier: String
    public let syncStatePath: String
    public let localDriveEnabled: Bool
    public let backgroundSyncEnabled: Bool
    public let syncPaused: Bool
    public let pollIntervalSeconds: Int
    public let showMenuBarExtra: Bool
    public let configuredAccountCount: Int
    public let configuredTeamDriveCount: Int
    public let domains: [DriveSyncDiagnosticDomain]

    public init(
        generatedAt: Date,
        appGroupIdentifier: String,
        syncStatePath: String,
        localDriveEnabled: Bool,
        backgroundSyncEnabled: Bool,
        syncPaused: Bool,
        pollIntervalSeconds: Int,
        showMenuBarExtra: Bool,
        configuredAccountCount: Int,
        configuredTeamDriveCount: Int,
        domains: [DriveSyncDiagnosticDomain]
    ) {
        self.generatedAt = generatedAt
        self.appGroupIdentifier = appGroupIdentifier
        self.syncStatePath = syncStatePath
        self.localDriveEnabled = localDriveEnabled
        self.backgroundSyncEnabled = backgroundSyncEnabled
        self.syncPaused = syncPaused
        self.pollIntervalSeconds = pollIntervalSeconds
        self.showMenuBarExtra = showMenuBarExtra
        self.configuredAccountCount = configuredAccountCount
        self.configuredTeamDriveCount = configuredTeamDriveCount
        self.domains = domains
    }

    public func formattedJSON() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(self)
        return String(bytes: data, encoding: .utf8) ?? ""
    }

    public func formattedText() -> String {
        let formatter = ISO8601DateFormatter()
        var lines: [String] = []
        lines.append("ATProtoDrive Background Sync Status")
        lines.append("Generated: \(formatter.string(from: generatedAt))")
        lines.append("App Group: \(appGroupIdentifier)")
        lines.append("Sync State: \(syncStatePath)")
        lines.append(
            "Background Sync: \(backgroundSyncEnabled ? "enabled" : "disabled") | " +
            "Global Pause: \(syncPaused ? "paused" : "active") | " +
            "Poll Interval: \(pollIntervalSeconds)s | " +
            "Menu Bar: \(showMenuBarExtra ? "shown" : "hidden")"
        )
        lines.append("Configured Drives: local=\(localDriveEnabled ? "yes" : "no"), accounts=\(configuredAccountCount), teams=\(configuredTeamDriveCount)")

        if domains.isEmpty {
            lines.append("Mounted Domains: none")
        } else {
            lines.append("")
            lines.append("Domains (\(domains.count)):")
            for domain in domains {
                var parts: [String] = [
                    "[\(domain.kind)] \(domain.displayName) (\(domain.domainID))",
                    "state=\(domain.state.rawValue)"
                ]
                if domain.isPaused {
                    parts.append("paused=true")
                }
                if domain.pendingChangesCount > 0 {
                    parts.append("pending=\(domain.pendingChangesCount)")
                }
                if let rev = domain.remoteRevision {
                    parts.append("remoteRev=\(rev)")
                }
                if let gen = domain.localGeneration {
                    parts.append("localGen=\(gen)")
                }
                if let synced = domain.lastSyncedAt {
                    parts.append("lastSynced=\(formatter.string(from: synced))")
                }
                if let resumes = domain.resumesAt {
                    parts.append("resumesAt=\(formatter.string(from: resumes))")
                }
                lines.append("  - " + parts.joined(separator: " | "))
                if let error = domain.lastError, !error.isEmpty {
                    lines.append("    error: \(error)")
                }
            }
        }
        return lines.joined(separator: "\n")
    }
}

/// Tracks generations emitted by this runner itself so `.driveDidChange` wakeups ignore self-echoes.
private final class SelfEmittedSignalTracker: Sendable {
    private static let maxTrackedGenerations = 64
    private let state = OSAllocatedUnfairLock(initialState: [UInt64]())

    func record(_ generation: UInt64) {
        state.withLock { history in
            history.append(generation)
            if history.count > Self.maxTrackedGenerations {
                history.removeFirst(history.count - Self.maxTrackedGenerations)
            }
        }
    }

    func contains(_ generation: UInt64) -> Bool {
        state.withLock { $0.contains(generation) }
    }
}

/// Coordinates background synchronization for all enabled ATProtoDrive cloud domains.
/// Used by `ATProtoDriveSyncAgent` when `ATProtoDrive.app` is closed, and directly
/// testable in `ATProtoDriveTests`.
public actor DriveBackgroundSyncRunner {
    public static let defaultMaxConcurrentAccounts = 4
    public static let maxBackoffIntervalSeconds: TimeInterval = 600
    public static let offlineIdlePollIntervalSeconds: TimeInterval = 300
    public static let constrainedIdleMaxPollIntervalSeconds: TimeInterval = 900

    public let configStore: DriveSharedConfigStore
    public let signalLedger: DriveSignalLedger
    public let offlineRoot: URL
    public let locksRoot: URL
    public let vaultStore: any DriveVaultKeyStore
    public let maxConcurrentAccounts: Int
    public let storageFactory: @Sendable (String) async throws -> any DriveStorage
    public let teamStorageFactory: @Sendable (DrivePersistedTeamDriveRecord) async throws -> any DriveStorage
    public let signalDomain: @Sendable (NSFileProviderDomain) async -> Void
    public let invalidateAuthCache: @Sendable (String?) async -> Void

    private struct AccountSyncOutcome: Sendable {
        let index: Int
        let status: DriveDomainSyncStatus?
        let sawTransientFailure: Bool
    }

    private let selfEmittedTracker: SelfEmittedSignalTracker
    private(set) var consecutiveFailures = 0
    private(set) var networkConditions: DriveNetworkConditions = .satisfied
    private(set) var isLowPowerModeEnabled: Bool
    private(set) var isSystemAsleep = false
    private var pendingWakeup = false
    private var wakeupEpoch: UInt64 = 0
    private var activeWaitEpoch: UInt64?
    private var monitor: NWPathMonitor?
    private var signalTokens: [DriveSignalObserverToken] = []
    private var workspaceTokens: [NSObjectProtocol] = []
    private var powerStateToken: NSObjectProtocol?
    private var wakeDebounceTask: Task<Void, Never>?
    private var wakeupWaiter: CheckedContinuation<Void, Never>?

    public init(
        configStore: DriveSharedConfigStore = DriveSharedConfigStore(),
        signalLedger: DriveSignalLedger? = nil,
        offlineRoot: URL = DriveSharedContainer.offlineRootURL(),
        locksRoot: URL = DriveSharedContainer.locksRootURL(),
        vaultStore: any DriveVaultKeyStore = KeychainDriveVaultKeyStore(),
        maxConcurrentAccounts: Int = DriveBackgroundSyncRunner.defaultMaxConcurrentAccounts,
        initialLowPowerMode: Bool? = nil,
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
        let tracker = SelfEmittedSignalTracker()
        self.selfEmittedTracker = tracker
        if let initialLowPowerMode {
            self.isLowPowerModeEnabled = initialLowPowerMode
        } else if DriveSharedContainer.isTestingEnvironment() {
            self.isLowPowerModeEnabled = false
        } else {
            self.isLowPowerModeEnabled = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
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
            if let entry = resolvedLedger.record(.driveDidChange, scope: .domain(domain.identifier.rawValue)) {
                tracker.record(entry.generation)
            }
        }
        self.invalidateAuthCache = invalidateAuthCache
    }

    public static func diagnosticReport(
        configStore: DriveSharedConfigStore = DriveSharedConfigStore(),
        now: Date = Date()
    ) -> DriveSyncDiagnosticReport {
        let config = configStore.loadConfig()
        let accounts = configStore.loadAccounts()
        let accountMap = Dictionary(accounts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let statuses = configStore.loadAllStatuses()

        var domains: [DriveSyncDiagnosticDomain] = []
        if config.localDriveEnabled {
            let localID = DriveDomainDescriptor.localDomainRawID
            let status = statuses[localID]
            domains.append(DriveSyncDiagnosticDomain(
                kind: "local",
                domainID: localID,
                displayName: DriveDomainDescriptor.localDisplayName,
                accountDID: nil,
                spaceURI: nil,
                state: status?.state ?? .upToDate,
                isPaused: false,
                pendingChangesCount: status?.pendingChangesCount ?? 0,
                lastCheckedAt: status?.lastCheckedAt,
                lastSyncedAt: status?.lastSyncedAt,
                resumesAt: status?.resumesAt,
                remoteRevision: status?.remoteRevision,
                localGeneration: status?.localGeneration,
                activeTransferCount: status?.transferItems.filter { $0.state != .synced }.count ?? 0,
                lastError: status?.lastError
            ))
        }

        for did in config.enabledAccountDIDs.sorted() {
            let handle = accountMap[did]?.handle ?? config.accountHandles[did] ?? ""
            let domainID = DriveDomainDescriptor.domainRawID(forAccountDID: did)
            let displayName = DriveDomainDescriptor.displayName(forAccountHandle: handle, did: did)
            let status = statuses[domainID]
            let paused = config.isPaused(accountDID: did)
            let effectiveState: DriveSyncHealthState = paused ? .paused : (status?.state ?? .upToDate)
            domains.append(DriveSyncDiagnosticDomain(
                kind: "account",
                domainID: domainID,
                displayName: status?.displayName ?? displayName,
                accountDID: did,
                spaceURI: nil,
                state: effectiveState,
                isPaused: paused,
                pendingChangesCount: status?.pendingChangesCount ?? 0,
                lastCheckedAt: status?.lastCheckedAt,
                lastSyncedAt: status?.lastSyncedAt,
                resumesAt: status?.resumesAt,
                remoteRevision: status?.remoteRevision,
                localGeneration: status?.localGeneration,
                activeTransferCount: status?.transferItems.filter { $0.state != .synced }.count ?? 0,
                lastError: status?.lastError
            ))
        }

        for team in config.enabledTeamDrives.sorted(by: { $0.spaceURI < $1.spaceURI }) {
            let domainID = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: team.spaceURI)
            let displayName = DriveDomainDescriptor.displayName(forTeamDrive: team.displayName, groupDID: team.groupDID)
            let status = statuses[domainID]
            let paused = config.isPaused(accountDID: team.accountDID)
            let effectiveState: DriveSyncHealthState = paused ? .paused : (status?.state ?? .upToDate)
            domains.append(DriveSyncDiagnosticDomain(
                kind: "team",
                domainID: domainID,
                displayName: status?.displayName ?? displayName,
                accountDID: team.accountDID,
                spaceURI: team.spaceURI,
                state: effectiveState,
                isPaused: paused,
                pendingChangesCount: status?.pendingChangesCount ?? 0,
                lastCheckedAt: status?.lastCheckedAt,
                lastSyncedAt: status?.lastSyncedAt,
                resumesAt: status?.resumesAt,
                remoteRevision: status?.remoteRevision,
                localGeneration: status?.localGeneration,
                activeTransferCount: status?.transferItems.filter { $0.state != .synced }.count ?? 0,
                lastError: status?.lastError
            ))
        }

        return DriveSyncDiagnosticReport(
            generatedAt: now,
            appGroupIdentifier: DriveSharedContainer.appGroupIdentifier,
            syncStatePath: configStore.root.path,
            localDriveEnabled: config.localDriveEnabled,
            backgroundSyncEnabled: config.backgroundSyncEnabled,
            syncPaused: config.syncPaused,
            pollIntervalSeconds: config.clampedPollIntervalSeconds,
            showMenuBarExtra: config.showMenuBarExtra,
            configuredAccountCount: config.enabledAccountDIDs.count,
            configuredTeamDriveCount: config.enabledTeamDrives.count,
            domains: domains
        )
    }

    private enum SyncWorkItem: Sendable {
        case account(index: Int, did: String, record: DrivePersistedAccountRecord?, fallbackHandle: String)
        case team(index: Int, record: DrivePersistedTeamDriveRecord)
    }

    public func updateNetworkConditions(_ conditions: DriveNetworkConditions) {
        let wasOffline = !networkConditions.isSatisfied
        let wasConstrained = networkConditions.isConstrained
        networkConditions = conditions
        if conditions.isSatisfied && (wasOffline || (wasConstrained && !conditions.isConstrained)) {
            if wasOffline {
                consecutiveFailures = 0
            }
            triggerWakeup()
        }
    }

    public func updateLowPowerMode(_ enabled: Bool) {
        let wasLowPower = isLowPowerModeEnabled
        isLowPowerModeEnabled = enabled
        if wasLowPower && !enabled {
            triggerWakeup()
        }
    }

    public func handleWillSleep() {
        isSystemAsleep = true
        wakeDebounceTask?.cancel()
        wakeDebounceTask = nil
    }

    public func handleDidWake(settleDelay: Duration = .seconds(2)) {
        isSystemAsleep = false
        consecutiveFailures = 0
        wakeDebounceTask?.cancel()
        if settleDelay <= .zero {
            wakeDebounceTask = nil
            triggerWakeup()
            return
        }
        wakeDebounceTask = Task { [weak self] in
            do {
                try await Task.sleep(for: settleDelay)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.triggerWakeup()
        }
    }

    @discardableResult
    public func syncAll(force: Bool = false) async -> [DriveDomainSyncStatus] {
        let config = configStore.loadConfig()
        let accounts = configStore.loadAccounts()
        let accountMap = Dictionary(accounts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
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

        if !force && isSystemAsleep {
            return workItems.compactMap { item in
                switch item {
                case .account(_, let did, _, _):
                    configStore.loadStatus(for: DriveDomainDescriptor.domainRawID(forAccountDID: did))
                case .team(_, let teamRecord):
                    configStore.loadStatus(for: DriveDomainDescriptor.domainRawID(forTeamSpaceURI: teamRecord.spaceURI))
                }
            }
        }

        let networkAvailable = networkConditions.isSatisfied
        let limit = max(1, maxConcurrentAccounts)
        let configStore = self.configStore
        let offlineRoot = self.offlineRoot
        let locksRoot = self.locksRoot
        let vaultStore = self.vaultStore
        let storageFactory = self.storageFactory
        let teamStorageFactory = self.teamStorageFactory
        let signalDomain = self.signalDomain
        let invalidateAuthCache = self.invalidateAuthCache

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
                            networkAvailable: networkAvailable,
                            force: force,
                            configStore: configStore,
                            offlineRoot: offlineRoot,
                            locksRoot: locksRoot,
                            vaultStore: vaultStore,
                            storageFactory: storageFactory,
                            signalDomain: signalDomain,
                            invalidateAuthCache: invalidateAuthCache
                        )
                    case .team(let index, let teamRecord):
                        return await Self.syncTeamDrive(
                            index: index,
                            teamRecord: teamRecord,
                            syncPaused: config.isPaused(accountDID: teamRecord.accountDID),
                            networkAvailable: networkAvailable,
                            force: force,
                            configStore: configStore,
                            offlineRoot: offlineRoot,
                            locksRoot: locksRoot,
                            vaultStore: vaultStore,
                            teamStorageFactory: teamStorageFactory,
                            signalDomain: signalDomain,
                            invalidateAuthCache: invalidateAuthCache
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

        if force || networkAvailable {
            consecutiveFailures = sawTransientFailure ? min(consecutiveFailures + 1, 6) : 0
        }
        return results
    }

    private static func syncAccount(
        index: Int,
        did: String,
        record: DrivePersistedAccountRecord?,
        fallbackHandle: String,
        syncPaused: Bool,
        networkAvailable: Bool,
        force: Bool,
        configStore: DriveSharedConfigStore,
        offlineRoot: URL,
        locksRoot: URL,
        vaultStore: any DriveVaultKeyStore,
        storageFactory: @escaping @Sendable (String) async throws -> any DriveStorage,
        signalDomain: @escaping @Sendable (NSFileProviderDomain) async -> Void,
        invalidateAuthCache: @escaping @Sendable (String?) async -> Void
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
            await invalidateAuthCache(did)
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
                await invalidateAuthCache(did)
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
                remoteRevision: local?.baseRevision ?? priorStatus?.remoteRevision,
                localGeneration: local?.snapshot.catalog.revision ?? priorStatus?.localGeneration,
                transferItems: transferItems
            )
            try? configStore.saveStatus(status)
            return AccountSyncOutcome(index: index, status: status, sawTransientFailure: false)
        }

        if !networkAvailable && !force {
            let local = try? await replica.readState()
            let pendingIDs = local?.pendingItemIDs ?? []
            let transferItems = DriveFileProviderEngine.makeTransferItems(
                from: local?.snapshot.catalog,
                pendingIDs: pendingIDs,
                state: .pending
            )
            let offlineState: DriveSyncHealthState = pendingIDs.isEmpty ? .offline : .pendingUpload
            let status = DriveDomainSyncStatus(
                domainID: domainID,
                accountDID: did,
                displayName: domain.displayName,
                state: offlineState,
                lastCheckedAt: Date(),
                lastSyncedAt: priorStatus?.lastSyncedAt,
                pendingChangesCount: pendingIDs.count,
                remoteRevision: local?.baseRevision ?? priorStatus?.remoteRevision,
                localGeneration: local?.snapshot.catalog.revision ?? priorStatus?.localGeneration,
                lastError: nil,
                transferItems: transferItems
            )
            try? configStore.saveStatus(status)
            if priorStatus?.state != offlineState {
                await signalDomain(domain)
            }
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
            await invalidateAuthCache(did)
            let updatedStatus = configStore.loadStatus(for: domainID)
            if priorStatus?.state != .vaultLocked {
                await signalDomain(domain)
            }
            return AccountSyncOutcome(index: index, status: updatedStatus, sawTransientFailure: false)
        } catch {
            let resolvedStatus = ensureErrorStatus(
                for: domainID,
                accountDID: did,
                displayName: domain.displayName,
                error: error,
                priorStatus: priorStatus,
                configStore: configStore
            )
            if priorStatus?.state != resolvedStatus.state {
                await signalDomain(domain)
            }
            let isTransient = !DriveSharedAuthClient.isAuthError(error) && isTransientFailureState(resolvedStatus.state)
            return AccountSyncOutcome(index: index, status: resolvedStatus, sawTransientFailure: isTransient)
        }
    }

    private static func syncTeamDrive(
        index: Int,
        teamRecord: DrivePersistedTeamDriveRecord,
        syncPaused: Bool,
        networkAvailable: Bool,
        force: Bool,
        configStore: DriveSharedConfigStore,
        offlineRoot: URL,
        locksRoot: URL,
        vaultStore: any DriveVaultKeyStore,
        teamStorageFactory: @escaping @Sendable (DrivePersistedTeamDriveRecord) async throws -> any DriveStorage,
        signalDomain: @escaping @Sendable (NSFileProviderDomain) async -> Void,
        invalidateAuthCache: @escaping @Sendable (String?) async -> Void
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
            await invalidateAuthCache(teamRecord.accountDID)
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
                remoteRevision: local?.baseRevision ?? priorStatus?.remoteRevision,
                localGeneration: local?.snapshot.catalog.revision ?? priorStatus?.localGeneration,
                transferItems: transferItems
            )
            try? configStore.saveStatus(status)
            return AccountSyncOutcome(index: index, status: status, sawTransientFailure: false)
        }

        if !networkAvailable && !force {
            let local = try? await replica.readState()
            let pendingIDs = local?.pendingItemIDs ?? []
            let transferItems = DriveFileProviderEngine.makeTransferItems(
                from: local?.snapshot.catalog,
                pendingIDs: pendingIDs,
                state: .pending
            )
            let offlineState: DriveSyncHealthState = pendingIDs.isEmpty ? .offline : .pendingUpload
            let status = DriveDomainSyncStatus(
                domainID: domainID,
                accountDID: teamRecord.accountDID,
                displayName: domain.displayName,
                state: offlineState,
                lastCheckedAt: Date(),
                lastSyncedAt: priorStatus?.lastSyncedAt,
                pendingChangesCount: pendingIDs.count,
                remoteRevision: local?.baseRevision ?? priorStatus?.remoteRevision,
                localGeneration: local?.snapshot.catalog.revision ?? priorStatus?.localGeneration,
                lastError: nil,
                transferItems: transferItems
            )
            try? configStore.saveStatus(status)
            if priorStatus?.state != offlineState {
                await signalDomain(domain)
            }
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
            await invalidateAuthCache(teamRecord.accountDID)
            let updatedStatus = configStore.loadStatus(for: domainID)
            if priorStatus?.state != .vaultLocked {
                await signalDomain(domain)
            }
            return AccountSyncOutcome(index: index, status: updatedStatus, sawTransientFailure: false)
        } catch {
            let resolvedStatus = ensureErrorStatus(
                for: domainID,
                accountDID: teamRecord.accountDID,
                displayName: domain.displayName,
                error: error,
                priorStatus: priorStatus,
                configStore: configStore
            )
            if priorStatus?.state != resolvedStatus.state {
                await signalDomain(domain)
            }
            let isTransient = !DriveSharedAuthClient.isAuthError(error) && isTransientFailureState(resolvedStatus.state)
            return AccountSyncOutcome(index: index, status: resolvedStatus, sawTransientFailure: isTransient)
        }
    }

    private static func isTransientFailureState(_ state: DriveSyncHealthState) -> Bool {
        switch state {
        case .authRequired, .vaultLocked, .conflict, .limited, .paused:
            return false
        case .error, .offline, .pendingUpload, .syncing, .upToDate:
            return true
        }
    }

    private static func ensureErrorStatus(
        for domainID: String,
        accountDID: String?,
        displayName: String,
        error: Error,
        priorStatus: DriveDomainSyncStatus?,
        configStore: DriveSharedConfigStore
    ) -> DriveDomainSyncStatus {
        if let updated = configStore.loadStatus(for: domainID),
           updated.updatedAt != priorStatus?.updatedAt || updated.state != priorStatus?.state {
            return updated
        }
        let state: DriveSyncHealthState = DriveSharedAuthClient.isAuthError(error) ? .authRequired : .error
        let fallback = DriveDomainSyncStatus(
            domainID: domainID,
            accountDID: accountDID,
            displayName: displayName,
            state: state,
            lastCheckedAt: Date(),
            lastSyncedAt: priorStatus?.lastSyncedAt,
            pendingChangesCount: priorStatus?.pendingChangesCount ?? 0,
            remoteRevision: priorStatus?.remoteRevision,
            localGeneration: priorStatus?.localGeneration,
            lastError: error.localizedDescription,
            transferItems: priorStatus?.transferItems ?? []
        )
        try? configStore.saveStatus(fallback)
        return fallback
    }

    public func triggerWakeup() {
        if let waiter = wakeupWaiter {
            wakeupWaiter = nil
            activeWaitEpoch = nil
            pendingWakeup = false
            waiter.resume()
        } else {
            pendingWakeup = true
            activeWaitEpoch = nil
        }
    }

    public func waitForNextCycle(interval: TimeInterval) async {
        guard !Task.isCancelled else { return }
        if pendingWakeup {
            pendingWakeup = false
            return
        }
        wakeupEpoch &+= 1
        let epoch = wakeupEpoch
        activeWaitEpoch = epoch

        let timerTask = Task { [weak self] in
            if interval > 0 {
                try? await Task.sleep(for: .seconds(interval))
            }
            await self?.completeWaitCycle(epoch: epoch)
        }

        await withTaskCancellationHandler {
            await suspendForWaitCycle(epoch: epoch)
        } onCancel: {
            timerTask.cancel()
            Task { await self.completeWaitCycle(epoch: epoch) }
        }
        timerTask.cancel()
    }

    private func suspendForWaitCycle(epoch: UInt64) async {
        if pendingWakeup || activeWaitEpoch != epoch || Task.isCancelled {
            pendingWakeup = false
            if activeWaitEpoch == epoch { activeWaitEpoch = nil }
            return
        }
        await withCheckedContinuation { continuation in
            if pendingWakeup || activeWaitEpoch != epoch || Task.isCancelled {
                pendingWakeup = false
                if activeWaitEpoch == epoch { activeWaitEpoch = nil }
                continuation.resume()
            } else {
                if let existing = wakeupWaiter {
                    existing.resume()
                }
                wakeupWaiter = continuation
            }
        }
    }

    private func completeWaitCycle(epoch: UInt64) {
        guard activeWaitEpoch == epoch else { return }
        activeWaitEpoch = nil
        if let waiter = wakeupWaiter {
            wakeupWaiter = nil
            waiter.resume()
        }
    }

    private func clearWakeupWaiter() {
        activeWaitEpoch = nil
        if let existing = wakeupWaiter {
            wakeupWaiter = nil
            existing.resume()
        }
    }

    /// Wakes when a server's limit ends, applies exponential backoff on transient failures,
    /// stays calm while offline (waking immediately when `NWPathMonitor` reports connectivity),
    /// and throttles idle polling under macOS Low Data Mode or Low Power Mode.
    public func nextPollInterval(after statuses: [DriveDomainSyncStatus], now: Date = Date()) -> TimeInterval {
        if !networkConditions.isSatisfied {
            return max(usualPollInterval(), Self.offlineIdlePollIntervalSeconds)
        }
        let ends = statuses.compactMap { $0.state == .limited ? $0.resumesAt : nil }
        if let first = ends.min() {
            let left = max(1, first.timeIntervalSince(now))
            let baseInterval = effectivePollInterval(for: statuses)
            return ends.count == statuses.count ? left : min(baseInterval, left)
        }
        return effectivePollInterval(for: statuses)
    }

    private func effectivePollInterval(for statuses: [DriveDomainSyncStatus]) -> TimeInterval {
        let interval = usualPollInterval()
        guard networkConditions.isConstrained || isLowPowerModeEnabled else { return interval }
        let hasPendingUploads = statuses.contains {
            $0.pendingChangesCount > 0 || $0.state == .pendingUpload
        }
        if hasPendingUploads {
            return interval
        }
        return min(max(interval * 3.0, Self.offlineIdlePollIntervalSeconds), Self.constrainedIdleMaxPollIntervalSeconds)
    }

    private func usualPollInterval() -> TimeInterval {
        let base = TimeInterval(configStore.loadConfig().clampedPollIntervalSeconds)
        if consecutiveFailures == 0 { return base }
        let multiplier = min(pow(2.0, Double(consecutiveFailures)), 10.0)
        return min(max(base, 30) * multiplier, Self.maxBackoffIntervalSeconds)
    }

    public func handleVerifiedSignal(_ entry: DriveSignalEntry) async {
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
            consecutiveFailures = 0
            triggerWakeup()
        case .syncRequested, .configDidChange:
            triggerWakeup()
        case .driveDidChange:
            guard !selfEmittedTracker.contains(entry.generation) else { return }
            if await hasPendingLocalChanges(for: entry.scope) {
                triggerWakeup()
            }
        }
    }

    private func hasPendingLocalChanges(for scope: DriveSignalScope) async -> Bool {
        let config = configStore.loadConfig()
        switch scope {
        case .global:
            for did in config.enabledAccountDIDs where !config.isPaused(accountDID: did) {
                let replica = DriveReplica(root: offlineRoot, account: did)
                if let pending = try? await replica.pendingItemIDs(), !pending.isEmpty {
                    return true
                }
            }
            for team in config.enabledTeamDrives where !config.isPaused(accountDID: team.accountDID) {
                let replica = DriveReplica(root: offlineRoot, account: TeamDriveMetadata.replicaKey(for: team.spaceURI))
                if let pending = try? await replica.pendingItemIDs(), !pending.isEmpty {
                    return true
                }
            }
            return false
        case .domain(let domainID):
            if domainID == DriveDomainDescriptor.localDomainRawID {
                return false
            }
            if let did = config.enabledAccountDIDs.first(where: {
                DriveDomainDescriptor.domainRawID(forAccountDID: $0) == domainID
            }) {
                guard !config.isPaused(accountDID: did) else { return false }
                let replica = DriveReplica(root: offlineRoot, account: did)
                return ((try? await replica.pendingItemIDs())?.isEmpty == false)
            }
            if let team = config.enabledTeamDrives.first(where: {
                DriveDomainDescriptor.domainRawID(forTeamSpaceURI: $0.spaceURI) == domainID
            }) {
                guard !config.isPaused(accountDID: team.accountDID) else { return false }
                let replica = DriveReplica(root: offlineRoot, account: TeamDriveMetadata.replicaKey(for: team.spaceURI))
                return ((try? await replica.pendingItemIDs())?.isEmpty == false)
            }
            return false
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

    public func hasPendingWakeup() -> Bool {
        pendingWakeup
    }

    public func stop() {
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
        if let powerStateToken {
            NotificationCenter.default.removeObserver(powerStateToken)
            self.powerStateToken = nil
        }
        wakeDebounceTask?.cancel()
        wakeDebounceTask = nil
        pendingWakeup = false
        clearWakeupWaiter()
    }

    public func runDaemon() async {
        let pathMonitor = NWPathMonitor()
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let conditions = DriveNetworkConditions(path: path)
            guard let self else { return }
            Task { await self.updateNetworkConditions(conditions) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "blue.catbird.atprotodrive.syncagent.network"))
        self.monitor = pathMonitor

        let signalToken = signalLedger.observe(kinds: [.driveDidChange, .syncRequested, .configDidChange, .authResolved]) { [weak self] entry in
            guard let self else { return }
            Task {
                await self.handleVerifiedSignal(entry)
            }
        }
        signalTokens.append(signalToken)

        let sleepToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            Task { await self.handleWillSleep() }
        }
        workspaceTokens.append(sleepToken)

        let wakeToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            Task { await self.handleDidWake() }
        }
        workspaceTokens.append(wakeToken)

        powerStateToken = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            let enabled = ProcessInfo.processInfo.isLowPowerModeEnabled
            guard let self else { return }
            Task { await self.updateLowPowerMode(enabled) }
        }

        defer { stop() }

        while !Task.isCancelled {
            let statuses = await syncAll(force: false)
            guard !Task.isCancelled else { break }
            let interval = nextPollInterval(after: statuses)
            await waitForNextCycle(interval: interval)
        }
    }
}
