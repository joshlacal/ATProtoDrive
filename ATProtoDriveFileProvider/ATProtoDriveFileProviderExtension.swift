#if canImport(AppKit)
import AppKit
#endif
import FileProvider
import Foundation
import Network
import DriveCore

private struct UncheckedBox<Value>: @unchecked Sendable {
    let value: Value
}

/// Ensures a completion callback is invoked at most once across task completion and cancellation paths.
private final class OnceCallback<Arg>: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: ((Arg) -> Void)?

    init(_ handler: @escaping (Arg) -> Void) {
        self.handler = handler
    }

    func call(_ arg: Arg) {
        lock.lock()
        let fn = handler
        handler = nil
        lock.unlock()
        fn?(arg)
    }
}

private final class DriveFileProviderEnumeratorAdapter: NSObject, NSFileProviderEnumerator, @unchecked Sendable {
    let engine: DriveFileProviderEngine
    let containerIdentifier: NSFileProviderItemIdentifier
    private var activeTask: Task<Void, Never>?
    private var anchorTask: Task<Void, Never>?
    private var isInvalidated = false
    private let lock = NSLock()

    init(engine: DriveFileProviderEngine, containerIdentifier: NSFileProviderItemIdentifier) {
        self.engine = engine
        self.containerIdentifier = containerIdentifier
        super.init()
    }

    func invalidate() {
        lock.lock()
        isInvalidated = true
        let task = activeTask
        let anchor = anchorTask
        activeTask = nil
        anchorTask = nil
        lock.unlock()
        task?.cancel()
        anchor?.cancel()
    }

    private func setActive(_ task: Task<Void, Never>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if isInvalidated {
            return false
        }
        activeTask?.cancel()
        activeTask = task
        return true
    }

    private func setAnchorTask(_ task: Task<Void, Never>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if isInvalidated {
            return false
        }
        anchorTask?.cancel()
        anchorTask = task
        return true
    }

    private func isCurrentlyInvalidated() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isInvalidated
    }

    func enumerateItems(for observer: any NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        if isCurrentlyInvalidated() {
            observer.finishEnumeratingWithError(CocoaError(.userCancelled))
            return
        }
        let offset: Int
        if page == NSFileProviderPage.initialPageSortedByDate as NSFileProviderPage
            || page == NSFileProviderPage.initialPageSortedByName as NSFileProviderPage
            || page.rawValue.isEmpty {
            offset = 0
        } else if let str = String(data: page.rawValue, encoding: .utf8), let parsed = Int(str), parsed >= 0 {
            offset = parsed
        } else {
            observer.finishEnumeratingWithError(NSFileProviderError(.pageExpired))
            return
        }

        let obsBox = UncheckedBox(value: observer)
        let engine = self.engine
        let containerID = self.containerIdentifier
        let task = Task {
            do {
                try Task.checkCancellation()
                let result = try await engine.enumerateItems(container: containerID, pageOffset: offset, pageSize: 500)
                try Task.checkCancellation()
                obsBox.value.didEnumerate(result.items)
                if let next = result.nextOffset {
                    obsBox.value.finishEnumerating(upTo: NSFileProviderPage(Data("\(next)".utf8)))
                } else {
                    obsBox.value.finishEnumerating(upTo: nil)
                }
            } catch is CancellationError {
                obsBox.value.finishEnumeratingWithError(CocoaError(.userCancelled))
            } catch {
                let mapped = await engine.mapToFileProviderError(error)
                obsBox.value.finishEnumeratingWithError(mapped)
            }
        }
        if !setActive(task) {
            task.cancel()
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        let once = OnceCallback(completionHandler)
        if isCurrentlyInvalidated() {
            once.call(nil)
            return
        }
        let engine = self.engine
        let task = Task {
            do {
                try Task.checkCancellation()
                let anchor = try await engine.currentSyncAnchor()
                once.call(anchor.toFileProviderAnchor())
            } catch {
                once.call(nil)
            }
        }
        if !setAnchorTask(task) {
            task.cancel()
        }
    }

    func enumerateChanges(for observer: any NSFileProviderChangeObserver, from syncAnchor: NSFileProviderSyncAnchor) {
        if isCurrentlyInvalidated() {
            observer.finishEnumeratingWithError(CocoaError(.userCancelled))
            return
        }
        guard let decoded = DriveSyncAnchor.from(syncAnchor) else {
            observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired))
            return
        }
        let obsBox = UncheckedBox(value: observer)
        let anchorBox = UncheckedBox(value: syncAnchor)
        let engine = self.engine
        let containerID = self.containerIdentifier
        let task = Task {
            do {
                try Task.checkCancellation()
                let changes = try await engine.enumerateChanges(container: containerID, from: decoded)
                try Task.checkCancellation()
                if !changes.deleted.isEmpty {
                    obsBox.value.didDeleteItems(withIdentifiers: changes.deleted)
                }
                if !changes.updated.isEmpty {
                    obsBox.value.didUpdate(changes.updated)
                }
                let nextFPAnchor = changes.nextAnchor.toFileProviderAnchor() ?? anchorBox.value
                obsBox.value.finishEnumeratingChanges(upTo: nextFPAnchor, moreComing: false)
            } catch is CancellationError {
                obsBox.value.finishEnumeratingWithError(CocoaError(.userCancelled))
            } catch {
                let mapped = await engine.mapToFileProviderError(error)
                obsBox.value.finishEnumeratingWithError(mapped)
            }
        }
        if !setActive(task) {
            task.cancel()
        }
    }
}

