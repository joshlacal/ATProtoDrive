import FileProvider
import Foundation
import Network

private struct UncheckedBox<Value>: @unchecked Sendable {
    let value: Value
}

private final class DriveFileProviderEnumeratorAdapter: NSObject, NSFileProviderEnumerator, @unchecked Sendable {
    let engine: DriveFileProviderEngine
    let containerIdentifier: NSFileProviderItemIdentifier
    private var activeTask: Task<Void, Never>?
    private let lock = NSLock()

    init(engine: DriveFileProviderEngine, containerIdentifier: NSFileProviderItemIdentifier) {
        self.engine = engine
        self.containerIdentifier = containerIdentifier
        super.init()
    }

    func invalidate() {
        lock.lock()
        let task = activeTask
        activeTask = nil
        lock.unlock()
        task?.cancel()
    }

    private func setActive(_ task: Task<Void, Never>) {
        lock.lock()
        activeTask = task
        lock.unlock()
    }

    func enumerateItems(for observer: any NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        let offset: Int
        if page == NSFileProviderPage.initialPageSortedByDate as NSFileProviderPage
            || page == NSFileProviderPage.initialPageSortedByName as NSFileProviderPage
            || page.rawValue.isEmpty {
            offset = 0
        } else if let str = String(data: page.rawValue, encoding: .utf8), let parsed = Int(str) {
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
        setActive(task)
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        let doneBox = UncheckedBox(value: completionHandler)
        let engine = self.engine
        Task {
            do {
                let anchor = try await engine.currentSyncAnchor()
                doneBox.value(anchor.toFileProviderAnchor())
            } catch {
                doneBox.value(nil)
            }
        }
    }

    func enumerateChanges(for observer: any NSFileProviderChangeObserver, from syncAnchor: NSFileProviderSyncAnchor) {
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
        setActive(task)
    }
}

@objc(ATProtoDriveFileProviderExtension)
final class ATProtoDriveFileProviderExtension: NSObject, NSFileProviderReplicatedExtension, NSFileProviderThumbnailing, NSFileProviderCustomAction, @unchecked Sendable {
    let domain: NSFileProviderDomain
    private let engine: DriveFileProviderEngine
    private let configStore: DriveSharedConfigStore
    private let manager: NSFileProviderManager?
    private var pathMonitor: NWPathMonitor?
    private var notificationTokens: [NSObjectProtocol] = []
    private let pollLock = NSLock()
    private var pollTask: Task<Void, Never>?
    private var isInvalidated = false

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        let manager = NSFileProviderManager(for: domain)
        self.manager = manager
        let configStore = DriveSharedConfigStore()
        self.configStore = configStore
        let domainID = domain.identifier.rawValue
        let domainDisplayName = domain.displayName
        let stateStore = DriveDomainStateStore(domainID: domainID, root: configStore.root)

        let notify: @Sendable (_ domainID: String, _ signalWorkingSet: Bool) -> Void = { changedID, signalWorkingSet in
            if signalWorkingSet {
                let target = NSFileProviderDomain(
                    identifier: NSFileProviderDomainIdentifier(rawValue: domainID),
                    displayName: domainDisplayName
                )
                if let mgr = NSFileProviderManager(for: target) {
                    mgr.signalEnumerator(for: .workingSet) { _ in }
                }
            }
            DriveDistributedSignals.post(DriveDistributedSignals.driveDidChange, domainID: changedID)
        }

        if domainID == DriveDomainDescriptor.localDomainRawID {
            let disk = DiskDriveStorage(root: DriveSharedContainer.libraryRootURL())
            self.engine = DriveFileProviderEngine(
                domainID: domainID,
                displayName: domain.displayName,
                backend: .local(disk: disk),
                stateStore: stateStore,
                configStore: configStore,
                onNotifyChange: notify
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
                onNotifyChange: notify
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
            let replica = DriveReplica(root: DriveSharedContainer.offlineRootURL(), account: resolvedDID)
            self.engine = DriveFileProviderEngine(
                domainID: domainID,
                displayName: domain.displayName,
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
                onNotifyChange: notify
            )
        }

        super.init()
        startObservers()
    }

