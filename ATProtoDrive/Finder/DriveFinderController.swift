import AppKit
import FileProvider
import Foundation
import Observation
import ServiceManagement

/// Main-app coordinator for Finder File Provider domains and the background sync agent.
/// All `NSFileProviderManager` and `SMAppService` calls are automatically skipped during
/// XCTest and fixture runs so automated suites remain completely isolated.
@MainActor @Observable
final class DriveFinderController {
    let configStore: DriveSharedConfigStore
    let library: DriveLibrary
    let isDisabled: Bool

    private(set) var config: DriveFinderConfig
    private(set) var statuses: [String: DriveDomainSyncStatus] = [:]
    private(set) var registeredDomainIDs: Set<String> = []
    private(set) var userEnabledDomainIDs: Set<String> = []
    private(set) var agentStatus: SMAppService.Status = .notRegistered
    private(set) var busyDomainIDs: Set<String> = []
    private(set) var lastError: String?

    @ObservationIgnored private nonisolated(unsafe) var notificationTokens: [NSObjectProtocol] = []
    @ObservationIgnored private nonisolated(unsafe) var localNotificationTokens: [NSObjectProtocol] = []
    @ObservationIgnored private var agentPlistName: String { DriveSharedContainer.syncAgentPlistName }

    var showMenuBarExtra: Bool {
        get { !isDisabled && config.showMenuBarExtra }
        set {
            guard !isDisabled, config.showMenuBarExtra != newValue else { return }
            config.showMenuBarExtra = newValue
            persistConfig { $0.showMenuBarExtra = newValue }
        }
    }

    init(
        library: DriveLibrary,
        configStore: DriveSharedConfigStore = DriveSharedConfigStore(),
        isDisabled: Bool = DriveSharedContainer.isTestingOrFixtureEnvironment()
    ) {
        self.library = library
        self.configStore = configStore
        self.isDisabled = isDisabled
        self.config = isDisabled ? DriveFinderConfig() : configStore.loadConfig()
        if !isDisabled {
            self.statuses = configStore.loadAllStatuses()
            startObservers()
        }
    }