@objc(ATProtoDriveFileProviderExtension)
final class ATProtoDriveFileProviderExtension: NSObject, NSFileProviderReplicatedExtension, NSFileProviderThumbnailing, NSFileProviderCustomAction, @unchecked Sendable {
    let domain: NSFileProviderDomain
    #if os(iOS)
    // Files may instantiate the extension while the account is disconnected.
    // Never permanently bind a retained domain to an empty or unrelated DID.
    private let makePersonalEngine: @Sendable (String) -> DriveFileProviderEngine
    private let bindingLock = NSLock()
    private var boundEngine: DriveFileProviderEngine?
    private var engine: DriveFileProviderEngine {
        bindingLock.withLock {
            if let boundEngine { return boundEngine }
            guard let did = configStore.personalAccount(for: domain.identifier.rawValue) else {
                return makePersonalEngine("")
            }
            let resolved = makePersonalEngine(did)
            boundEngine = resolved
            return resolved
        }
    }
    #else
    private let engine: DriveFileProviderEngine
    #endif
    private let manager: NSFileProviderManager?
    private let configStore: DriveSharedConfigStore
    private let signalLedger: DriveSignalLedger
    private let observerLock = NSLock()
    private var changeCoalescer: DriveSignalCoalescer<DriveSignalScope>?
    private var pathMonitor: NWPathMonitor?
    private var signalTokens: [DriveSignalObserverToken] = []
    private var pollTask: Task<Void, Never>?
    private var isInvalidated = false
    private var lastNetworkTriggerAt: Date?

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        let manager = NSFileProviderManager(for: domain)
        self.manager = manager
        let configStore = DriveSharedConfigStore()
        self.configStore = configStore
        let signalLedger = DriveSignalLedger(root: configStore.root)
        self.signalLedger = signalLedger
        let domainID = domain.identifier.rawValue
        let stateStore = DriveDomainStateStore(domainID: domainID, root: configStore.root)
        let managerBox = UncheckedBox(value: manager)

        let notify: @Sendable (_ domainID: String, _ signalWorkingSet: Bool) -> Void = { changedID, signalWorkingSet in
            if signalWorkingSet {
                managerBox.value?.signalEnumerator(for: .workingSet) { _ in }
            }
            signalLedger.record(.driveDidChange, scope: .domain(changedID))
        }

        let openURL: @Sendable (URL) async -> Bool = { url in
            #if canImport(AppKit)
            await MainActor.run {
                NSWorkspace.shared.open(url)
            }
            #else
            _ = url
            return false
            #endif
        }

