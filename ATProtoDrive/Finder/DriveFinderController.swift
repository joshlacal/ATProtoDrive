import AppKit
import FileProvider
import Foundation
import Observation
import Petrel
import ServiceManagement
import DriveCore

/// Snapshot of a File Provider domain registered with macOS.
struct DriveFinderDomainInfo: Equatable, Sendable {
    let rawID: String
    let displayName: String
    let userEnabled: Bool
}

/// Summary of an on-demand local cache eviction pass.
struct DriveEvictionResult: Equatable, Sendable {
    let evictedItemCount: Int
    let reclaimedBytes: Int64
    let skippedPendingCount: Int
    let skippedPinnedCount: Int

    init(
        evictedItemCount: Int,
        reclaimedBytes: Int64,
        skippedPendingCount: Int,
        skippedPinnedCount: Int = 0
    ) {
        self.evictedItemCount = evictedItemCount
        self.reclaimedBytes = reclaimedBytes
        self.skippedPendingCount = skippedPendingCount
        self.skippedPinnedCount = skippedPinnedCount
    }
}

/// High-level Menu Bar badge state reflecting both sync health and macOS approval gates.
enum DriveMenuBarBadgeState: Equatable, Sendable {
    case unmounted
    case upToDate
    case syncing
    case pendingUpload
    case paused
    case needsApproval
    case vaultLocked
    case authRequired
    case conflict
    case limited
    case offline
    case error

    var displayLabel: String {
        switch self {
        case .unmounted: "Not mounted"
        case .upToDate: "Up to date"
        case .syncing: "Syncing"
        case .pendingUpload: "Changes pending"
        case .paused: "Paused"
        case .needsApproval: "Approval needed"
        case .vaultLocked: "Unlock required"
        case .authRequired: "Sign in required"
        case .conflict: "Conflict"
        case .limited: "Waiting for server"
        case .offline: "Offline"
        case .error: "Sync error"
        }
    }

    var systemImage: String {
        switch self {
        case .unmounted: "icloud"
        case .upToDate: "checkmark.icloud"
        case .syncing: "arrow.triangle.2.circlepath.icloud"
        case .pendingUpload: "icloud.and.arrow.up"
        case .paused: "pause.circle"
        case .needsApproval: "exclamationmark.triangle"
        case .vaultLocked: "lock.icloud"
        case .authRequired: "person.crop.circle.badge.exclamationmark"
        case .conflict: "exclamationmark.icloud"
        case .limited: "hourglass"
        case .offline: "icloud.slash"
        case .error: "exclamationmark.triangle"
        }
    }
}

/// Main-app coordinator for Finder File Provider domains and the background sync agent.
/// All `NSFileProviderManager` and `SMAppService` calls are automatically skipped during
/// XCTest and fixture runs unless a custom `EnvironmentBridge` is supplied for unit testing.
@MainActor @Observable
final class DriveFinderController {
    nonisolated static let defaultMaxConcurrentSyncs = DriveBackgroundSyncRunner.defaultMaxConcurrentAccounts

    private enum SyncWorkItem: Sendable {
        case account(AccountStore.Account)
        case team(TeamDriveMetadata, AccountStore.Account)
    }

    struct EnvironmentBridge: Sendable {
        var listDomains: @Sendable () async throws -> [DriveFinderDomainInfo]
        var addDomain: @Sendable (NSFileProviderDomain) async throws -> Void
        var removeDomain: @Sendable (_ rawID: String, _ removeAll: Bool) async throws -> Void
        var signalWorkingSet: @Sendable (_ rawID: String, _ includeRoot: Bool) async -> Void
        var reimportItems: @Sendable (_ rawID: String) async throws -> Void
        var evictItem: @Sendable (_ rawID: String, _ itemID: UUID) async throws -> Void
        var userVisibleURL: @Sendable (_ rawID: String, _ itemID: UUID?) async throws -> URL?
        var signalErrorResolved: @Sendable (_ rawID: String, _ error: NSFileProviderError) async -> Void
        var agentStatus: @Sendable (_ plistName: String) -> SMAppService.Status
        var registerAgent: @Sendable (_ plistName: String) throws -> SMAppService.Status
        var unregisterAgent: @Sendable (_ plistName: String) async throws -> SMAppService.Status
        var canOpenURL: @Sendable (URL) -> Bool
        var openURL: @Sendable (URL) -> Bool
        var activateFinderSelecting: @Sendable ([URL]) -> Void
        var openLoginItemsSettings: @Sendable () -> Void

        /// File Provider URLs are security-scoped. The sandbox refuses to hand them to Finder
        /// until the app starts accessing them.
        private static func withSecurityScope<Result>(_ urls: [URL], _ body: () -> Result) -> Result {
            let scoped = urls.filter { $0.isFileURL && $0.startAccessingSecurityScopedResource() }
            defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
            return body()
        }

        static let live = EnvironmentBridge(
            listDomains: {
                let domains = try await NSFileProviderManager.domains()
                return domains.map {
                    DriveFinderDomainInfo(
                        rawID: $0.identifier.rawValue,
                        displayName: $0.displayName,
                        userEnabled: $0.userEnabled
                    )
                }
            },
            addDomain: { domain in
                try await NSFileProviderManager.add(domain)
            },
            removeDomain: { rawID, removeAll in
                let domains = try await NSFileProviderManager.domains()
                guard let domain = domains.first(where: { $0.identifier.rawValue == rawID }) else { return }
                let mode: NSFileProviderManager.DomainRemovalMode = removeAll ? .removeAll : .preserveDownloadedUserData
                _ = try await NSFileProviderManager.remove(domain, mode: mode)
            },
            signalWorkingSet: { rawID, includeRoot in
                guard let domains = try? await NSFileProviderManager.domains(),
                      let domain = domains.first(where: { $0.identifier.rawValue == rawID }),
                      let manager = NSFileProviderManager(for: domain)
                else { return }
                try? await manager.signalEnumerator(for: .workingSet)
                if includeRoot {
                    try? await manager.signalEnumerator(for: .rootContainer)
                }
            },
            reimportItems: { rawID in
                let domains = try await NSFileProviderManager.domains()
                guard let domain = domains.first(where: { $0.identifier.rawValue == rawID }),
                      let manager = NSFileProviderManager(for: domain)
                else { return }
                try await manager.reimportItems(below: .rootContainer)
            },
            evictItem: { rawID, itemID in
                let domains = try await NSFileProviderManager.domains()
                guard let domain = domains.first(where: { $0.identifier.rawValue == rawID }),
                      let manager = NSFileProviderManager(for: domain)
                else { return }
                try await manager.evictItem(identifier: NSFileProviderItemIdentifier(itemID.uuidString.lowercased()))
            },
            userVisibleURL: { rawID, itemID in
                let domains = try await NSFileProviderManager.domains()
                guard let domain = domains.first(where: { $0.identifier.rawValue == rawID }),
                      let manager = NSFileProviderManager(for: domain)
                else { return nil }
                let identifier = itemID.map { NSFileProviderItemIdentifier($0.uuidString.lowercased()) } ?? .rootContainer
                return try await manager.getUserVisibleURL(for: identifier)
            },
            signalErrorResolved: { rawID, error in
                guard let domains = try? await NSFileProviderManager.domains(),
                      let domain = domains.first(where: { $0.identifier.rawValue == rawID }),
                      let manager = NSFileProviderManager(for: domain)
                else { return }
                try? await manager.signalErrorResolved(error)
                try? await manager.signalEnumerator(for: .workingSet)
            },
            agentStatus: { plistName in
                SMAppService.agent(plistName: plistName).status
            },
            registerAgent: { plistName in
                let service = SMAppService.agent(plistName: plistName)
                try service.register()
                return service.status
            },
            unregisterAgent: { plistName in
                let service = SMAppService.agent(plistName: plistName)
                try await service.unregister()
                return service.status
            },
            canOpenURL: { url in
                NSWorkspace.shared.urlForApplication(toOpen: url) != nil
            },
            openURL: { url in
                withSecurityScope([url]) { NSWorkspace.shared.open(url) }
            },
            activateFinderSelecting: { urls in
                withSecurityScope(urls) { NSWorkspace.shared.activateFileViewerSelecting(urls) }
            },
            openLoginItemsSettings: {
                SMAppService.openSystemSettingsLoginItems()
            }
        )
    }