    deinit {
        for token in notificationTokens {
            DriveDistributedSignals.removeObserver(token)
        }
        for token in localNotificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    private func startObservers() {
        let token = DriveDistributedSignals.observe(DriveDistributedSignals.driveDidChange) { [weak self] domainID in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if domainID == DriveDomainDescriptor.localDomainRawID {
                    self.library.changed(nil)
                } else if let domainID {
                    if let did = self.accountDID(forDomainID: domainID) {
                        self.library.changed(did)
                    } else {
                        self.library.changed(nil)
                    }
                }
                await self.refresh()
            }
        }
        notificationTokens.append(token)

        let domainToken = NotificationCenter.default.addObserver(
            forName: .fileProviderDomainDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.refresh()
            }
        }
        localNotificationTokens.append(domainToken)
    }

    private func accountDID(forDomainID domainID: String) -> String? {
        for did in config.enabledAccountDIDs {
            if DriveDomainDescriptor.domainRawID(forAccountDID: did) == domainID {
                return did
            }
        }
        return statuses[domainID]?.accountDID
    }

    func domainID(for accountID: String?) -> String {
        if let accountID {
            return DriveDomainDescriptor.domainRawID(forAccountDID: accountID)
        }
        return DriveDomainDescriptor.localDomainRawID
    }

    func isMounted(for accountID: String?) -> Bool {
        let id = domainID(for: accountID)
        if registeredDomainIDs.contains(id) { return true }
        if let accountID { return config.enabledAccountDIDs.contains(accountID) }
        return config.localDriveEnabled
    }

    func isUserEnabled(for accountID: String?) -> Bool {
        let id = domainID(for: accountID)
        guard registeredDomainIDs.contains(id) else { return false }
        return userEnabledDomainIDs.contains(id)
    }

    var hasDisabledMountedDomains: Bool {
        registeredDomainIDs.contains { !userEnabledDomainIDs.contains($0) }
    }

    struct AggregateTransferEntry: Identifiable, Equatable, Sendable {
        var id: String { "\(domainID):\(item.id)" }
        let domainID: String
        let accountDID: String?
        let item: DriveDomainTransferItem
    }

    func status(for accountID: String?) -> DriveDomainSyncStatus? {
        statuses[domainID(for: accountID)]
    }

    func isPaused(accountDID: String?) -> Bool {
        config.isPaused(accountDID: accountDID)
    }

    func isAccountIndividuallyPaused(_ did: String) -> Bool {
        config.pausedAccountDIDs.contains(did)
    }

    var aggregateTransferItems: [AggregateTransferEntry] {
        var entries: [AggregateTransferEntry] = []
        for did in config.enabledAccountDIDs.sorted() {
            let id = DriveDomainDescriptor.domainRawID(forAccountDID: did)
            guard let status = statuses[id] else { continue }
            for item in status.transferItems {
                entries.append(AggregateTransferEntry(domainID: id, accountDID: did, item: item))
            }
        }
        entries.sort { lhs, rhs in
            let lhsActive = lhs.item.state != .synced
            let rhsActive = rhs.item.state != .synced
            if lhsActive != rhsActive { return lhsActive }
            if lhs.item.updatedAt != rhs.item.updatedAt { return lhs.item.updatedAt > rhs.item.updatedAt }
            return lhs.item.filename.localizedStandardCompare(rhs.item.filename) == .orderedAscending
        }
        return Array(entries.prefix(DriveDomainSyncStatus.maxSerializedTransferItems))
    }

    var totalPendingCount: Int {
        config.enabledAccountDIDs.reduce(0) { sum, did in
            let id = DriveDomainDescriptor.domainRawID(forAccountDID: did)
            return sum + (statuses[id]?.pendingChangesCount ?? 0)
        }
    }

    var totalRemainingBytes: Int64 {
        aggregateTransferItems
            .filter { $0.item.state != .synced }
            .reduce(Int64(0)) { $0 + $1.item.byteSize }
    }

    var aggregateHealthState: DriveSyncHealthState {
        if config.syncPaused { return .paused }
        let enabledDIDs = config.enabledAccountDIDs
        if !enabledDIDs.isEmpty && enabledDIDs.allSatisfy({ config.pausedAccountDIDs.contains($0) }) {
            return .paused
        }
        let activeStatuses = enabledDIDs
            .filter { !config.pausedAccountDIDs.contains($0) }
            .compactMap { statuses[DriveDomainDescriptor.domainRawID(forAccountDID: $0)] }
        if activeStatuses.contains(where: { $0.state == .conflict }) { return .conflict }
        if activeStatuses.contains(where: { $0.state == .vaultLocked }) { return .vaultLocked }
        if activeStatuses.contains(where: { $0.state == .authRequired }) { return .authRequired }
        if activeStatuses.contains(where: { $0.state == .error }) { return .error }
        if activeStatuses.contains(where: { $0.state == .limited }) { return .limited }
        if activeStatuses.contains(where: { $0.state == .syncing }) { return .syncing }
        if activeStatuses.contains(where: { $0.state == .pendingUpload }) { return .pendingUpload }
        if activeStatuses.contains(where: { $0.state == .offline }) { return .offline }
        return .upToDate
    }

    func refresh() async {
        guard !isDisabled else { return }
        config = configStore.loadConfig()
        statuses = configStore.loadAllStatuses()
        agentStatus = SMAppService.agent(plistName: agentPlistName).status
        do {
            let domains = try await NSFileProviderManager.domains()
            registeredDomainIDs = Set(domains.map(\.identifier.rawValue))
            userEnabledDomainIDs = Set(domains.filter(\.userEnabled).map(\.identifier.rawValue))
        } catch {
            lastError = error.localizedDescription
        }
    }

    func syncAccountsManifest(_ accounts: [AccountStore.Account]) async {
        guard !isDisabled else { return }
        let records = accounts.map {
            DrivePersistedAccountRecord(
                id: $0.id,
                handle: $0.handle,
                authMode: $0.authMode == .cab ? "cab" : "publicOAuth"
            )
        }
        try? await configStore.saveAccounts(records)
        _ = try? await configStore.updateConfig { cfg in
            for account in accounts {
                cfg.accountHandles[account.id] = account.handle
            }
        }
        config = configStore.loadConfig()
    }

    func setLocalDriveEnabled(_ enabled: Bool) async {
        guard !isDisabled else { return }
        let id = DriveDomainDescriptor.localDomainRawID
        busyDomainIDs.insert(id)
        lastError = nil
        defer { busyDomainIDs.remove(id) }

        let domain = DriveDomainDescriptor.makeLocalDomain()
        do {
            if enabled {
                try await NSFileProviderManager.add(domain)
                if let manager = NSFileProviderManager(for: domain) {
                    try? await manager.signalEnumerator(for: .workingSet)
                }
            } else {
                try await removeDomainIfPresent(rawID: id)
            }
            config = try await configStore.updateConfig { cfg in
                cfg.localDriveEnabled = enabled
            }
            DriveDistributedSignals.post(DriveDistributedSignals.configDidChange, domainID: id)
            await refresh()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func setAccountFinderEnabled(_ enabled: Bool, account: AccountStore.Account) async {
        guard !isDisabled else { return }
        let id = DriveDomainDescriptor.domainRawID(forAccountDID: account.id)
        busyDomainIDs.insert(id)
        lastError = nil
        defer { busyDomainIDs.remove(id) }

        let domain = DriveDomainDescriptor.makeAccountDomain(did: account.id, handle: account.handle)
        do {
            if enabled {
                // Ensure the account replica exists in on-demand mode before mounting in Finder.
                let replica = library.replica(for: account.id)
                if try await replica.snapshot() == nil {
                    let remote = try await library.finderDrive(for: account)
                    try await DriveCrossProcessLock.withLock(at: DriveCrossProcessLock.remoteLockURL(forAccountDID: account.id)) {
                        _ = try await replica.sync(with: remote, owner: account.id, enable: true, downloadAllBlocks: false, waitForLock: .seconds(10))
                    }
                    library.changed(account.id)
                }

                try await NSFileProviderManager.add(domain)
                if let manager = NSFileProviderManager(for: domain) {
                    try? await manager.signalEnumerator(for: .workingSet)
                }
                config = try await configStore.updateConfig { cfg in
                    cfg.enabledAccountDIDs.insert(account.id)
                    cfg.accountHandles[account.id] = account.handle
                }
                let pendingIDs = (try? await replica.pendingItemIDs()) ?? []
                let snap = try? await replica.snapshot()
                let transferItems = DriveFileProviderEngine.makeTransferItems(
                    from: snap?.catalog,
                    pendingIDs: pendingIDs,
                    state: .pending
                )
                try? configStore.saveStatus(DriveDomainSyncStatus(
                    domainID: id,
                    accountDID: account.id,
                    displayName: domain.displayName,
                    state: config.isPaused(accountDID: account.id) ? .paused : .upToDate,
                    lastCheckedAt: Date(),
                    lastSyncedAt: Date(),
                    pendingChangesCount: pendingIDs.count,
                    transferItems: transferItems
                ))
                if config.backgroundSyncEnabled {
                    registerBackgroundAgentIfNeeded()
                }
            } else {
                try await removeDomainIfPresent(rawID: id)
                config = try await configStore.updateConfig { cfg in
                    cfg.enabledAccountDIDs.remove(account.id)
                    cfg.pausedAccountDIDs.remove(account.id)
                }
            }
            DriveDistributedSignals.post(DriveDistributedSignals.configDidChange, domainID: id)
            await refresh()
        } catch {
            lastError = DriveBrowser.describe(error)
        }
    }

    func setBackgroundSyncEnabled(_ enabled: Bool) async {
        guard !isDisabled else { return }
        lastError = nil
        let service = SMAppService.agent(plistName: agentPlistName)
        do {
            if enabled {
                if service.status != .enabled {
                    try service.register()
                }
            } else {
                if service.status == .enabled || service.status == .requiresApproval {
                    try await service.unregister()
                }
            }
            config = try await configStore.updateConfig { cfg in
                cfg.backgroundSyncEnabled = enabled
            }
            DriveDistributedSignals.post(DriveDistributedSignals.configDidChange)
            await refresh()
        } catch {
            lastError = "Could not update background sync helper: \(error.localizedDescription)"
            await refresh()
        }
    }

    private func registerBackgroundAgentIfNeeded() {
        let service = SMAppService.agent(plistName: agentPlistName)
        guard service.status == .notRegistered || service.status == .notFound else { return }
        try? service.register()
        agentStatus = service.status
    }

    func openLoginItemsSettings() {
        guard !isDisabled else { return }
        SMAppService.openSystemSettingsLoginItems()
    }

    func openExtensionsSettings() {
        guard !isDisabled else { return }
        if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension"),
           NSWorkspace.shared.open(url) {
            return
        }
        SMAppService.openSystemSettingsLoginItems()
    }

    func setSyncPaused(_ paused: Bool) async {
        guard !isDisabled else { return }
        config.syncPaused = paused
        if !paused {
            config.pausedAccountDIDs.removeAll()
        }
        config = (try? await configStore.updateConfig { cfg in
            cfg.syncPaused = paused
            if !paused {
                cfg.pausedAccountDIDs.removeAll()
            }
        }) ?? config
        for did in config.enabledAccountDIDs {
            let id = DriveDomainDescriptor.domainRawID(forAccountDID: did)
            if var existing = statuses[id] {
                if paused {
                    existing.state = .paused
                } else if existing.state == .paused {
                    existing.state = existing.pendingChangesCount > 0 ? .pendingUpload : .upToDate
                }
                existing.updatedAt = Date()
                try? configStore.saveStatus(existing)
                statuses[id] = existing
            }
        }
        DriveDistributedSignals.post(DriveDistributedSignals.configDidChange)
        if !paused {
            DriveDistributedSignals.post(DriveDistributedSignals.syncRequested)
        }
        await refresh()
    }

    func setAccountSyncPaused(_ paused: Bool, did: String) async {
        guard !isDisabled else { return }
        let id = DriveDomainDescriptor.domainRawID(forAccountDID: did)
        let enabledDIDs = config.enabledAccountDIDs
        config = (try? await configStore.updateConfig { cfg in
            if paused {
                cfg.pausedAccountDIDs.insert(did)
            } else {
                if cfg.syncPaused {
                    cfg.syncPaused = false
                    for otherDID in enabledDIDs where otherDID != did {
                        cfg.pausedAccountDIDs.insert(otherDID)
                    }
                }
                cfg.pausedAccountDIDs.remove(did)
            }
        }) ?? config

        if var existing = statuses[id] {
            if paused {
                existing.state = .paused
            } else if existing.state == .paused {
                existing.state = existing.pendingChangesCount > 0 ? .pendingUpload : .upToDate
            }
            existing.updatedAt = Date()
            try? configStore.saveStatus(existing)
            statuses[id] = existing
        }

        DriveDistributedSignals.post(DriveDistributedSignals.configDidChange, domainID: id)
        if !paused && !config.syncPaused {
            DriveDistributedSignals.post(DriveDistributedSignals.syncRequested, domainID: id)
        }
        await refresh()
    }

    func unlockVault(for account: AccountStore.Account, recoveryCode: String) async throws {
        guard !isDisabled else { return }
        let id = DriveDomainDescriptor.domainRawID(forAccountDID: account.id)
        busyDomainIDs.insert(id)
        lastError = nil
        defer { busyDomainIDs.remove(id) }

        let trimmed = recoveryCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let space = try DriveSpaces(account: account).personal()
        try await space.unlock(with: trimmed)
        library.changed(account.id)
        await handleVaultUnlocked(did: account.id)
        await syncNow(account: account)
    }

    func setPollInterval(_ seconds: Int) async {
        guard !isDisabled else { return }
        let clamped = min(max(seconds, 15), 3600)
        config.pollIntervalSeconds = clamped
        persistConfig { $0.pollIntervalSeconds = clamped }
        DriveDistributedSignals.post(DriveDistributedSignals.configDidChange)
    }

    private func persistConfig(_ mutate: @escaping @Sendable (inout DriveFinderConfig) -> Void) {
        Task {
            if let updated = try? await configStore.updateConfig(mutate) {
                self.config = updated
            }
        }
    }

    func openInFinder(domainID: String) async {
        await revealItemInFinder(domainID: domainID, itemID: nil)
    }

    func revealItemInFinder(domainID: String, itemID: UUID?) async {
        guard !isDisabled else { return }
        lastError = nil
        do {
            let domains = try await NSFileProviderManager.domains()
            guard let domain = domains.first(where: { $0.identifier.rawValue == domainID }),
                  let manager = NSFileProviderManager(for: domain)
            else {
                lastError = "This drive is not currently mounted in Finder."
                return
            }
            if let itemID,
               let itemURL = try? await manager.getUserVisibleURL(for: NSFileProviderItemIdentifier(itemID.uuidString.lowercased())) {
                NSWorkspace.shared.activateFileViewerSelecting([itemURL])
                return
            }
            let url = try await manager.getUserVisibleURL(for: .rootContainer)
            NSWorkspace.shared.open(url)
        } catch {
            lastError = "Could not open Finder folder: \(error.localizedDescription)"
        }
    }

    func syncNow(account: AccountStore.Account?) async {
        guard !isDisabled else { return }
        let id = domainID(for: account?.id)
        DriveDistributedSignals.post(DriveDistributedSignals.syncRequested, domainID: id)
        if let account {
            busyDomainIDs.insert(id)
            defer { busyDomainIDs.remove(id) }
            let replica = library.replica(for: account.id)
            do {
                let remote = try await library.finderDrive(for: account)
                let stateStore = DriveDomainStateStore(domainID: id, root: configStore.root)
                let domain = DriveDomainDescriptor.makeAccountDomain(did: account.id, handle: account.handle)
                let engine = DriveFileProviderEngine(
                    domainID: id,
                    displayName: domain.displayName,
                    backend: .cloud(
                        accountDID: account.id,
                        replica: replica,
                        remoteProvider: { remote },
                        remoteLockURL: DriveCrossProcessLock.remoteLockURL(forAccountDID: account.id)
                    ),
                    stateStore: stateStore,
                    configStore: configStore,
                    onNotifyChange: { [weak self] changedID, _ in
                        Task { @MainActor [weak self] in
                            self?.notifyLocalChange(accountID: account.id)
                            DriveDistributedSignals.post(DriveDistributedSignals.driveDidChange, domainID: changedID)
                        }
                    }
                )
                let changed = try await engine.syncWithRemote(force: true)
                if changed { library.changed(account.id) }
            } catch {
                lastError = DriveBrowser.describe(error)
            }
        } else {
            notifyLocalChange(accountID: nil)
        }
        await refresh()
    }

    func syncAllNow(accounts: [AccountStore.Account]) async {
        guard !isDisabled else { return }
        DriveDistributedSignals.post(DriveDistributedSignals.syncRequested)
        for account in accounts where config.enabledAccountDIDs.contains(account.id) && !config.pausedAccountDIDs.contains(account.id) {
            await syncNow(account: account)
        }
    }

    func notifyLocalChange(accountID: String?) {
        guard !isDisabled else { return }
        let id = domainID(for: accountID)
        Task {
            if let domains = try? await NSFileProviderManager.domains(),
               let domain = domains.first(where: { $0.identifier.rawValue == id }),
               let manager = NSFileProviderManager(for: domain) {
                try? await manager.signalEnumerator(for: .workingSet)
            }
            DriveDistributedSignals.post(DriveDistributedSignals.driveDidChange, domainID: id)
        }
    }

    func handleAccountRemoved(did: String) async {
        guard !isDisabled else { return }
        let id = DriveDomainDescriptor.domainRawID(forAccountDID: did)
        try? await removeDomainIfPresent(rawID: id)
        configStore.removeStatus(for: id)
        config = (try? await configStore.updateConfig { cfg in
            cfg.enabledAccountDIDs.remove(did)
            cfg.pausedAccountDIDs.remove(did)
            cfg.accountHandles.removeValue(forKey: did)
        }) ?? config
        DriveDistributedSignals.post(DriveDistributedSignals.configDidChange, domainID: id)
        await refresh()
    }

    func handleAccountReconnected(did: String) async {
        guard !isDisabled else { return }
        let id = DriveDomainDescriptor.domainRawID(forAccountDID: did)
        if let domains = try? await NSFileProviderManager.domains(),
           let domain = domains.first(where: { $0.identifier.rawValue == id }),
           let manager = NSFileProviderManager(for: domain) {
            try? await manager.signalErrorResolved(NSFileProviderError(.notAuthenticated))
            try? await manager.signalEnumerator(for: .workingSet)
        }
        DriveDistributedSignals.post(DriveDistributedSignals.authResolved, domainID: id)
        await refresh()
    }

    func handleVaultUnlocked(did: String) async {
        await handleAccountReconnected(did: did)
    }

    func handleVaultLocked(did: String) async {
        let id = DriveDomainDescriptor.domainRawID(forAccountDID: did)
        let stateStore = DriveDomainStateStore(domainID: id, root: configStore.root)
        try? await stateStore.clear()

        let existing = configStore.loadStatus(for: id)
        let displayName = existing?.displayName ?? DriveDomainDescriptor.displayName(
            forAccountHandle: config.accountHandles[did] ?? "",
            did: did
        )
        let lockedStatus = DriveDomainSyncStatus(
            domainID: id,
            accountDID: did,
            displayName: displayName,
            state: .vaultLocked,
            lastCheckedAt: Date(),
            lastSyncedAt: existing?.lastSyncedAt,
            pendingChangesCount: 0,
            remoteRevision: existing?.remoteRevision,
            localGeneration: nil,
            lastError: DriveError.vaultLocked.localizedDescription,
            updatedAt: Date()
        )
        try? configStore.saveStatus(lockedStatus)
        statuses[id] = lockedStatus

        guard !isDisabled else { return }
        if let domains = try? await NSFileProviderManager.domains(),
           let domain = domains.first(where: { $0.identifier.rawValue == id }) {
            _ = try? await NSFileProviderManager.remove(domain, mode: .removeAll)
            if config.enabledAccountDIDs.contains(did) {
                try? await NSFileProviderManager.add(domain)
                if let manager = NSFileProviderManager(for: domain) {
                    try? await manager.signalEnumerator(for: .workingSet)
                }
            }
        }
        DriveDistributedSignals.post(DriveDistributedSignals.driveDidChange, domainID: id)
        await refresh()
    }

    private func removeDomainIfPresent(rawID: String) async throws {
        let domains = try await NSFileProviderManager.domains()
        guard let domain = domains.first(where: { $0.identifier.rawValue == rawID }) else { return }
        _ = try await NSFileProviderManager.remove(domain, mode: .preserveDownloadedUserData)
    }
}