        let copyString: @Sendable (String) async -> Bool = { value in
            #if canImport(AppKit)
            await MainActor.run {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                return pasteboard.setString(value, forType: .string)
            }
            #else
            _ = value
            return false
            #endif
        }

        let displayName = domain.displayName
        @Sendable func personalEngine(_ resolvedDID: String) -> DriveFileProviderEngine {
            let replica = DriveReplica(root: DriveSharedContainer.offlineRootURL(), account: resolvedDID)
            return DriveFileProviderEngine(
                domainID: domainID,
                displayName: displayName,
                backend: .cloud(
                    accountDID: resolvedDID,
                    replica: replica,
                    remoteProvider: {
                        guard !resolvedDID.isEmpty else { throw DriveSyncAuthError.accountNotFound }
                        return try await DriveSharedAuthClient.makePersonalStorage(
                            for: resolvedDID,
                            replica: replica,
                            configStore: configStore,
                            acquireAuthLock: false
                        )
                    },
                    remoteLockURL: DriveCrossProcessLock.authLockURL(forAccountDID: resolvedDID)
                ),
                stateStore: stateStore,
                configStore: configStore,
                onNotifyChange: notify,
                onOpenURL: openURL,
                onCopyString: copyString
            )
        }

        #if os(iOS)
        self.makePersonalEngine = personalEngine
        #else
        if domainID == DriveDomainDescriptor.localDomainRawID {
            let disk = DiskDriveStorage(root: DriveSharedContainer.libraryRootURL())
            self.engine = DriveFileProviderEngine(
                domainID: domainID,
                displayName: domain.displayName,
                backend: .local(disk: disk),
                stateStore: stateStore,
                configStore: configStore,
                onNotifyChange: notify,
                onOpenURL: openURL,
                onCopyString: copyString
            )
        } else if (domain.userInfo?[DriveDomainDescriptor.userInfoKindKey] as? String) == "team"
                    || domainID.hasPrefix("team-") {
            let persisted = configStore.loadConfig().enabledTeamDrives.first {
                DriveDomainDescriptor.domainRawID(forTeamSpaceURI: $0.spaceURI) == domainID
            }
            let resolvedSpaceURI = (domain.userInfo?[DriveDomainDescriptor.userInfoSpaceURIKey] as? String)
                ?? persisted?.spaceURI
                ?? ""
            let resolvedGroupDID = (domain.userInfo?[DriveDomainDescriptor.userInfoGroupDIDKey] as? String)
                ?? persisted?.groupDID
                ?? ""
            let resolvedAccountDID = (domain.userInfo?[DriveDomainDescriptor.userInfoAccountDIDKey] as? String)
                ?? persisted?.accountDID
                ?? ""
            let replicaKey = TeamDriveMetadata.replicaKey(for: resolvedSpaceURI)
            let replica = DriveReplica(root: DriveSharedContainer.offlineRootURL(), account: replicaKey)
            self.engine = DriveFileProviderEngine(
                domainID: domainID,
                displayName: domain.displayName,
                backend: .cloud(
                    accountDID: resolvedAccountDID,
                    replica: replica,
                    remoteProvider: {
                        guard !resolvedSpaceURI.isEmpty, !resolvedGroupDID.isEmpty, !resolvedAccountDID.isEmpty else {
                            throw DriveSyncAuthError.accountNotFound
                        }
                        return try await DriveSharedAuthClient.makeTeamDriveStorage(
                            spaceURI: resolvedSpaceURI,
                            groupDID: resolvedGroupDID,
                            accountDID: resolvedAccountDID,
                            replica: replica,
                            configStore: configStore
                        )
                    },
                    remoteLockURL: DriveCrossProcessLock.remoteLockURL(forTeamSpaceURI: resolvedSpaceURI)
                ),
                stateStore: stateStore,
                configStore: configStore,
                onNotifyChange: notify,
                onOpenURL: openURL,
                onCopyString: copyString
            )
        } else {
            let resolvedDID: String = {
                if let explicit = domain.userInfo?[DriveDomainDescriptor.userInfoAccountDIDKey] as? String,
                   !explicit.isEmpty {
                    return explicit
                }
                if let matched = configStore.loadAccounts().first(where: {
                    DriveDomainDescriptor.domainRawID(forAccountDID: $0.id) == domainID
                }) {
                    return matched.id
                }
                return ""
            }()
            self.engine = personalEngine(resolvedDID)
        }
        #endif