    private func startObservers() {
        let domainID = domain.identifier.rawValue
        let isCloud = domainID != DriveDomainDescriptor.localDomainRawID

        let changeToken = DriveDistributedSignals.observe(DriveDistributedSignals.driveDidChange) { [weak self] changedDomainID in
            guard let self else { return }
            if changedDomainID == nil || changedDomainID == domainID {
                self.manager?.signalEnumerator(for: .workingSet) { _ in }
            }
        }
        notificationTokens.append(changeToken)

        if isCloud {
            let syncToken = DriveDistributedSignals.observe(DriveDistributedSignals.syncRequested) { [weak self] targetDomainID in
                guard let self else { return }
                if targetDomainID == nil || targetDomainID == domainID {
                    Task {
                        await self.engine.scheduleBackgroundSync(force: true)
                    }
                }
            }
            notificationTokens.append(syncToken)

            let authToken = DriveDistributedSignals.observe(DriveDistributedSignals.authResolved) { [weak self] targetDomainID in
                guard let self else { return }
                if targetDomainID == nil || targetDomainID == domainID {
                    Task {
                        await self.engine.invalidateRemoteStorage()
                        await self.engine.scheduleBackgroundSync(force: false)
                    }
                }
            }
            notificationTokens.append(authToken)

            let configToken = DriveDistributedSignals.observe(DriveDistributedSignals.configDidChange) { [weak self] targetDomainID in
                guard let self else { return }
                if targetDomainID == nil || targetDomainID == domainID {
                    self.restartPollTask()
                }
            }
            notificationTokens.append(configToken)

            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in
                guard path.status == .satisfied, let self else { return }
                Task {
                    let changed = (try? await self.engine.syncWithRemote(force: false)) ?? false
                    if changed {
                        self.manager?.signalEnumerator(for: .workingSet) { _ in }
                    }
                }
            }
            monitor.start(queue: DispatchQueue(label: "blue.catbird.atprotodrive.fp.network"))
            self.pathMonitor = monitor

            restartPollTask()
        }
    }

    private func restartPollTask() {
        let initialSeconds = configStore.loadConfig().clampedPollIntervalSeconds
        pollLock.lock()
        guard !isInvalidated else {
            pollLock.unlock()
            return
        }
        let previous = pollTask
        let next = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                let seconds = self?.configStore.loadConfig().clampedPollIntervalSeconds ?? initialSeconds
                do {
                    try await Task.sleep(for: .seconds(seconds))
                } catch {
                    break
                }
                guard !Task.isCancelled, let self else { break }
                let changed = (try? await self.engine.syncWithRemote(force: false)) ?? false
                if changed {
                    self.manager?.signalEnumerator(for: .workingSet) { _ in }
                }
            }
        }
        pollTask = next
        pollLock.unlock()
        previous?.cancel()
    }

    func invalidate() {
        pollLock.lock()
        isInvalidated = true
        let activePollTask = pollTask
        pollTask = nil
        pollLock.unlock()
        activePollTask?.cancel()
        pathMonitor?.cancel()
        pathMonitor = nil
        for token in notificationTokens {
            DriveDistributedSignals.removeObserver(token)
        }
        notificationTokens.removeAll()
        let engine = self.engine
        Task { await engine.cancelBackgroundSync() }
    }

    func item(for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest, completionHandler: @escaping (NSFileProviderItem?, (any Error)?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        let doneBox = UncheckedBox(value: completionHandler)
        let engine = self.engine
        let task = Task {
            do {
                let item = try await engine.item(for: identifier)
                progress.completedUnitCount = 1
                doneBox.value(item.value, nil)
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
        let engine = self.engine
        let mgrBox = UncheckedBox(value: self.manager)
        let task = Task {
            do {
                let tempRoot: URL
                if let mgr = mgrBox.value {
                    tempRoot = try mgr.temporaryDirectoryURL()
                } else {
                    tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("ATD-FP-\(UUID().uuidString)")
                }
                let fetched = try await engine.fetchContents(
                    for: itemIdentifier,
                    requestedVersion: nil,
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
        let engine = self.engine
        let task = Task {
            do {
                try await engine.deleteItem(identifier: identifier, baseVersion: nil, options: options)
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
        let doneBox = UncheckedBox(value: completionHandler)
        let engine = self.engine
        let task = Task {
            if Task.isCancelled || progressBox.value.isCancelled {
                doneBox.value(CocoaError(.userCancelled))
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
            doneBox.value(cancelled ? CocoaError(.userCancelled) : nil)
        }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }

    func performAction(
        identifier actionIdentifier: NSFileProviderExtensionActionIdentifier,
        onItemsWithIdentifiers itemIdentifiers: [NSFileProviderItemIdentifier],
        completionHandler: @escaping ((any Error)?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        let doneBox = UncheckedBox(value: completionHandler)
        let engine = self.engine
        let task = Task {
            do {
                try await engine.performAction(identifier: actionIdentifier, itemIDs: itemIdentifiers)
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
}