    let configStore: DriveSharedConfigStore
    let library: DriveLibrary
    let isDisabled: Bool
    private let lockRegistry: SpaceVaultLockRegistry

    private(set) var config: DriveFinderConfig
    private(set) var statuses: [String: DriveDomainSyncStatus] = [:]
    private(set) var registeredDomainIDs: Set<String> = []
    private(set) var userEnabledDomainIDs: Set<String> = []
    private(set) var domainRootURLs: [String: URL] = [:]
    private(set) var staleDomainIDs: Set<String> = []
    private(set) var agentStatus: SMAppService.Status = .notRegistered
    private(set) var busyDomainIDs: Set<String> = []
    private(set) var isPollingForApproval: Bool = false
    private(set) var lastError: String?

    @ObservationIgnored let signalLedger: DriveSignalLedger
    @ObservationIgnored private let bridge: EnvironmentBridge
    @ObservationIgnored private let maxConcurrentSyncs: Int
    @ObservationIgnored private let accountSyncOperation: (@Sendable (AccountStore.Account, String, DriveReplica) async throws -> Bool)?
    @ObservationIgnored private let teamSyncOperation: (@Sendable (TeamDriveMetadata, AccountStore.Account, String, DriveReplica) async throws -> Bool)?
    @ObservationIgnored private let refreshOperation: (@MainActor () async -> Void)?
    @ObservationIgnored private nonisolated(unsafe) var signalTokens: [DriveSignalObserverToken] = []
    @ObservationIgnored private nonisolated(unsafe) var driveChangeCoalescer: DriveSignalCoalescer<DriveSignalScope>?
    @ObservationIgnored private nonisolated(unsafe) var localNotificationTokens: [NSObjectProtocol] = []
    @ObservationIgnored nonisolated(unsafe) private var workspaceNotificationTokens: [NSObjectProtocol] = []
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
        signalLedger: DriveSignalLedger? = nil,
        isDisabled: Bool = false,
        lockRegistry: SpaceVaultLockRegistry = .shared,
        bridge: EnvironmentBridge = .live,
        maxConcurrentSyncs: Int = DriveFinderController.defaultMaxConcurrentSyncs,
        startObserversOnInit: Bool = true,
        accountSyncOperation: (@Sendable (AccountStore.Account, String, DriveReplica) async throws -> Bool)? = nil,
        teamSyncOperation: (@Sendable (TeamDriveMetadata, AccountStore.Account, String, DriveReplica) async throws -> Bool)? = nil,
        refreshOperation: (@MainActor () async -> Void)? = nil
    ) {
        self.library = library
        self.configStore = configStore
        self.signalLedger = signalLedger ?? DriveSignalLedger(root: configStore.root)
        self.isDisabled = isDisabled
        self.lockRegistry = lockRegistry
        self.bridge = bridge
        self.maxConcurrentSyncs = max(1, maxConcurrentSyncs)
        self.accountSyncOperation = accountSyncOperation
        self.teamSyncOperation = teamSyncOperation
        self.refreshOperation = refreshOperation
        self.config = isDisabled ? DriveFinderConfig() : configStore.loadConfig()
        if !isDisabled {
            self.statuses = configStore.loadAllStatuses()
            if startObserversOnInit {
                startObservers()
            }
        }
    }

    deinit {
        for token in signalTokens {
            token.invalidate()
        }
        if let coalescer = driveChangeCoalescer {
            Task { await coalescer.cancel() }
        }
        for token in localNotificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
        for token in workspaceNotificationTokens {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
    }

    private func startObservers() {
        let coalescer = DriveSignalCoalescer<DriveSignalScope>(delay: .milliseconds(150)) { [weak self] scopes in
            await self?.handleCoalescedDriveChanges(scopes)
        }
        driveChangeCoalescer = coalescer

        let token = signalLedger.observe(kinds: [.driveDidChange, .configDidChange, .authResolved]) { [weak self] entry in
            switch entry.kind {
            case .driveDidChange:
                Task {
                    await coalescer.submit(entry.scope)
                }
            case .configDidChange, .authResolved, .syncRequested:
                Task { @MainActor [weak self] in
                    await self?.refresh()
                }
            }
        }
        signalTokens.append(token)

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

        let activeToken = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.refresh()
            }
        }
        localNotificationTokens.append(activeToken)

        let wakeToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.refresh()
            }
        }
        workspaceNotificationTokens.append(wakeToken)
    }

    private func handleCoalescedDriveChanges(_ scopes: Set<DriveSignalScope>) async {
        var notifiedKeys = Set<String?>()
        for scope in scopes {
            switch scope {
            case .global:
                notifiedKeys.insert(nil)
            case .domain(let domainID):
                if domainID == DriveDomainDescriptor.localDomainRawID {
                    notifiedKeys.insert(nil)
                } else if let teamURI = teamSpaceURI(forDomainID: domainID) {
                    notifiedKeys.insert(TeamDriveMetadata.replicaKey(for: teamURI))
                } else if let did = accountDID(forDomainID: domainID) {
                    notifiedKeys.insert(did)
                } else {
                    notifiedKeys.insert(nil)
                }
            }
        }
        for key in notifiedKeys {
            library.changed(key)
        }
        await refresh()
    }

    private func accountDID(forDomainID domainID: String) -> String? {
        for did in config.enabledAccountDIDs {
            if DriveDomainDescriptor.domainRawID(forAccountDID: did) == domainID {
                return did
            }
        }
        return statuses[domainID]?.accountDID
    }

    private func teamSpaceURI(forDomainID domainID: String) -> String? {
        config.enabledTeamDrives.first {
            DriveDomainDescriptor.domainRawID(forTeamSpaceURI: $0.spaceURI) == domainID
        }?.spaceURI
    }

    func domainID(for accountID: String?) -> String {
        if let accountID {
            return DriveDomainDescriptor.domainRawID(forAccountDID: accountID)
        }
        return DriveDomainDescriptor.localDomainRawID
    }

    func domainID(forTeamSpaceURI spaceURI: String) -> String {
        DriveDomainDescriptor.domainRawID(forTeamSpaceURI: spaceURI)
    }

    func isMounted(for accountID: String?) -> Bool {
        let id = domainID(for: accountID)
        if registeredDomainIDs.contains(id) { return true }
        if let accountID { return config.enabledAccountDIDs.contains(accountID) }
        return config.localDriveEnabled
    }

    func isMounted(forTeamSpaceURI spaceURI: String) -> Bool {
        let id = domainID(forTeamSpaceURI: spaceURI)
        if registeredDomainIDs.contains(id) { return true }
        return config.enabledTeamDrives.contains { $0.spaceURI == spaceURI }
    }

    func isAccountMountedInFinder(_ accountID: String) -> Bool {
        isMounted(for: accountID)
    }

    func isTeamDriveMountedInFinder(_ spaceURI: String) -> Bool {
        isMounted(forTeamSpaceURI: spaceURI)
    }

    func isUserEnabled(for accountID: String?) -> Bool {
        let id = domainID(for: accountID)
        guard registeredDomainIDs.contains(id) else { return false }
        return userEnabledDomainIDs.contains(id)
    }

    func isUserEnabled(forTeamSpaceURI spaceURI: String) -> Bool {
        let id = domainID(forTeamSpaceURI: spaceURI)
        guard registeredDomainIDs.contains(id) else { return false }
        return userEnabledDomainIDs.contains(id)
    }

    var hasAnyMountedDrive: Bool {
        config.localDriveEnabled
            || !config.enabledAccountDIDs.isEmpty
            || !config.enabledTeamDrives.isEmpty
            || !registeredDomainIDs.isEmpty
    }

    var hasDisabledMountedDomains: Bool {
        registeredDomainIDs
            .subtracting(staleDomainIDs)
            .contains { !userEnabledDomainIDs.contains($0) }
    }

    var needsLoginItemsApproval: Bool {
        agentStatus == .requiresApproval
    }

    var needsApprovalAttention: Bool {
        hasDisabledMountedDomains || needsLoginItemsApproval
    }

    var needsHelperRegistration: Bool {
        config.backgroundSyncEnabled && (agentStatus == .notRegistered || agentStatus == .notFound)
    }

    nonisolated static func expectedEnabledDomainIDs(for config: DriveFinderConfig) -> Set<String> {
        var expected = Set<String>()
        if config.localDriveEnabled {
            expected.insert(DriveDomainDescriptor.localDomainRawID)
        }
        for did in config.enabledAccountDIDs {
            expected.insert(DriveDomainDescriptor.domainRawID(forAccountDID: did))
        }
        for team in config.enabledTeamDrives {
            expected.insert(DriveDomainDescriptor.domainRawID(forTeamSpaceURI: team.spaceURI))
        }
        return expected
    }

    nonisolated static func agentStatusSubtitle(for status: SMAppService.Status, backgroundSyncEnabled: Bool) -> String {
        guard backgroundSyncEnabled else { return "Background sync off" }
        switch status {
        case .enabled:
            return "Background sync active"
        case .requiresApproval:
            return "Background helper needs approval"
        case .notRegistered:
            return "Background helper not registered"
        case .notFound:
            return "Background helper unavailable"
        @unknown default:
            return "Background helper not registered"
        }
    }

    nonisolated static func deepLinkURL(
        action: String,
        path: String? = nil,
        domainID: String? = nil,
        accountDID: String? = nil,
        teamSpaceURI: String? = nil,
        itemID: UUID? = nil
    ) -> URL? {
        var components = URLComponents()
        components.scheme = "atprotodrive"
        components.host = action
        if let path, !path.isEmpty {
            components.path = path.hasPrefix("/") ? path : "/\(path)"
        }
        var items: [URLQueryItem] = []
        if let domainID, !domainID.isEmpty {
            items.append(URLQueryItem(name: "domain", value: domainID))
        }
        if let accountDID, !accountDID.isEmpty {
            items.append(URLQueryItem(name: "account", value: accountDID))
        }
        if let teamSpaceURI, !teamSpaceURI.isEmpty {
            items.append(URLQueryItem(name: "team", value: teamSpaceURI))
        }
        if let itemID {
            items.append(URLQueryItem(name: "item", value: itemID.uuidString.lowercased()))
        }
        if !items.isEmpty {
            components.queryItems = items
        }
        return components.url
    }

    /// Opens a deep-link URL only when an application is registered to handle its scheme,
    /// preventing macOS from presenting an "unregistered URL scheme" alert.
    @discardableResult
    func openAppDeepLink(_ url: URL) -> Bool {
        guard !isDisabled else { return false }
        guard bridge.canOpenURL(url) else { return false }
        return bridge.openURL(url)
    }

    func pollForApprovalWhilePending(
        maxIterations: Int = 45,
        interval: Duration = .seconds(2)
    ) async {
        guard !isDisabled, !isPollingForApproval else { return }
        isPollingForApproval = true
        defer { isPollingForApproval = false }
        var checks = 0
        while !Task.isCancelled && needsApprovalAttention && checks < maxIterations {
            do {
                try await Task.sleep(for: interval)
            } catch {
                break
            }
            guard !Task.isCancelled else { break }
            checks += 1
            await refresh()
        }
    }

    struct AggregateTransferEntry: Identifiable, Equatable, Sendable {
        var id: String { "\(domainID):\(item.id)" }
        let domainID: String
        let accountDID: String?
        let teamSpaceURI: String?
        let item: DriveDomainTransferItem

        init(domainID: String, accountDID: String?, teamSpaceURI: String? = nil, item: DriveDomainTransferItem) {
            self.domainID = domainID
            self.accountDID = accountDID
            self.teamSpaceURI = teamSpaceURI
            self.item = item
        }
    }

    func status(for accountID: String?) -> DriveDomainSyncStatus? {
        statuses[domainID(for: accountID)]
    }

    func status(forTeamSpaceURI spaceURI: String) -> DriveDomainSyncStatus? {
        statuses[domainID(forTeamSpaceURI: spaceURI)]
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
        for team in config.enabledTeamDrives.sorted(by: { $0.spaceURI < $1.spaceURI }) {
            let id = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: team.spaceURI)
            guard let status = statuses[id] else { continue }
            for item in status.transferItems {
                entries.append(AggregateTransferEntry(domainID: id, accountDID: team.accountDID, teamSpaceURI: team.spaceURI, item: item))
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
        let accountPending = config.enabledAccountDIDs.reduce(0) { sum, did in
            let id = DriveDomainDescriptor.domainRawID(forAccountDID: did)
            return sum + (statuses[id]?.pendingChangesCount ?? 0)
        }
        let teamPending = config.enabledTeamDrives.reduce(0) { sum, team in
            let id = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: team.spaceURI)
            return sum + (statuses[id]?.pendingChangesCount ?? 0)
        }
        return accountPending + teamPending
    }

    var totalRemainingBytes: Int64 {
        aggregateTransferItems
            .filter { $0.item.state != .synced }
            .reduce(Int64(0)) { $0 + $1.item.byteSize }
    }

    var mostRecentSyncDate: Date? {
        var dates: [Date] = []
        for did in config.enabledAccountDIDs {
            let id = DriveDomainDescriptor.domainRawID(forAccountDID: did)
            if let synced = statuses[id]?.lastSyncedAt {
                dates.append(synced)
            }
        }
        for team in config.enabledTeamDrives {
            let id = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: team.spaceURI)
            if let synced = statuses[id]?.lastSyncedAt {
                dates.append(synced)
            }
        }
        return dates.max()
    }

    var aggregateHealthState: DriveSyncHealthState {
        if config.syncPaused { return .paused }
        let enabledDIDs = config.enabledAccountDIDs
        let enabledTeams = config.enabledTeamDrives
        let allAccountsPaused = !enabledDIDs.isEmpty && enabledDIDs.allSatisfy { config.pausedAccountDIDs.contains($0) }
        let allTeamsPaused = enabledTeams.allSatisfy { config.pausedAccountDIDs.contains($0.accountDID) }
        if (!enabledDIDs.isEmpty || !enabledTeams.isEmpty) && (enabledDIDs.isEmpty || allAccountsPaused) && allTeamsPaused {
            return .paused
        }
        var activeStatuses = enabledDIDs
            .filter { !config.pausedAccountDIDs.contains($0) }
            .compactMap { statuses[DriveDomainDescriptor.domainRawID(forAccountDID: $0)] }
        activeStatuses += enabledTeams
            .filter { !config.pausedAccountDIDs.contains($0.accountDID) }
            .compactMap { statuses[DriveDomainDescriptor.domainRawID(forTeamSpaceURI: $0.spaceURI)] }
        if activeStatuses.contains(where: { $0.state == .conflict }) { return .conflict }
        if activeStatuses.contains(where: { $0.state == .vaultLocked }) { return .vaultLocked }
        if activeStatuses.contains(where: { $0.state == .authRequired }) { return .authRequired }
        if activeStatuses.contains(where: { $0.state == .error }) { return .error }
        if activeStatuses.contains(where: { $0.state == .limited }) { return .limited }
        let activeBusy = busyDomainIDs.contains { domainID in
            guard domainID != DriveDomainDescriptor.localDomainRawID else { return false }
            if let did = accountDID(forDomainID: domainID) {
                return !config.isPaused(accountDID: did)
            }
            if let teamURI = teamSpaceURI(forDomainID: domainID),
               let team = enabledTeams.first(where: { $0.spaceURI == teamURI }) {
                return !config.isPaused(accountDID: team.accountDID)
            }
            return true
        }
        if activeBusy || activeStatuses.contains(where: { $0.state == .syncing }) { return .syncing }
        if activeStatuses.contains(where: { $0.state == .pendingUpload }) { return .pendingUpload }
        if activeStatuses.contains(where: { $0.state == .offline }) { return .offline }
        return .upToDate
    }

    var menuBarBadgeState: DriveMenuBarBadgeState {
        guard hasAnyMountedDrive else { return .unmounted }
        let health = aggregateHealthState
        switch health {
        case .conflict: return .conflict
        case .vaultLocked: return .vaultLocked
        case .authRequired: return .authRequired
        case .error: return .error
        default: break
        }
        if needsApprovalAttention {
            return .needsApproval
        }
        switch health {
        case .limited: return .limited
        case .syncing: return .syncing
        case .pendingUpload: return .pendingUpload
        case .paused: return .paused
        case .offline: return .offline
        case .upToDate: return .upToDate
        case .conflict, .vaultLocked, .authRequired, .error: return .error
        }
    }

    var menuBarSystemImage: String {
        menuBarBadgeState.systemImage
    }

    func refresh() async {
        guard !isDisabled else { return }
        if let refreshOperation {
            await refreshOperation()
            return
        }
        config = configStore.loadConfig()
        statuses = configStore.loadAllStatuses()
        agentStatus = bridge.agentStatus(agentPlistName)
        do {
            let domains = try await bridge.listDomains()
            let registered = Set(domains.map(\.rawID))
            let enabled = Set(domains.filter(\.userEnabled).map(\.rawID))
            registeredDomainIDs = registered
            userEnabledDomainIDs = enabled
            staleDomainIDs = registered.subtracting(Self.expectedEnabledDomainIDs(for: config))

            let userVisibleURL = bridge.userVisibleURL
            let enabledDomains = domains.filter(\.userEnabled)
            let resolvedURLs = await withTaskGroup(of: (String, URL?).self, returning: [String: URL].self) { group in
                for domain in enabledDomains {
                    let rawID = domain.rawID
                    group.addTask {
                        let url = try? await userVisibleURL(rawID, nil)
                        return (rawID, url)
                    }
                }
                var urls: [String: URL] = [:]
                for await (rawID, url) in group {
                    if let url {
                        urls[rawID] = url
                    }
                }
                return urls
            }
            domainRootURLs = resolvedURLs
        } catch {
            lastError = error.localizedDescription
        }
    }

    func syncAccountsManifest(
        _ accounts: [AccountStore.Account],
        disconnectedAccounts: [AccountStore.DisconnectedAccount] = []
    ) async {
        guard !isDisabled else { return }
        var seen = Set<String>()
        var records: [DrivePersistedAccountRecord] = []
        records.reserveCapacity(accounts.count + disconnectedAccounts.count)
        for account in accounts where seen.insert(account.id).inserted {
            records.append(DrivePersistedAccountRecord(
                id: account.id,
                handle: account.handle,
                authMode: account.authMode == .cab ? "cab" : "publicOAuth"
            ))
        }
        for disconnected in disconnectedAccounts where seen.insert(disconnected.id).inserted {
            records.append(DrivePersistedAccountRecord(
                id: disconnected.id,
                handle: disconnected.handle,
                authMode: disconnected.authMode == .cab ? "cab" : "publicOAuth"
            ))
        }
        let persistedRecords = records
        try? await configStore.saveAccounts(persistedRecords)
        _ = try? await configStore.updateConfig { cfg in
            for record in persistedRecords where !record.handle.isEmpty {
                cfg.accountHandles[record.id] = record.handle
            }
        }
        config = configStore.loadConfig()
        markDisconnectedAccountsAuthRequired(disconnectedAccounts)
    }

    func markDisconnectedAccountsAuthRequired(_ disconnectedAccounts: [AccountStore.DisconnectedAccount]) {
        guard !disconnectedAccounts.isEmpty else { return }
        let now = Date()
        let authMessage = DriveSyncAuthError.authenticationRequired.localizedDescription

        for disconnected in disconnectedAccounts {
            if config.enabledAccountDIDs.contains(disconnected.id) {
                let id = DriveDomainDescriptor.domainRawID(forAccountDID: disconnected.id)
                let existing = configStore.loadStatus(for: id) ?? statuses[id]
                let handle = disconnected.handle.isEmpty
                    ? (config.accountHandles[disconnected.id] ?? "")
                    : disconnected.handle
                let displayName = existing?.displayName ?? DriveDomainDescriptor.displayName(
                    forAccountHandle: handle,
                    did: disconnected.id
                )
                let status = DriveDomainSyncStatus(
                    domainID: id,
                    accountDID: disconnected.id,
                    displayName: displayName,
                    state: .authRequired,
                    lastCheckedAt: now,
                    lastSyncedAt: existing?.lastSyncedAt,
                    pendingChangesCount: existing?.pendingChangesCount ?? 0,
                    remoteRevision: existing?.remoteRevision,
                    localGeneration: existing?.localGeneration,
                    lastError: authMessage,
                    resumesAt: nil,
                    updatedAt: now,
                    transferItems: existing?.transferItems ?? []
                )
                try? configStore.saveStatus(status)
                statuses[id] = status
            }

            for team in config.enabledTeamDrives where team.accountDID == disconnected.id {
                let teamDomainID = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: team.spaceURI)
                let existing = configStore.loadStatus(for: teamDomainID) ?? statuses[teamDomainID]
                let displayName = existing?.displayName ?? DriveDomainDescriptor.displayName(
                    forTeamDrive: team.displayName,
                    groupDID: team.groupDID
                )
                let status = DriveDomainSyncStatus(
                    domainID: teamDomainID,
                    accountDID: disconnected.id,
                    displayName: displayName,
                    state: .authRequired,
                    lastCheckedAt: now,
                    lastSyncedAt: existing?.lastSyncedAt,
                    pendingChangesCount: existing?.pendingChangesCount ?? 0,
                    remoteRevision: existing?.remoteRevision,
                    localGeneration: existing?.localGeneration,
                    lastError: authMessage,
                    resumesAt: nil,
                    updatedAt: now,
                    transferItems: existing?.transferItems ?? []
                )
                try? configStore.saveStatus(status)
                statuses[teamDomainID] = status
            }
        }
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
                try await bridge.addDomain(domain)
                await bridge.signalWorkingSet(id, false)
            } else {
                try await removeDomainIfPresent(rawID: id)
            }
            config = try await configStore.updateConfig { cfg in
                cfg.localDriveEnabled = enabled
            }
            signalLedger.record(.configDidChange, scope: .domain(id))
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

                try await bridge.addDomain(domain)
                await bridge.signalWorkingSet(id, false)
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
            signalLedger.record(.configDidChange, scope: .domain(id))
            await refresh()
        } catch {
            lastError = DriveBrowser.describe(error)
        }
    }

    func mountTeamDrive(drive: TeamDriveMetadata, accountDID: String, handle: String) async {
        guard !isDisabled else { return }
        let id = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: drive.spaceURI)
        busyDomainIDs.insert(id)
        lastError = nil
        defer { busyDomainIDs.remove(id) }

        let domain = DriveDomainDescriptor.makeTeamDomain(
            spaceURI: drive.spaceURI,
            groupDID: drive.groupDID,
            accountDID: accountDID,
            displayName: drive.displayTitle
        )
        let persisted = DrivePersistedTeamDriveRecord(
            spaceURI: drive.spaceURI,
            groupDID: drive.groupDID,
            accountDID: accountDID,
            displayName: drive.displayTitle
        )
        do {
            try await bridge.addDomain(domain)
            await bridge.signalWorkingSet(id, false)
            config = try await configStore.updateConfig { cfg in
                cfg.enabledTeamDrives.removeAll { $0.spaceURI == persisted.spaceURI }
                cfg.enabledTeamDrives.append(persisted)
                cfg.accountHandles[accountDID] = handle
            }
            try? configStore.saveStatus(DriveDomainSyncStatus(
                domainID: id,
                accountDID: accountDID,
                displayName: domain.displayName,
                state: config.isPaused(accountDID: accountDID) ? .paused : .upToDate,
                lastCheckedAt: Date(),
                lastSyncedAt: Date(),
                pendingChangesCount: 0
            ))
            if config.backgroundSyncEnabled {
                registerBackgroundAgentIfNeeded()
            }
            signalLedger.record(.configDidChange, scope: .domain(id))
            await refresh()
        } catch {
            lastError = DriveBrowser.describe(error)
        }
    }

    func setTeamDriveFinderEnabled(_ enabled: Bool, drive: TeamDriveMetadata, account: AccountStore.Account) async {
        guard !isDisabled else { return }
        let id = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: drive.spaceURI)
        busyDomainIDs.insert(id)
        lastError = nil
        defer { busyDomainIDs.remove(id) }

        let domain = DriveDomainDescriptor.makeTeamDomain(
            spaceURI: drive.spaceURI,
            groupDID: drive.groupDID,
            accountDID: account.id,
            displayName: drive.displayTitle
        )
        let persisted = DrivePersistedTeamDriveRecord(
            spaceURI: drive.spaceURI,
            groupDID: drive.groupDID,
            accountDID: account.id,
            displayName: drive.displayTitle
        )
        do {
            if enabled {
                let replica = library.replica(forTeamSpaceURI: drive.spaceURI)
                if try await replica.snapshot() == nil {
                    let remote = try library.teamDrive(for: drive, account: account)
                    try await DriveCrossProcessLock.withLock(at: DriveCrossProcessLock.remoteLockURL(forTeamSpaceURI: drive.spaceURI)) {
                        _ = try await replica.sync(
                            with: remote,
                            owner: replica.ownerKey,
                            enable: true,
                            downloadAllBlocks: false,
                            waitForLock: .seconds(10)
                        )
                    }
                    library.changed(replica.ownerKey)
                }

                try await bridge.addDomain(domain)
                await bridge.signalWorkingSet(id, false)
                config = try await configStore.updateConfig { cfg in
                    cfg.enabledTeamDrives.removeAll { $0.spaceURI == persisted.spaceURI }
                    cfg.enabledTeamDrives.append(persisted)
                    cfg.accountHandles[account.id] = account.handle
                }
                try? configStore.saveStatus(DriveDomainSyncStatus(
                    domainID: id,
                    accountDID: account.id,
                    displayName: domain.displayName,
                    state: config.isPaused(accountDID: account.id) ? .paused : .upToDate,
                    lastCheckedAt: Date(),
                    lastSyncedAt: Date(),
                    pendingChangesCount: (try? await replica.pendingItemIDs().count) ?? 0
                ))
                if config.backgroundSyncEnabled {
                    registerBackgroundAgentIfNeeded()
                }
            } else {
                try await removeDomainIfPresent(rawID: id)
                config = try await configStore.updateConfig { cfg in
                    cfg.enabledTeamDrives.removeAll { $0.spaceURI == drive.spaceURI }
                }
            }
            signalLedger.record(.configDidChange, scope: .domain(id))
            await refresh()
        } catch {
            lastError = DriveBrowser.describe(error)
        }
    }

    func setTeamDriveFinderEnabled(
        _ enabled: Bool,
        teamRecord: DrivePersistedTeamDriveRecord,
        account: AccountStore.Account?
    ) async {
        guard !isDisabled else { return }
        if enabled {
            guard let account else {
                lastError = "Reconnect \(config.accountHandles[teamRecord.accountDID] ?? teamRecord.accountDID) to mount \(teamRecord.displayName)."
                return
            }
            let meta = TeamDriveMetadata(
                spaceURI: teamRecord.spaceURI,
                groupDID: teamRecord.groupDID,
                groupHandle: nil,
                groupDisplayName: teamRecord.displayName,
                driveName: teamRecord.displayName,
                roleGrants: [],
                publicRead: false,
                unlisted: true
            )
            await setTeamDriveFinderEnabled(true, drive: meta, account: account)
            return
        }

        let id = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: teamRecord.spaceURI)
        busyDomainIDs.insert(id)
        lastError = nil
        defer { busyDomainIDs.remove(id) }

        do {
            try await removeDomainIfPresent(rawID: id)
            config = try await configStore.updateConfig { cfg in
                cfg.enabledTeamDrives.removeAll { $0.spaceURI == teamRecord.spaceURI }
            }
            signalLedger.record(.configDidChange, scope: .domain(id))
            await refresh()
        } catch {
            lastError = DriveBrowser.describe(error)
        }
    }

    /// Unmounts a personal Finder domain before removing its shared local replica.
    /// Throws on failure so callers abort trashing without losing local state.
    func unmountAccountForOfflineRemoval(account: AccountStore.Account) async throws {
        guard !isDisabled else { return }
        let id = DriveDomainDescriptor.domainRawID(forAccountDID: account.id)
        busyDomainIDs.insert(id)
        lastError = nil
        defer { busyDomainIDs.remove(id) }

        do {
            try await removeDomainIfPresent(rawID: id)
            config = try await configStore.updateConfig { cfg in
                cfg.enabledAccountDIDs.remove(account.id)
                cfg.pausedAccountDIDs.remove(account.id)
            }
            signalLedger.record(.configDidChange, scope: .domain(id))
            await refresh()
        } catch {
            lastError = DriveBrowser.describe(error)
            throw error
        }
    }

    /// Unmounts a Team Drive Finder domain before removing its shared local replica.
    /// Throws on failure so callers abort trashing without losing local state.
    func unmountTeamDriveForOfflineRemoval(drive: TeamDriveMetadata) async throws {
        guard !isDisabled else { return }
        let id = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: drive.spaceURI)
        busyDomainIDs.insert(id)
        lastError = nil
        defer { busyDomainIDs.remove(id) }

        do {
            try await removeDomainIfPresent(rawID: id)
            config = try await configStore.updateConfig { cfg in
                cfg.enabledTeamDrives.removeAll { $0.spaceURI == drive.spaceURI }
            }
            signalLedger.record(.configDidChange, scope: .domain(id))
            await refresh()
        } catch {
            lastError = DriveBrowser.describe(error)
            throw error
        }
    }

    func setBackgroundSyncEnabled(_ enabled: Bool) async {
        guard !isDisabled else { return }
        lastError = nil
        let currentStatus = bridge.agentStatus(agentPlistName)
        do {
            if enabled {
                if currentStatus != .enabled {
                    agentStatus = try bridge.registerAgent(agentPlistName)
                }
            } else {
                if currentStatus == .enabled || currentStatus == .requiresApproval {
                    agentStatus = try await bridge.unregisterAgent(agentPlistName)
                }
            }
            config = try await configStore.updateConfig { cfg in
                cfg.backgroundSyncEnabled = enabled
            }
            signalLedger.record(.configDidChange, scope: .global)
            await refresh()
        } catch {
            lastError = "Could not update background sync helper: \(error.localizedDescription)"
            await refresh()
        }
    }

    @discardableResult
    func registerBackgroundAgent() -> Bool {
        guard !isDisabled else { return false }
        do {
            agentStatus = try bridge.registerAgent(agentPlistName)
            if agentStatus == .enabled || agentStatus == .requiresApproval {
                lastError = nil
            }
            return true
        } catch {
            agentStatus = bridge.agentStatus(agentPlistName)
            lastError = "Could not register background helper: \(error.localizedDescription)"
            return false
        }
    }

    func retryRegisterBackgroundAgent() async {
        guard !isDisabled else { return }
        lastError = nil
        let succeeded = registerBackgroundAgent()
        let registrationError = lastError
        await refresh()
        if !succeeded, lastError == nil {
            lastError = registrationError
        }
    }

    private func registerBackgroundAgentIfNeeded() {
        let status = bridge.agentStatus(agentPlistName)
        guard status == .notRegistered || status == .notFound else { return }
        _ = registerBackgroundAgent()
    }

    func openLoginItemsSettings() {
        guard !isDisabled else { return }
        bridge.openLoginItemsSettings()
    }

    func openExtensionsSettings() {
        guard !isDisabled else { return }
        if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension"),
           bridge.openURL(url) {
            return
        }
        bridge.openLoginItemsSettings()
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
            updateCachedPauseStatus(forDomainID: id, paused: paused)
        }
        for team in config.enabledTeamDrives {
            let id = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: team.spaceURI)
            updateCachedPauseStatus(forDomainID: id, paused: paused)
        }
        signalLedger.record(.configDidChange, scope: .global)
        if !paused {
            signalLedger.record(.syncRequested, scope: .global)
        }
        await refresh()
    }

    func setAccountSyncPaused(_ paused: Bool, did: String) async {
        guard !isDisabled else { return }
        let id = DriveDomainDescriptor.domainRawID(forAccountDID: did)
        let allAccountDIDs = config.enabledAccountDIDs.union(config.enabledTeamDrives.map(\.accountDID))
        config = (try? await configStore.updateConfig { cfg in
            if paused {
                cfg.pausedAccountDIDs.insert(did)
            } else {
                if cfg.syncPaused {
                    cfg.syncPaused = false
                    for otherDID in allAccountDIDs where otherDID != did {
                        cfg.pausedAccountDIDs.insert(otherDID)
                    }
                }
                cfg.pausedAccountDIDs.remove(did)
            }
        }) ?? config

        updateCachedPauseStatus(forDomainID: id, paused: paused)
        for team in config.enabledTeamDrives where team.accountDID == did {
            let teamID = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: team.spaceURI)
            updateCachedPauseStatus(forDomainID: teamID, paused: paused)
        }

        signalLedger.record(.configDidChange, scope: .domain(id))
        if !paused && !config.syncPaused {
            signalLedger.record(.syncRequested, scope: .domain(id))
            for team in config.enabledTeamDrives where team.accountDID == did {
                let teamID = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: team.spaceURI)
                signalLedger.record(.syncRequested, scope: .domain(teamID))
            }
        }
        await refresh()
    }

    private func updateCachedPauseStatus(forDomainID id: String, paused: Bool) {
        guard var existing = statuses[id] else { return }
        if paused {
            existing.state = .paused
        } else if existing.state == .paused {
            existing.state = existing.pendingChangesCount > 0 ? .pendingUpload : .upToDate
        }
        existing.updatedAt = Date()
        try? configStore.saveStatus(existing)
        statuses[id] = existing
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

    func unlockTeamVault(
        teamRecord: DrivePersistedTeamDriveRecord,
        account: AccountStore.Account,
        recoveryCode: String
    ) async throws {
        guard !isDisabled else { return }
        let id = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: teamRecord.spaceURI)
        busyDomainIDs.insert(id)
        lastError = nil
        defer { busyDomainIDs.remove(id) }

        let trimmed = recoveryCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let replica = library.replica(forTeamSpaceURI: teamRecord.spaceURI)
        let ref = try SpaceRef(uriString: teamRecord.spaceURI)
        let calls = DriveV3ClientCalls(client: account.client, did: account.id)
        let storage = try TeamDriveStorage(space: ref, groupDID: teamRecord.groupDID, calls: calls, replica: replica)
        try await storage.unlock(with: trimmed)
        library.changed(replica.ownerKey)
        await handleVaultUnlocked(teamSpaceURI: teamRecord.spaceURI)
        await syncNow(teamRecord: teamRecord, account: account)
    }

    func setPollInterval(_ seconds: Int) async {
        guard !isDisabled else { return }
        let clamped = min(max(seconds, 15), 3600)
        config.pollIntervalSeconds = clamped
        persistConfig { $0.pollIntervalSeconds = clamped }
        signalLedger.record(.configDidChange, scope: .global)
    }

    private func persistConfig(_ mutate: @escaping @Sendable (inout DriveFinderConfig) -> Void) {
        Task {
            if let updated = try? await configStore.updateConfig(mutate) {
                self.config = updated
            }
        }
    }

    func userVisibleURL(domainID: String, itemID: UUID? = nil) async -> URL? {
        guard !isDisabled else { return nil }
        if itemID == nil, let cached = domainRootURLs[domainID] {
            return cached
        }
        return try? await bridge.userVisibleURL(domainID, itemID)
    }

    func userVisibleURL(accountID: String?, itemID: UUID? = nil) async -> URL? {
        await userVisibleURL(domainID: domainID(for: accountID), itemID: itemID)
    }

    func userVisibleURL(teamSpaceURI: String, itemID: UUID? = nil) async -> URL? {
        await userVisibleURL(domainID: domainID(forTeamSpaceURI: teamSpaceURI), itemID: itemID)
    }

    @discardableResult
    func revealItemInFinderIfMounted(domainID: String, itemID: UUID?) async -> Bool {
        guard !isDisabled else { return false }
        lastError = nil
        do {
            if let itemID, let itemURL = try? await bridge.userVisibleURL(domainID, itemID) {
                bridge.activateFinderSelecting([itemURL])
                return true
            }
            guard let rootURL = try await bridge.userVisibleURL(domainID, nil) else {
                return false
            }
            return bridge.openURL(rootURL)
        } catch {
            return false
        }
    }

    func openInFinder(domainID: String) async {
        await revealItemInFinder(domainID: domainID, itemID: nil)
    }

    func revealItemInFinder(domainID: String, itemID: UUID?) async {
        guard !isDisabled else { return }
        lastError = nil
        do {
            if let itemID,
               let itemURL = try? await bridge.userVisibleURL(domainID, itemID) {
                bridge.activateFinderSelecting([itemURL])
                return
            }
            guard let url = try await bridge.userVisibleURL(domainID, nil) else {
                lastError = "This drive is not currently mounted in Finder."
                return
            }
            if !bridge.openURL(url) {
                lastError = "Could not open this drive in Finder."
            }
        } catch {
            lastError = "Could not open Finder folder: \(error.localizedDescription)"
        }
    }

    /// Forces Finder to re-scan materialized metadata and re-enumerate working set & root container.
    func reindexDomain(domainID: String) async {
        guard !isDisabled else { return }
        busyDomainIDs.insert(domainID)
        lastError = nil
        defer { busyDomainIDs.remove(domainID) }

        do {
            try await bridge.reimportItems(domainID)
        } catch {
            // Fall through to signaling even if reimport is unavailable for a domain state.
            lastError = "Re-index signal sent (\(error.localizedDescription))"
        }
        await bridge.signalWorkingSet(domainID, true)
        signalLedger.record(.driveDidChange, scope: .domain(domainID))
        await refresh()
    }

    /// Evicts locally downloaded cloud copies for synced items while preserving any unsynced local edits.
    func evictDownloadedCopies(accountID: String) async -> DriveEvictionResult {
        guard !isDisabled else {
            return DriveEvictionResult(evictedItemCount: 0, reclaimedBytes: 0, skippedPendingCount: 0)
        }
        let id = domainID(for: accountID)
        let replica = library.replica(for: accountID)
        return await evictDownloadedCopies(domainID: id, replica: replica)
    }

    /// Evicts locally downloaded cloud copies for synced Team Drive items while preserving unsynced edits.
    func evictDownloadedCopies(teamSpaceURI: String) async -> DriveEvictionResult {
        guard !isDisabled else {
            return DriveEvictionResult(evictedItemCount: 0, reclaimedBytes: 0, skippedPendingCount: 0)
        }
        let id = domainID(forTeamSpaceURI: teamSpaceURI)
        let replica = library.replica(forTeamSpaceURI: teamSpaceURI)
        return await evictDownloadedCopies(domainID: id, replica: replica)
    }

    /// Evicts specific materialized items from Finder when the domain is user-enabled.
    func evictItemsInFinder(domainID: String, itemIDs: Set<UUID>) async {
        guard !isDisabled, !itemIDs.isEmpty, userEnabledDomainIDs.contains(domainID) else { return }
        for itemID in itemIDs {
            try? await bridge.evictItem(domainID, itemID)
        }
    }

    private func evictDownloadedCopies(domainID: String, replica: DriveReplica) async -> DriveEvictionResult {
        busyDomainIDs.insert(domainID)
        lastError = nil
        defer { busyDomainIDs.remove(domainID) }

        guard let readState = try? await replica.readState(),
              (try? await replica.copiesCurrentDrive()) == false
        else {
            return DriveEvictionResult(evictedItemCount: 0, reclaimedBytes: 0, skippedPendingCount: 0, skippedPinnedCount: 0)
        }
        let catalog = readState.snapshot.catalog
        let pendingIDs = readState.pendingItemIDs
        let hierarchy = DriveCatalogHierarchy(catalog: catalog)
        let stateStore = DriveDomainStateStore(domainID: domainID, root: configStore.root)
        let pinnedIDs = (try? await stateStore.prunePinned(against: catalog)) ?? []
        var evictableItems: [DriveItem] = []
        var skippedPending = 0
        var skippedPinned = 0

        for item in hierarchy.activeFiles {
            if pendingIDs.contains(item.id) {
                skippedPending += 1
                continue
            }
            if DriveDomainStateStore.isPinned(item: item, pinnedIDs: pinnedIDs, in: catalog) {
                skippedPinned += 1
                continue
            }
            evictableItems.append(item)
        }

        var bridgeEvictedIDs = Set<UUID>()
        if userEnabledDomainIDs.contains(domainID) {
            for item in evictableItems {
                if Task.isCancelled { break }
                if (try? await bridge.evictItem(domainID, item.id)) != nil {
                    bridgeEvictedIDs.insert(item.id)
                }
            }
        }

        var reclaimedBytes: Int64 = 0
        var replicaEvictedIDs = Set<UUID>()
        if !evictableItems.isEmpty, !Task.isCancelled {
            do {
                let result = try await replica.evictItemsDetailed(evictableItems, in: catalog)
                reclaimedBytes = result.reclaimedBytes
                replicaEvictedIDs = result.evictedItemIDs
            } catch DriveError.pendingChanges {
                if let latestState = try? await replica.readState() {
                    let latestPending = latestState.pendingItemIDs
                    let retryItems = evictableItems.filter { !latestPending.contains($0.id) }
                    skippedPending += evictableItems.count - retryItems.count
                    if let result = try? await replica.evictItemsDetailed(retryItems, in: latestState.snapshot.catalog) {
                        reclaimedBytes = result.reclaimedBytes
                        replicaEvictedIDs = result.evictedItemIDs
                    }
                }
            } catch {
                // Keep any bridge evictions already recorded.
            }
        }

        let evictedCount = reclaimedBytes > 0
            ? bridgeEvictedIDs.union(replicaEvictedIDs).count
            : bridgeEvictedIDs.count

        if evictedCount > 0 {
            await bridge.signalWorkingSet(domainID, false)
            signalLedger.record(.driveDidChange, scope: .domain(domainID))
            await refresh()
        }
        return DriveEvictionResult(
            evictedItemCount: evictedCount,
            reclaimedBytes: reclaimedBytes,
            skippedPendingCount: skippedPending,
            skippedPinnedCount: skippedPinned
        )
    }

    /// Computes on-disk cached bytes for a personal cloud replica without blocking the main actor.
    func cachedFootprintBytes(forAccountID accountID: String) async -> Int64 {
        let root = await library.replica(for: accountID).localDisk().root
        return await Self.directoryAllocatedBytes(at: root.appending(path: "Objects", directoryHint: .isDirectory))
    }

    /// Computes on-disk cached bytes for a Team Drive replica without blocking the main actor.
    func cachedFootprintBytes(forTeamSpaceURI spaceURI: String) async -> Int64 {
        let root = await library.replica(forTeamSpaceURI: spaceURI).localDisk().root
        return await Self.directoryAllocatedBytes(at: root.appending(path: "Objects", directoryHint: .isDirectory))
    }

    nonisolated private static func directoryAllocatedBytes(at directory: URL) async -> Int64 {
        await Task.detached(priority: .utility) {
            Self.syncDirectoryAllocatedBytes(at: directory)
        }.value
    }

    nonisolated private static func syncDirectoryAllocatedBytes(at directory: URL) -> Int64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path),
              let enumerator = fm.enumerator(
                  at: directory,
                  includingPropertiesForKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey],
                  options: [.skipsHiddenFiles]
              )
        else {
            return Int64(0)
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]),
                  values.isRegularFile == true
            else { continue }
            total += Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
        }
        return total
    }

    /// Removes orphaned File Provider domains registered in macOS that are no longer enabled in configuration.
    @discardableResult
    func cleanupStaleDomains() async -> Int {
        guard !isDisabled else { return 0 }
        lastError = nil
        let targets = staleDomainIDs.sorted()
        guard !targets.isEmpty else { return 0 }
        var removed = 0
        for rawID in targets {
            do {
                try await bridge.removeDomain(rawID, false)
                configStore.removeStatus(for: rawID)
                removed += 1
            } catch {
                lastError = "Could not remove stale Finder domain: \(error.localizedDescription)"
            }
        }
        if removed > 0 {
            signalLedger.record(.configDidChange, scope: .global)
        }
        await refresh()
        return removed
    }

    func syncNow(account: AccountStore.Account?) async {
        guard !isDisabled else { return }
        await performSync(account: account)
        await refresh()
    }

    func syncNow(teamRecord: DrivePersistedTeamDriveRecord, account: AccountStore.Account) async {
        let meta = TeamDriveMetadata(
            spaceURI: teamRecord.spaceURI,
            groupDID: teamRecord.groupDID,
            groupHandle: nil,
            groupDisplayName: teamRecord.displayName,
            driveName: teamRecord.displayName,
            roleGrants: [],
            publicRead: false,
            unlisted: true
        )
        await syncNow(teamDrive: meta, account: account)
    }

    func syncNow(teamDrive: TeamDriveMetadata, account: AccountStore.Account) async {
        guard !isDisabled else { return }
        await performSync(teamDrive: teamDrive, account: account)
        await refresh()
    }

    private func performSync(account: AccountStore.Account?) async {
        let id = domainID(for: account?.id)
        let ledger = signalLedger
        ledger.record(.syncRequested, scope: .domain(id))
        if let account {
            busyDomainIDs.insert(id)
            defer { busyDomainIDs.remove(id) }
            let replica = library.replica(for: account.id)
            do {
                let changed: Bool
                if let accountSyncOperation {
                    changed = try await accountSyncOperation(account, id, replica)
                } else {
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
                                ledger.record(.driveDidChange, scope: .domain(changedID))
                            }
                        }
                    )
                    changed = try await engine.syncWithRemote(force: true)
                }
                if changed { library.changed(account.id) }
            } catch {
                lastError = DriveBrowser.describe(error)
            }
        } else {
            notifyLocalChange(accountID: nil)
        }
    }

    private func performSync(teamDrive: TeamDriveMetadata, account: AccountStore.Account) async {
        let id = domainID(forTeamSpaceURI: teamDrive.spaceURI)
        let ledger = signalLedger
        ledger.record(.syncRequested, scope: .domain(id))
        busyDomainIDs.insert(id)
        defer { busyDomainIDs.remove(id) }
        let replica = library.replica(forTeamSpaceURI: teamDrive.spaceURI)
        do {
            let changed: Bool
            if let teamSyncOperation {
                changed = try await teamSyncOperation(teamDrive, account, id, replica)
            } else {
                let remote = try library.teamDrive(for: teamDrive, account: account)
                let stateStore = DriveDomainStateStore(domainID: id, root: configStore.root)
                let domain = DriveDomainDescriptor.makeTeamDomain(
                    spaceURI: teamDrive.spaceURI,
                    groupDID: teamDrive.groupDID,
                    accountDID: account.id,
                    displayName: teamDrive.displayTitle
                )
                let engine = DriveFileProviderEngine(
                    domainID: id,
                    displayName: domain.displayName,
                    backend: .cloud(
                        accountDID: account.id,
                        replica: replica,
                        remoteProvider: { remote },
                        remoteLockURL: DriveCrossProcessLock.remoteLockURL(forTeamSpaceURI: teamDrive.spaceURI)
                    ),
                    stateStore: stateStore,
                    configStore: configStore,
                    onNotifyChange: { [weak self] changedID, _ in
                        Task { @MainActor [weak self] in
                            self?.notifyLocalChange(teamSpaceURI: teamDrive.spaceURI)
                            ledger.record(.driveDidChange, scope: .domain(changedID))
                        }
                    }
                )
                changed = try await engine.syncWithRemote(force: true)
            }
            if changed { library.changed(replica.ownerKey) }
        } catch {
            lastError = DriveBrowser.describe(error)
        }
    }

    private func performSync(_ item: SyncWorkItem) async {
        switch item {
        case .account(let account):
            await performSync(account: account)
        case .team(let teamDrive, let account):
            await performSync(teamDrive: teamDrive, account: account)
        }
    }

    func syncAllNow(accounts: [AccountStore.Account]) async {
        guard !isDisabled else { return }
        signalLedger.record(.syncRequested, scope: .global)

        var workItems: [SyncWorkItem] = []
        for account in accounts where config.enabledAccountDIDs.contains(account.id) && !config.pausedAccountDIDs.contains(account.id) {
            workItems.append(.account(account))
        }
        let accountByID = Dictionary(accounts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for record in config.enabledTeamDrives where !config.pausedAccountDIDs.contains(record.accountDID) {
            guard let account = accountByID[record.accountDID] else { continue }
            let meta = TeamDriveMetadata(
                spaceURI: record.spaceURI,
                groupDID: record.groupDID,
                groupHandle: nil,
                groupDisplayName: record.displayName,
                driveName: record.displayName,
                roleGrants: [],
                publicRead: false,
                unlisted: true
            )
            workItems.append(.team(meta, account))
        }

        guard !workItems.isEmpty else {
            return
        }

        let pendingItems = workItems
        let limit = max(1, maxConcurrentSyncs)
        await withTaskGroup(of: Void.self) { group in
            var nextIndex = 0
            let initialCount = min(limit, pendingItems.count)
            while nextIndex < initialCount, !Task.isCancelled {
                let item = pendingItems[nextIndex]
                nextIndex += 1
                group.addTask {
                    await self.performSync(item)
                }
            }

            while await group.next() != nil {
                guard nextIndex < pendingItems.count, !Task.isCancelled else { continue }
                let item = pendingItems[nextIndex]
                nextIndex += 1
                group.addTask {
                    await self.performSync(item)
                }
            }
        }

        await refresh()
    }

    func notifyLocalChange(accountID: String?) {
        guard !isDisabled else { return }
        let id = domainID(for: accountID)
        let ledger = signalLedger
        let bridge = self.bridge
        Task {
            await bridge.signalWorkingSet(id, false)
            ledger.record(.driveDidChange, scope: .domain(id))
        }
    }

    func notifyLocalChange(teamSpaceURI spaceURI: String) {
        guard !isDisabled else { return }
        let id = domainID(forTeamSpaceURI: spaceURI)
        let ledger = signalLedger
        let bridge = self.bridge
        Task {
            await bridge.signalWorkingSet(id, false)
            ledger.record(.driveDidChange, scope: .domain(id))
        }
    }

    func handleAccountRemoved(did: String) async {
        let persistedConfig = configStore.loadConfig()
        var seenTeamURIs = Set<String>()
        var orphanedTeamDrives: [DrivePersistedTeamDriveRecord] = []
        for team in config.enabledTeamDrives + persistedConfig.enabledTeamDrives where team.accountDID == did {
            if seenTeamURIs.insert(team.spaceURI).inserted {
                orphanedTeamDrives.append(team)
            }
        }
        let remainingTeamSpaceURIs = Set(
            (config.enabledTeamDrives + persistedConfig.enabledTeamDrives)
                .filter { $0.accountDID != did }
                .map(\.spaceURI)
        )
        for team in orphanedTeamDrives where !remainingTeamSpaceURIs.contains(team.spaceURI) {
            lockRegistry.lockSpace(team.spaceURI, invalidateDescriptors: true)
        }
        guard !isDisabled else { return }
        let id = DriveDomainDescriptor.domainRawID(forAccountDID: did)
        try? await removeDomainIfPresent(rawID: id)
        configStore.removeStatus(for: id)
        for team in orphanedTeamDrives {
            let teamDomainID = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: team.spaceURI)
            try? await removeDomainIfPresent(rawID: teamDomainID)
            configStore.removeStatus(for: teamDomainID)
        }
        config = (try? await configStore.updateConfig { cfg in
            cfg.enabledAccountDIDs.remove(did)
            cfg.pausedAccountDIDs.remove(did)
            cfg.accountHandles.removeValue(forKey: did)
            cfg.enabledTeamDrives.removeAll { $0.accountDID == did }
        }) ?? config
        signalLedger.record(.configDidChange, scope: .domain(id))
        await refresh()
    }

    func handleAccountReconnected(did: String) async {
        guard !isDisabled else { return }
        let id = DriveDomainDescriptor.domainRawID(forAccountDID: did)
        clearAuthRequiredStatus(forDomainID: id, accountDID: did)
        await bridge.signalErrorResolved(id, NSFileProviderError(.notAuthenticated))
        signalLedger.record(.authResolved, scope: .domain(id))
        for team in config.enabledTeamDrives where team.accountDID == did {
            let teamDomainID = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: team.spaceURI)
            clearAuthRequiredStatus(forDomainID: teamDomainID, accountDID: did)
            await handleVaultUnlocked(teamSpaceURI: team.spaceURI)
        }
        await refresh()
    }

    private func clearAuthRequiredStatus(forDomainID domainID: String, accountDID: String) {
        guard var existing = configStore.loadStatus(for: domainID) ?? statuses[domainID],
              existing.state == .authRequired else { return }
        existing.state = config.isPaused(accountDID: accountDID)
            ? .paused
            : (existing.pendingChangesCount > 0 ? .pendingUpload : .upToDate)
        existing.lastError = nil
        existing.updatedAt = Date()
        try? configStore.saveStatus(existing)
        statuses[domainID] = existing
    }

    func handleVaultUnlocked(did: String) async {
        await handleAccountReconnected(did: did)
    }

    func handleVaultUnlocked(teamSpaceURI spaceURI: String) async {
        guard !isDisabled else { return }
        let id = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: spaceURI)
        await bridge.signalErrorResolved(id, NSFileProviderError(.notAuthenticated))
        signalLedger.record(.authResolved, scope: .domain(id))
        await refresh()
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
        let domains = (try? await bridge.listDomains()) ?? []
        if domains.contains(where: { $0.rawID == id }) {
            try? await bridge.removeDomain(id, true)
            if config.enabledAccountDIDs.contains(did) {
                let domain = DriveDomainDescriptor.makeAccountDomain(
                    did: did,
                    handle: config.accountHandles[did] ?? ""
                )
                try? await bridge.addDomain(domain)
                await bridge.signalWorkingSet(id, false)
            }
        }
        signalLedger.record(.driveDidChange, scope: .domain(id))
        await refresh()
    }

    func handleVaultLocked(teamSpaceURI spaceURI: String) async {
        let id = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: spaceURI)
        let stateStore = DriveDomainStateStore(domainID: id, root: configStore.root)
        try? await stateStore.clear()

        let existing = configStore.loadStatus(for: id)
        let teamRecord = config.enabledTeamDrives.first { $0.spaceURI == spaceURI }
        let displayName = existing?.displayName ?? teamRecord?.displayName ?? "Team Drive"
        let accountDID = teamRecord?.accountDID ?? existing?.accountDID
        let lockedStatus = DriveDomainSyncStatus(
            domainID: id,
            accountDID: accountDID,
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
        let domains = (try? await bridge.listDomains()) ?? []
        if domains.contains(where: { $0.rawID == id }) {
            try? await bridge.removeDomain(id, true)
            if let teamRecord {
                let domain = DriveDomainDescriptor.makeTeamDomain(
                    spaceURI: teamRecord.spaceURI,
                    groupDID: teamRecord.groupDID,
                    accountDID: teamRecord.accountDID,
                    displayName: teamRecord.displayName
                )
                try? await bridge.addDomain(domain)
                await bridge.signalWorkingSet(id, false)
            }
        }
        signalLedger.record(.driveDidChange, scope: .domain(id))
        await refresh()
    }

    private func removeDomainIfPresent(rawID: String) async throws {
        try await bridge.removeDomain(rawID, false)
    }
}