        super.init()
        startObservers()
    }

    private func startObservers() {
        let domainID = domain.identifier.rawValue
        let isCloud = domainID != DriveDomainDescriptor.localDomainRawID

        let coalescer = DriveSignalCoalescer<DriveSignalScope>(delay: .milliseconds(150)) { [weak self] _ in
            guard let self, let manager = self.manager else { return }
            try? await manager.signalEnumerator(for: .workingSet)
        }

        let observedKinds: Set<DriveSignalKind> = isCloud
            ? [.driveDidChange, .syncRequested, .authResolved, .configDidChange]
            : [.driveDidChange]

        let token = signalLedger.observe(kinds: observedKinds, domainID: domainID) { [weak self] entry in
            guard let self else { return }
            switch entry.kind {
            case .driveDidChange:
                Task {
                    await coalescer.submit(entry.scope)
                }
            case .syncRequested:
                guard isCloud else { return }
                Task {
                    await self.engine.scheduleBackgroundSync(force: true)
                }
            case .authResolved:
                guard isCloud else { return }
                Task {
                    await self.engine.invalidateRemoteStorage()
                    await self.engine.scheduleBackgroundSync(force: false)
                }
            case .configDidChange:
                guard isCloud else { return }
                self.restartPollTask()
                Task {
                    #if os(iOS)
                    await self.engine.cancelBackgroundSync()
                    await self.engine.clearThumbnailCache()
                    await self.engine.invalidateRemoteStorage()
                    #endif
                    let config = self.configStore.loadConfig()
                    let did = await self.engine.accountDID
                    if !config.isPaused(accountDID: did) {
                        await self.engine.scheduleBackgroundSync(force: false)
                    }
                }
            }
        }

        var monitor: NWPathMonitor?
        if isCloud {
            let nwMonitor = NWPathMonitor()
            nwMonitor.pathUpdateHandler = { [weak self] path in
                guard path.status == .satisfied, !path.isConstrained, let self else { return }
                let shouldTrigger: Bool = {
                    self.observerLock.lock()
                    defer { self.observerLock.unlock() }
                    guard !self.isInvalidated else { return false }
                    let now = Date()
                    if let last = self.lastNetworkTriggerAt, now.timeIntervalSince(last) < 2.0 {
                        return false
                    }
                    self.lastNetworkTriggerAt = now
                    return true
                }()
                guard shouldTrigger else { return }
                Task {
                    let config = self.configStore.loadConfig()
                    let did = await self.engine.accountDID
                    guard !config.isPaused(accountDID: did) else { return }
                    await self.engine.scheduleBackgroundSync(force: false)
                }
            }
            nwMonitor.start(queue: DispatchQueue(label: "blue.catbird.atprotodrive.fp.network"))
            monitor = nwMonitor
        }

        observerLock.lock()
        if isInvalidated {
            observerLock.unlock()
            token.invalidate()
            monitor?.cancel()
            Task { await coalescer.cancel() }
            return
        }
        changeCoalescer = coalescer
        signalTokens.append(token)
        pathMonitor = monitor
        observerLock.unlock()

        if isCloud {
            restartPollTask()
        }
    }

    private func restartPollTask() {
        #if os(macOS)
        let task = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                let intervalSeconds: Int? = { [weak self] in
                    guard let self else { return nil }
                    let config = self.configStore.loadConfig()
                    var seconds = config.clampedPollIntervalSeconds
                    if ProcessInfo.processInfo.isLowPowerModeEnabled {
                        seconds = min(seconds * 2, 3600)
                    }
                    return seconds
                }()
                guard let intervalSeconds else { break }
                try? await Task.sleep(for: .seconds(intervalSeconds))
                guard !Task.isCancelled, let self else { break }
                let latestConfig = self.configStore.loadConfig()
                let did = await self.engine.accountDID
                guard !latestConfig.isPaused(accountDID: did) else { continue }
                await self.engine.scheduleBackgroundSync(force: false)
            }
        }

        observerLock.lock()
        if isInvalidated {
            observerLock.unlock()
            task.cancel()
            return
        }
        let previous = pollTask
        pollTask = task
        observerLock.unlock()
        previous?.cancel()
        #endif
    }

    func invalidate() {
        observerLock.lock()
        isInvalidated = true
        let poll = pollTask
        pollTask = nil
        let monitor = pathMonitor
        pathMonitor = nil
        let tokens = signalTokens
        signalTokens.removeAll()
        let coalescer = changeCoalescer
        changeCoalescer = nil
        observerLock.unlock()

        poll?.cancel()
        monitor?.cancel()
        for token in tokens {
            token.invalidate()
        }
        if let coalescer {
            Task { await coalescer.cancel() }
        }
        let engine = self.engine
        Task { await engine.cancelBackgroundSync() }
    }

    func item(for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest, completionHandler: @escaping (NSFileProviderItem?, (any Error)?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        let doneBox = UncheckedBox(value: completionHandler)
        let engine = self.engine
        let task = Task {
            do {
                try Task.checkCancellation()
                let item = try await engine.item(for: identifier)
                progress.completedUnitCount = 1
                doneBox.value(item.value, nil)
            } catch is CancellationError {
                doneBox.value(nil, CocoaError(.userCancelled))
            } catch {
                let mapped = await engine.mapToFileProviderError(error)
                doneBox.value(nil, mapped)
            }
        }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }

    func fetchContents(
        for itemIdentifier: NSFileProviderItemIdentifier,
        version requestedVersion: NSFileProviderItemVersion?,
        request: NSFileProviderRequest,
        completionHandler: @escaping (URL?, NSFileProviderItem?, (any Error)?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        let doneBox = UncheckedBox(value: completionHandler)
        let progressBox = UncheckedBox(value: progress)
        let versionBox = UncheckedBox(value: requestedVersion)
        let engine = self.engine
        let mgrBox = UncheckedBox(value: self.manager)
        let task = Task {
            do {
                try Task.checkCancellation()
                let tempRoot: URL
                if let mgr = mgrBox.value {
                    tempRoot = try mgr.temporaryDirectoryURL()
                } else {
                    #if os(iOS)
                    throw NSFileProviderError(.notAuthenticated)
                    #else
                    tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("ATD-FP-\(UUID().uuidString)")
                    #endif
                }
                let fetched = try await engine.fetchContents(
                    for: itemIdentifier,
                    requestedVersion: versionBox.value,
                    destinationDirectory: tempRoot,
                    progress: progressBox.value
                )
                doneBox.value(fetched.url, fetched.item, nil)
            } catch is CancellationError {
                doneBox.value(nil, nil, CocoaError(.userCancelled))
            } catch {
                let mapped = await engine.mapToFileProviderError(error)
                doneBox.value(nil, nil, mapped)
            }
        }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }

    func createItem(
        basedOn itemTemplate: NSFileProviderItem,
        fields: NSFileProviderItemFields,
        contents url: URL?,
        options: NSFileProviderCreateItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, (any Error)?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        let template = DriveFileProviderEngine.ItemTemplate(itemTemplate)
        let doneBox = UncheckedBox(value: completionHandler)
        let progressBox = UncheckedBox(value: progress)
        let engine = self.engine
        let task = Task {
            do {
                try Task.checkCancellation()
                let created = try await engine.createItem(
                    template: template,
                    fields: fields,
                    contents: url,
                    options: options,
                    progress: progressBox.value
                )
                doneBox.value(created, [], false, nil)
            } catch is CancellationError {
                doneBox.value(nil, [], false, CocoaError(.userCancelled))
            } catch {
                let mapped = await engine.mapToFileProviderError(error)
                doneBox.value(nil, [], false, mapped)
            }
        }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }

    func modifyItem(
        _ item: NSFileProviderItem,
        baseVersion version: NSFileProviderItemVersion,
        changedFields: NSFileProviderItemFields,
        contents newContents: URL?,
        options: NSFileProviderModifyItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, (any Error)?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        let template = DriveFileProviderEngine.ItemTemplate(item)
        let doneBox = UncheckedBox(value: completionHandler)
        let progressBox = UncheckedBox(value: progress)
        let engine = self.engine
        let task = Task {
            do {
                try Task.checkCancellation()
                let updated = try await engine.modifyItem(
                    template: template,
                    changedFields: changedFields,
                    contents: newContents,
                    options: options,
                    progress: progressBox.value
                )
                doneBox.value(updated, [], false, nil)
            } catch is CancellationError {
                doneBox.value(nil, [], false, CocoaError(.userCancelled))
            } catch {
                let mapped = await engine.mapToFileProviderError(error)
                doneBox.value(nil, [], false, mapped)
            }
        }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }

    func deleteItem(
        identifier: NSFileProviderItemIdentifier,
        baseVersion version: NSFileProviderItemVersion,
        options: NSFileProviderDeleteItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping ((any Error)?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        let doneBox = UncheckedBox(value: completionHandler)
        let versionBox = UncheckedBox(value: version)
        let engine = self.engine
        let task = Task {
            do {
                try Task.checkCancellation()
                try await engine.deleteItem(identifier: identifier, baseVersion: versionBox.value, options: options)
                progress.completedUnitCount = 1
                doneBox.value(nil)
            } catch is CancellationError {
                doneBox.value(CocoaError(.userCancelled))
            } catch {
                let mapped = await engine.mapToFileProviderError(error)
                doneBox.value(mapped)
            }
        }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }

    func enumerator(for containerItemIdentifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest) throws -> any NSFileProviderEnumerator {
        DriveFileProviderEnumeratorAdapter(engine: engine, containerIdentifier: containerItemIdentifier)
    }

    func fetchThumbnails(
        for itemIdentifiers: [NSFileProviderItemIdentifier],
        requestedSize size: CGSize,
        perThumbnailCompletionHandler: @escaping (NSFileProviderItemIdentifier, Data?, (any Error)?) -> Void,
        completionHandler: @escaping ((any Error)?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: Int64(max(itemIdentifiers.count, 1)))
        let progressBox = UncheckedBox(value: progress)
        let perThumbBox = UncheckedBox(value: perThumbnailCompletionHandler)
        let doneOnce = OnceCallback(completionHandler)
        let engine = self.engine
        let task = Task {
            if Task.isCancelled || progressBox.value.isCancelled {
                doneOnce.call(CocoaError(.userCancelled))
                return
            }
            await engine.fetchThumbnails(
                for: itemIdentifiers,
                requestedSize: size,
                maxConcurrency: DriveFileProviderEngine.maxConcurrentThumbnails
            ) { id, data, error in
                perThumbBox.value(id, data, error)
                progressBox.value.completedUnitCount += 1
            }
            let cancelled = Task.isCancelled || progressBox.value.isCancelled
            doneOnce.call(cancelled ? CocoaError(.userCancelled) : nil)
        }
        progress.cancellationHandler = {
            task.cancel()
        }
        return progress
    }

    func performAction(
        identifier actionIdentifier: NSFileProviderExtensionActionIdentifier,
        onItemsWithIdentifiers itemIdentifiers: [NSFileProviderItemIdentifier],
        completionHandler: @escaping ((any Error)?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        let doneOnce = OnceCallback(completionHandler)
        let engine = self.engine
        let task = Task {
            do {
                try Task.checkCancellation()
                try await engine.performAction(identifier: actionIdentifier, itemIDs: itemIdentifiers)
                progress.completedUnitCount = 1
                doneOnce.call(nil)
            } catch is CancellationError {
                doneOnce.call(CocoaError(.userCancelled))
            } catch {
                let mapped = await engine.mapToFileProviderError(error)
                doneOnce.call(mapped)
            }
        }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }
}
