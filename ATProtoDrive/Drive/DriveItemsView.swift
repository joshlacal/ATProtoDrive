import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

struct DriveDropState: Equatable, Sendable {
    let readOnly: Bool
    let section: DriveSection
    let searchTerm: String
    let loaded: Bool
    let isBusy: Bool

    var canAddToCurrentCanvas: Bool {
        !readOnly && section == .files && searchTerm.isEmpty && loaded && !isBusy
    }

    var canMutateActiveItems: Bool {
        !readOnly && section != .trash && loaded && !isBusy
    }

    var canDragOut: Bool {
        section != .trash && loaded
    }
}

enum DriveDropPolicy {
    static func canDragOut(_ state: DriveDropState) -> Bool {
        state.canDragOut
    }

    static func canAcceptInternalDrop(_ state: DriveDropState, isFolder: Bool) -> Bool {
        isFolder && state.canMutateActiveItems
    }

    static func canHighlightFolderURLDrop(_ state: DriveDropState, isFolder: Bool) -> Bool {
        isFolder && state.canMutateActiveItems
    }

    static func canAcceptFolderURLDrop(_ state: DriveDropState, isFolder: Bool) -> Bool {
        isFolder && state.canMutateActiveItems
    }

    static func canAcceptRowURLDrop(_ state: DriveDropState, isFolder: Bool) -> Bool {
        isFolder ? state.canMutateActiveItems : state.canAddToCurrentCanvas
    }

    static func canAcceptCanvasURLDrop(_ state: DriveDropState) -> Bool {
        state.canAddToCurrentCanvas
    }

    static func canDropOnBreadcrumb(_ state: DriveDropState, targetFolder: UUID?, currentFolder: UUID?) -> Bool {
        guard state.canMutateActiveItems, state.section == .files else { return false }
        return targetFolder != nil || currentFolder != nil || !state.searchTerm.isEmpty
    }

    static func canMoveItems(_ ids: Set<UUID>, into destination: UUID?, in catalog: DriveCatalog) -> Bool {
        guard !ids.isEmpty else { return false }
        if let destination {
            guard let folder = catalog.items[destination], folder.isFolder, !catalog.isTrashed(folder) else {
                return false
            }
            if ids.contains(destination) || catalog.ancestors(of: folder).contains(where: { ids.contains($0.id) }) {
                return false
            }
        }
        return true
    }
}

struct DriveDragSession: Sendable {
    let windowID: UUID
    let libraryKey: String?
    let driveIdentity: String
    let ids: Set<UUID>
    let snapshot: DriveCatalog
    let storage: any DriveReadable
    let sourceAccounts: Set<String>
    let trustOrigin: DriveTrustOrigin
    let applyQuarantine: DriveQuarantine.Applier
    let createdAt: Date
    let expiresAt: Date
    let onError: (@Sendable (any Error) -> Void)?
}

final class DriveDragCoordinator: @unchecked Sendable {
    static let shared = DriveDragCoordinator()
    static let defaultSessionTTL: TimeInterval = 900

    private let lock = NSLock()
    private var sessions: [UUID: DriveDragSession] = [:]
    private let maxSessionCount: Int
    private let sessionTTL: TimeInterval
    private let makeSleepTask: @Sendable (Duration, UInt64, DriveDragCoordinator) -> Task<Void, Never>
    private let now: @Sendable () -> Date
    private var expirationTask: Task<Void, Never>?
    private var scheduledExpirationDate: Date?
    private var expirationGeneration: UInt64 = 0

    init<C: Clock>(
        maxSessionCount: Int = 16,
        sessionTTL: TimeInterval = DriveDragCoordinator.defaultSessionTTL,
        clock: C,
        now: @escaping @Sendable () -> Date = { Date() }
    ) where C.Duration == Duration {
        self.maxSessionCount = maxSessionCount
        self.sessionTTL = sessionTTL
        self.makeSleepTask = { delay, generation, coordinator in
            let deadline = clock.now.advanced(by: delay)
            return Task.detached(priority: .utility) { [weak coordinator] in
                do {
                    try await clock.sleep(until: deadline, tolerance: nil)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                coordinator?.expireSessions(generation: generation)
            }
        }
        self.now = now
    }

    convenience init(
        maxSessionCount: Int = 16,
        sessionTTL: TimeInterval = DriveDragCoordinator.defaultSessionTTL,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.init(
            maxSessionCount: maxSessionCount,
            sessionTTL: sessionTTL,
            clock: ContinuousClock(),
            now: now
        )
    }

    deinit {
        expirationTask?.cancel()
    }

    var activeSessionCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return sessions.count
    }

    func register(
        windowID: UUID,
        libraryKey: String?,
        driveIdentity: String,
        ids: Set<UUID>,
        snapshot: DriveCatalog,
        storage: any DriveReadable,
        sourceAccounts: Set<String> = [],
        trustOrigin: DriveTrustOrigin = .localPersonal,
        applyQuarantine: @escaping DriveQuarantine.Applier = DriveQuarantine.applyAttribute(to:),
        now: Date? = nil,
        onError: (@Sendable (any Error) -> Void)? = nil
    ) -> DriveDrag {
        let currentTime = now ?? self.now()
        let token = UUID()
        let session = DriveDragSession(
            windowID: windowID,
            libraryKey: libraryKey,
            driveIdentity: driveIdentity,
            ids: ids,
            snapshot: snapshot,
            storage: storage,
            sourceAccounts: sourceAccounts,
            trustOrigin: trustOrigin,
            applyQuarantine: applyQuarantine,
            createdAt: currentTime,
            expiresAt: currentTime.addingTimeInterval(sessionTTL),
            onError: onError
        )
        let taskToCancel: Task<Void, Never>? = {
            lock.lock()
            defer { lock.unlock() }
            pruneExpiredLocked(now: currentTime)
            enforceCapacityLocked(reserving: 1)
            if session.expiresAt > currentTime {
                sessions[token] = session
            }
            return rescheduleExpirationLocked(now: currentTime)
        }()
        taskToCancel?.cancel()
        return DriveDrag(
            windowID: windowID,
            libraryKey: libraryKey,
            driveIdentity: driveIdentity,
            ids: ids,
            token: token
        )
    }

    @MainActor
    func makeDrag(from model: DriveBrowser, itemID: UUID) -> DriveDrag {
        let ids: Set<UUID> = model.selection.contains(itemID) ? model.selection : [itemID]
        return register(
            windowID: model.windowID,
            libraryKey: model.libraryKey,
            driveIdentity: model.driveIdentity,
            ids: ids,
            snapshot: model.catalog,
            storage: model.storage,
            sourceAccounts: model.accounts,
            trustOrigin: model.trustOrigin,
            applyQuarantine: model.quarantineApplier,
            onError: { [weak model] error in
                Task { @MainActor in
                    model?.recordError(DriveBrowser.describe(error), in: .workspace)
                }
            }
        )
    }

    func session(for token: UUID) -> DriveDragSession? {
        let result: (session: DriveDragSession?, taskToCancel: Task<Void, Never>?) = {
            lock.lock()
            defer { lock.unlock() }
            let currentTime = now()
            pruneExpiredLocked(now: currentTime)
            let taskToCancel = rescheduleExpirationLocked(now: currentTime)
            return (sessions[token], taskToCancel)
        }()
        result.taskToCancel?.cancel()
        return result.session
    }

    func removeSession(for token: UUID) {
        let taskToCancel: Task<Void, Never>? = {
            lock.lock()
            defer { lock.unlock() }
            let currentTime = now()
            let removed = sessions.removeValue(forKey: token) != nil
            let countBeforePrune = sessions.count
            pruneExpiredLocked(now: currentTime)
            guard removed || sessions.count != countBeforePrune else { return nil }
            return rescheduleExpirationLocked(now: currentTime)
        }()
        taskToCancel?.cancel()
    }

    @MainActor
    func resolveInternalDrop(
        _ payload: DriveDrag,
        into targetFolder: UUID?,
        on destination: DriveBrowser,
        starCopied: Bool = false
    ) -> Bool {
        guard destination.canMutateActiveItems, !payload.ids.isEmpty else { return false }
        if let targetFolder {
            guard let folder = destination.catalog.items[targetFolder],
                  folder.isFolder,
                  !destination.catalog.isTrashed(folder) else {
                return false
            }
        }
        if payload.driveIdentity == destination.driveIdentity {
            guard DriveDropPolicy.canMoveItems(payload.ids, into: targetFolder, in: destination.catalog) else {
                return false
            }
            destination.moveItems(payload.ids, into: targetFolder)
            removeSession(for: payload.token)
            return true
        }
        guard let session = session(for: payload.token) else { return false }
        destination.copyItems(
            payload.ids,
            from: session.snapshot,
            source: session.storage,
            sourceAccounts: session.sourceAccounts,
            into: targetFolder,
            starCopied: starCopied
        )
        removeSession(for: payload.token)
        return true
    }

    private func pruneExpiredLocked(now: Date) {
        sessions = sessions.filter { $0.value.expiresAt > now }
    }

    private func enforceCapacityLocked(reserving slots: Int) {
        let limit = max(0, maxSessionCount - slots)
        guard sessions.count > limit else { return }
        let overflow = sessions.count - limit
        let oldestKeys = sessions
            .sorted { $0.value.createdAt < $1.value.createdAt }
            .prefix(overflow)
            .map(\.key)
        for key in oldestKeys {
            sessions.removeValue(forKey: key)
        }
    }

    private func rescheduleExpirationLocked(now: Date) -> Task<Void, Never>? {
        guard let nextExpiry = sessions.values.map(\.expiresAt).min() else {
            let previous = expirationTask
            expirationTask = nil
            scheduledExpirationDate = nil
            expirationGeneration &+= 1
            return previous
        }
        if expirationTask != nil, scheduledExpirationDate == nextExpiry {
            return nil
        }
        let previous = expirationTask
        expirationGeneration &+= 1
        let generation = expirationGeneration
        scheduledExpirationDate = nextExpiry
        let delay = max(0, nextExpiry.timeIntervalSince(now))
        expirationTask = makeSleepTask(.seconds(delay), generation, self)
        return previous
    }

    private func expireSessions(generation: UInt64) {
        let taskToCancel: Task<Void, Never>? = {
            lock.lock()
            defer { lock.unlock() }
            guard generation == expirationGeneration else { return nil }
            let currentTime = now()
            expirationTask = nil
            scheduledExpirationDate = nil
            pruneExpiredLocked(now: currentTime)
            return rescheduleExpirationLocked(now: currentTime)
        }()
        taskToCancel?.cancel()
    }
}

enum DriveDragExporter {
    static var defaultExportRootDirectory: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ATProtoDrive", isDirectory: true)
            .appendingPathComponent("DriveDragExports", isDirectory: true)
    }

    static func export(
        drag: DriveDrag,
        coordinator: DriveDragCoordinator = .shared,
        rootDirectory: URL = defaultExportRootDirectory,
        cleanupDelay: Duration? = .seconds(60),
        applyQuarantine: DriveQuarantine.Applier? = nil
    ) async throws -> URL {
        guard let session = coordinator.session(for: drag.token) else {
            throw DriveError.missing
        }
        defer {
            coordinator.removeSession(for: drag.token)
        }
        do {
            let (exportDirectory, exportedURL) = try await exportItems(
                drag.ids,
                from: session.snapshot,
                storage: session.storage,
                rootDirectory: rootDirectory,
                trustOrigin: session.trustOrigin,
                applyQuarantine: applyQuarantine ?? session.applyQuarantine
            )
            if let cleanupDelay {
                scheduleCleanup(of: exportDirectory, after: cleanupDelay)
            }
            return exportedURL
        } catch {
            session.onError?(error)
            throw error
        }
    }

    static func exportItems(
        _ ids: Set<UUID>,
        from snapshot: DriveCatalog,
        storage: any DriveReadable,
        rootDirectory: URL = defaultExportRootDirectory,
        trustOrigin: DriveTrustOrigin = .localPersonal,
        applyQuarantine: DriveQuarantine.Applier = DriveQuarantine.applyAttribute(to:),
        maximumExpandedBytes: Int64 = DriveFormat.maximumExpandedBytes,
        expansionBaselineBytes: Int64 = DriveFormat.expansionBaselineBytes,
        maximumExpansionFactor: Int64 = DriveFormat.maximumExpansionFactor,
        freeSpaceHeadroomBytes: Int64 = DriveFormat.exportFreeSpaceHeadroomBytes,
        availableSpace: @Sendable (URL) throws -> Int64 = DriveFiles.availableVolumeCapacity(at:)
    ) async throws -> (exportDirectory: URL, exportedURL: URL) {
        guard !ids.isEmpty else { throw DriveError.noSelection }
        let subset = try snapshot.projection(of: ids)
        let manager = FileManager.default
        try manager.createDirectory(
            at: rootDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rootDirectory.path)
        let exportDirectory = rootDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(
            at: exportDirectory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        do {
            let exportedURL = try await DriveFiles.export(
                subset,
                from: storage,
                to: exportDirectory,
                trustOrigin: trustOrigin,
                applyQuarantine: applyQuarantine,
                maximumExpandedBytes: maximumExpandedBytes,
                expansionBaselineBytes: expansionBaselineBytes,
                maximumExpansionFactor: maximumExpansionFactor,
                freeSpaceHeadroomBytes: freeSpaceHeadroomBytes,
                availableSpace: availableSpace
            )
            return (exportDirectory, exportedURL)
        } catch {
            try? manager.removeItem(at: exportDirectory)
            throw error
        }
    }

    static func scheduleCleanup(of exportDirectory: URL, after delay: Duration) {
        Task.detached(priority: .utility) {
            try? await Task.sleep(for: delay)
            try? FileManager.default.removeItem(at: exportDirectory)
        }
    }

    static func cleanupStaleExports(
        in rootDirectory: URL = defaultExportRootDirectory,
        olderThan age: TimeInterval = 0,
        now: Date = Date()
    ) {
        let manager = FileManager.default
        guard let entries = try? manager.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey],
            options: []
        ) else { return }
        let cutoff = now.addingTimeInterval(-max(0, age))
        for entry in entries {
            if age > 0 {
                let values = try? entry.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
                let timestamp = values?.contentModificationDate ?? values?.creationDate ?? .distantPast
                guard timestamp <= cutoff else { continue }
            }
            try? manager.removeItem(at: entry)
        }
    }
}

struct DriveDrag: Codable, Transferable, Sendable {
    static let typeIdentifier = "blue.catbird.atprotodrive.move"
    static let pasteboardType = NSPasteboard.PasteboardType(typeIdentifier)

    let windowID: UUID
    let libraryKey: String?
    let driveIdentity: String
    let ids: Set<UUID>
    let token: UUID

    init(
        windowID: UUID,
        libraryKey: String? = nil,
        driveIdentity: String = "",
        ids: Set<UUID>,
        token: UUID = UUID()
    ) {
        self.windowID = windowID
        self.libraryKey = libraryKey
        self.driveIdentity = driveIdentity
        self.ids = ids
        self.token = token
    }

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: Self.typeIdentifier))
        FileRepresentation(exportedContentType: .data) { drag in
            let url = try await DriveDragExporter.export(drag: drag)
            return SentTransferredFile(url)
        }
    }
}

private final class DrivePromiseCompletionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: ((Error?) -> Void)?

    init(_ handler: @escaping (Error?) -> Void) {
        self.handler = handler
    }

    func complete(_ error: Error?) {
        lock.lock()
        let completion = handler
        handler = nil
        lock.unlock()
        completion?(error)
    }
}

private final class DriveFilePromiseDelegate: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
    static let workQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "blue.catbird.atprotodrive.file-promise"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 4
        return queue
    }()

    let item: DriveItem
    let subset: DriveCatalog
    let storage: any DriveReadable
    let trustOrigin: DriveTrustOrigin
    let queue: TransferQueue
    let accountIDs: Set<String>
    weak var browser: DriveBrowser?

    init(
        item: DriveItem,
        subset: DriveCatalog,
        storage: any DriveReadable,
        trustOrigin: DriveTrustOrigin,
        queue: TransferQueue,
        accountIDs: Set<String>,
        browser: DriveBrowser?
    ) {
        self.item = item
        self.subset = subset
        self.storage = storage
        self.trustOrigin = trustOrigin
        self.queue = queue
        self.accountIDs = accountIDs
        self.browser = browser
        super.init()
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        let trimmed = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? (item.isFolder ? "Folder" : "File") : item.name
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        Self.workQueue
    }

    func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        let completion = DrivePromiseCompletionBox(completionHandler)
        let title = "Exporting \(item.name)"
        let subset = self.subset
        let storage = self.storage
        let trustOrigin = self.trustOrigin
        let queue = self.queue
        let accountIDs = self.accountIDs
        let browser = self.browser

        Task { @MainActor in
            let transferID = UUID()
            let exportTask = Task { @MainActor in
                defer {
                    browser?.finishExternalTransfer(transferID)
                }
                do {
                    try await queue.driveOperation(
                        title,
                        accounts: accountIDs,
                        kind: .custom,
                        onStart: { jobID in
                            browser?.updateExternalTransfer(transferID, jobID: jobID)
                        }
                    ) { progress in
                        try await DriveFiles.exportPromise(
                            subset,
                            from: storage,
                            to: url,
                            trustOrigin: trustOrigin,
                            progress: progress
                        )
                    }
                    completion.complete(nil)
                } catch {
                    completion.complete(error)
                }
            }
            _ = browser?.trackExternalTransfer(id: transferID, title: title, task: exportTask)
        }
    }
}

final class DriveFilePromiseProvider: NSFilePromiseProvider {
    private let dragPayloadData: Data?
    // Retain the delegate for the lifetime of the provider (NSFilePromiseProvider holds delegate weakly).
    private let retainedDelegate: any NSFilePromiseProviderDelegate

    init(fileType: String, delegate: any NSFilePromiseProviderDelegate, dragPayloadData: Data?) {
        self.retainedDelegate = delegate
        self.dragPayloadData = dragPayloadData
        // AppKit's init(fileType:delegate:) calls back into self.init(), which traps in a Swift subclass
        // that has its own designated initializer.
        super.init()
        self.fileType = fileType
        self.delegate = delegate
    }

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        var types = super.writableTypes(for: pasteboard)
        if dragPayloadData != nil, !types.contains(DriveDrag.pasteboardType) {
            types.append(DriveDrag.pasteboardType)
        }
        return types
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        if type == DriveDrag.pasteboardType, let dragPayloadData {
            return dragPayloadData
        }
        return super.pasteboardPropertyList(forType: type)
    }

    override func writingOptions(
        forType type: NSPasteboard.PasteboardType,
        pasteboard: NSPasteboard
    ) -> NSPasteboard.WritingOptions {
        if type == DriveDrag.pasteboardType {
            return []
        }
        return super.writingOptions(forType: type, pasteboard: pasteboard)
    }
}

@MainActor
private final class DriveDragMonitor {
    static let shared = DriveDragMonitor()

    private let hosts = NSHashTable<DriveFilePromiseDragHostView>.weakObjects()
    private var monitor: Any?
    private weak var pendingHost: DriveFilePromiseDragHostView?
    private var mouseDownEvent: NSEvent?
    private var mouseDownPoint: NSPoint = .zero

    func register(_ host: DriveFilePromiseDragHostView) {
        hosts.add(host)
        installMonitorIfNeeded()
    }

    func unregister(_ host: DriveFilePromiseDragHostView) {
        hosts.remove(host)
        if pendingHost === host {
            clearPending()
        }
        if hosts.allObjects.isEmpty {
            removeMonitor()
        }
    }

    private func installMonitorIfNeeded() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
            let consumed = MainActor.assumeIsolated {
                self?.handle(event) ?? false
            }
            return consumed ? nil : event
        }
    }

    private func removeMonitor() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        clearPending()
    }

    private func clearPending() {
        pendingHost = nil
        mouseDownEvent = nil
        mouseDownPoint = .zero
    }

    private func handle(_ event: NSEvent) -> Bool {
        switch event.type {
        case .leftMouseDown:
            clearPending()
            guard event.clickCount == 1,
                  let window = event.window,
                  window.sheetParent == nil,
                  window.attachedSheet == nil,
                  !(window.firstResponder is NSTextView) else {
                return false
            }
            for host in hosts.allObjects {
                guard host.window === window,
                      !host.isHiddenOrHasHiddenAncestor,
                      host.canBeginDrag else { continue }
                let localPoint = host.convert(event.locationInWindow, from: nil)
                if host.bounds.contains(localPoint) {
                    pendingHost = host
                    mouseDownEvent = event
                    mouseDownPoint = event.locationInWindow
                    break
                }
            }
            return false

        case .leftMouseDragged:
            guard let host = pendingHost, let downEvent = mouseDownEvent else {
                return false
            }
            let distance = hypot(event.locationInWindow.x - mouseDownPoint.x, event.locationInWindow.y - mouseDownPoint.y)
            guard distance >= 4 else { return false }
            clearPending()
            guard host.window === event.window, host.canBeginDrag else { return false }
            return host.beginDragSession(with: downEvent)

        case .leftMouseUp:
            clearPending()
            return false

        default:
            return false
        }
    }
}

private final class DriveFilePromiseDragHostView: NSView, NSDraggingSource {
    var model: DriveBrowser?
    var item: DriveItem?
    private var activeDragTokens: [ObjectIdentifier: UUID] = [:]

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            DriveDragMonitor.shared.register(self)
        } else {
            DriveDragMonitor.shared.unregister(self)
        }
    }

    @MainActor
    var canBeginDrag: Bool {
        guard let model, let item else { return false }
        return DriveDropPolicy.canDragOut(model.dropState)
            && model.inlineRename == nil
            && !model.hasModalOperation
            && !model.catalog.isTrashed(item)
    }

    @MainActor
    func beginDragSession(with event: NSEvent) -> Bool {
        guard let model, let anchorItem = item, canBeginDrag else { return false }
        let selectedIDs: Set<UUID> = model.selection.contains(anchorItem.id) ? model.selection : [anchorItem.id]
        let dragItems: [DriveItem]
        if let roots = try? model.catalog.roots(of: selectedIDs), !roots.isEmpty {
            dragItems = roots.filter { !model.catalog.isTrashed($0) }
        } else {
            dragItems = [anchorItem]
        }
        guard !dragItems.isEmpty else { return false }

        let dragIDs = Set(dragItems.map(\.id))
        let dragPayload = DriveDragCoordinator.shared.register(
            windowID: model.windowID,
            libraryKey: model.libraryKey,
            driveIdentity: model.driveIdentity,
            ids: dragIDs,
            snapshot: model.catalog,
            storage: model.storage,
            sourceAccounts: model.accounts,
            trustOrigin: model.trustOrigin,
            applyQuarantine: model.quarantineApplier,
            onError: { [weak model] error in
                Task { @MainActor in
                    model?.recordError(DriveBrowser.describe(error), in: .workspace)
                }
            }
        )
        let internalDragData = try? JSONEncoder().encode(dragPayload)
        let accountIDs: Set<String> = model.account.map { [$0.id] } ?? []
        let localOrigin = convert(event.locationInWindow, from: nil)

        var draggingItems: [NSDraggingItem] = []
        for (index, dragItem) in dragItems.enumerated() {
            guard let subset = try? model.catalog.projection(of: [dragItem.id]) else { continue }
            let delegate = DriveFilePromiseDelegate(
                item: dragItem,
                subset: subset,
                storage: model.storage,
                trustOrigin: model.trustOrigin,
                queue: model.queue,
                accountIDs: accountIDs,
                browser: model
            )
            let fileType = dragItem.isFolder ? UTType.folder.identifier : dragItem.contentType.identifier
            let provider = DriveFilePromiseProvider(
                fileType: fileType,
                delegate: delegate,
                dragPayloadData: index == 0 ? internalDragData : nil
            )
            let draggingItem = NSDraggingItem(pasteboardWriter: provider)
            let icon = dragItem.isFolder
                ? NSWorkspace.shared.icon(for: .folder)
                : NSWorkspace.shared.icon(for: dragItem.contentType)
            icon.size = NSSize(width: 32, height: 32)
            let frame = NSRect(
                x: localOrigin.x - 16 + CGFloat(min(index, 3) * 4),
                y: localOrigin.y - 16 - CGFloat(min(index, 3) * 4),
                width: 32,
                height: 32
            )
            draggingItem.setDraggingFrame(frame, contents: icon)
            draggingItems.append(draggingItem)
        }
        guard !draggingItems.isEmpty else {
            DriveDragCoordinator.shared.removeSession(for: dragPayload.token)
            return false
        }

        let session = beginDraggingSession(with: draggingItems, event: event, source: self)
        activeDragTokens[ObjectIdentifier(session)] = dragPayload.token
        session.animatesToStartingPositionsOnCancelOrFail = true
        session.draggingFormation = draggingItems.count > 1 ? .pile : .none
        return true
    }

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        switch context {
        case .withinApplication:
            return model?.readOnly == true ? .copy : [.move, .copy]
        case .outsideApplication:
            return .copy
        @unknown default:
            return .copy
        }
    }

    func draggingSession(
        _ session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        if let token = activeDragTokens.removeValue(forKey: ObjectIdentifier(session)) {
            DriveDragCoordinator.shared.removeSession(for: token)
        }
    }
}

private struct DriveFilePromiseDragBridge: NSViewRepresentable {
    let model: DriveBrowser
    let item: DriveItem

    func makeNSView(context: Context) -> DriveFilePromiseDragHostView {
        let view = DriveFilePromiseDragHostView()
        view.model = model
        view.item = item
        return view
    }

    func updateNSView(_ nsView: DriveFilePromiseDragHostView, context: Context) {
        nsView.model = model
        nsView.item = item
    }
}

enum DriveMarqueeSelection {
    static func rect(from start: CGPoint, to current: CGPoint) -> CGRect {
        CGRect(
            x: min(start.x, current.x),
            y: min(start.y, current.y),
            width: abs(current.x - start.x),
            height: abs(current.y - start.y)
        )
    }

    static func updatedSelection(
        initial: Set<UUID>,
        intersecting: Set<UUID>,
        command: Bool,
        shift: Bool
    ) -> Set<UUID> {
        if command {
            return initial.symmetricDifference(intersecting)
        }
        if shift {
            return initial.union(intersecting)
        }
        return intersecting
    }
}

struct DriveInlineNameField: View {
    let model: DriveBrowser
    let item: DriveItem
    var font: Font = .body
    var alignment: TextAlignment = .leading
    @State private var draft: String
    @State private var didFinish = false
    @FocusState private var isFocused: Bool

    init(model: DriveBrowser, item: DriveItem, font: Font = .body, alignment: TextAlignment = .leading) {
        self.model = model
        self.item = item
        self.font = font
        self.alignment = alignment
        _draft = State(initialValue: item.name)
    }

    var body: some View {
        TextField("Name", text: $draft)
            .textFieldStyle(.plain)
            .font(font)
            .multilineTextAlignment(alignment)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 4))
            .overlay(
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(DriveTheme.systemAccent, lineWidth: 1.5)
            )
            .focused($isFocused)
            .onAppear {
                draft = item.name
                didFinish = false
                isFocused = true
            }
            .onSubmit {
                commit()
            }
            .onExitCommand {
                cancel()
            }
            .onChange(of: isFocused) { oldValue, newValue in
                if oldValue && !newValue && !didFinish {
                    commit()
                }
            }
            .accessibilityLabel("Rename \(item.name)")
    }

    private func commit() {
        guard !didFinish else { return }
        if model.commitInlineRename(for: item, proposedName: draft) {
            didFinish = true
        } else {
            isFocused = true
        }
    }

    private func cancel() {
        didFinish = true
        model.cancelInlineRename()
    }
}

struct DriveStarButton: View {
    let starred: Bool
    let interactive: Bool
    let isContainerHovered: Bool
    var font: Font = .caption
    let action: () -> Void
    @State private var isButtonHovered = false

    var body: some View {
        if interactive {
            let showOutline = !starred && (isContainerHovered || isButtonHovered)
            Button(action: action) {
                Image(systemName: starred ? "star.fill" : "star")
                    .font(font)
                    .foregroundStyle(starred ? DriveTheme.starGold : Color.secondary.opacity(isButtonHovered ? 0.9 : 0.55))
                    .opacity(starred || showOutline ? 1 : 0)
                    .frame(width: 20, height: 20)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .onHover { isButtonHovered = $0 }
            .help(starred ? "Remove from Starred" : "Add to Starred")
            .accessibilityLabel(starred ? "Remove from Starred" : "Add to Starred")
        } else if starred {
            Image(systemName: "star.fill")
                .font(font)
                .foregroundStyle(DriveTheme.starGold)
                .accessibilityLabel("Starred")
        }
    }
}

extension DriveItem {
    /// Used only when the full system description cannot fit in the table.
    var compactKindLabel: String {
        if isFolder { return typeLabel }
        let suffix = fileExtension
        guard (1...8).contains(suffix.utf8.count),
              suffix.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return "File" }
        return suffix.uppercased()
    }

    var displaySize: String { current.map { ByteCountFormatter.string(fromByteCount: $0.size, countStyle: .file) } ?? "—" }

    // File-style formatting already switches to compact KB at 1,000 bytes.
    // Below that threshold use the locale’s narrow byte unit when needed.
    func compactSizeLabel(locale: Locale = .current) -> String {
        guard let size = current?.size, size < 1_000 else { return displaySize }
        return Measurement(value: Double(size), unit: UnitInformationStorage.bytes)
            .formatted(.measurement(width: .narrow, usage: .asProvided).locale(locale))
    }

    var canEditText: Bool {
        !isFolder && (current?.size ?? 0) <= 4 * 1024 * 1024 &&
            (contentType.conforms(to: .plainText) || ["md", "txt", "csv", "json", "log", "yaml", "toml"].contains(fileExtension))
    }
}

struct DriveIcon: View {
    let item: DriveItem
    var size: CGFloat = 24

    var body: some View {
        Group {
            if item.isFolder {
                Image(systemName: "folder.fill")
                    .resizable().scaledToFit()
                    .foregroundStyle(.cyan.gradient)
            } else if item.fileExtension == DriveArchive.fileExtension {
                Image(systemName: "lock.doc.fill")
                    .resizable().scaledToFit().foregroundStyle(.indigo.gradient)
            } else {
                Image(nsImage: NSWorkspace.shared.icon(for: item.contentType))
                    .resizable().scaledToFit()
            }
        }
        .frame(width: size, height: size)
        .accessibilityLabel(item.typeLabel)
    }
}

enum DriveGridRange {
    static func anchor(_ previous: UUID?, selected: Set<UUID>, in items: [DriveItem]) -> UUID? {
        if let previous, selected.contains(previous) { return previous }
        guard !selected.isEmpty else { return nil }
        return items.first(where: { selected.contains($0.id) })?.id
    }

    static func ids(from anchor: UUID, through end: UUID, in items: [DriveItem]) -> Set<UUID>? {
        guard let start = items.firstIndex(where: { $0.id == anchor }),
              let finish = items.firstIndex(where: { $0.id == end }) else { return nil }
        return Set(items[min(start, finish)...max(start, finish)].map(\.id))
    }
}

/// Pure, cycle-safe validation for internal folder and breadcrumb drops.
enum DriveDropValidation {
    static func canMove(_ ids: Set<UUID>, into destination: UUID?, in catalog: DriveCatalog) -> Bool {
        guard !ids.isEmpty else { return false }
        if let destination {
            guard let target = catalog.items[destination],
                  target.isFolder,
                  !catalog.isTrashed(target),
                  !ids.contains(destination)
            else { return false }
            let ancestorIDs = Set(catalog.ancestors(of: target).map(\.id))
            if !ancestorIDs.isDisjoint(with: ids) {
                return false
            }
        }
        return ids.contains { id in
            guard let item = catalog.items[id], !catalog.isTrashed(item) else { return false }
            return item.parent != destination
        }
    }
}

extension DriveBrowser {
    private var acceptsFileCommands: Bool {
        loaded && !hasModalOperation && dialog == nil && comparison == nil && activeLens == nil && preview == nil && inlineRename == nil
    }

    fileprivate var itemToOpen: DriveItem? {
        guard acceptsFileCommands, query.section != .trash, let selected,
              visible.contains(where: { $0.id == selected.id }) else { return nil }
        return selected
    }

    func selectFirstSearchResult() -> UUID? {
        guard acceptsFileCommands, !isSearching, !query.term.isEmpty, let item = visible.first else { return nil }
        selection = [item.id]
        return item.id
    }
}

/// Recheck the window and selection when the menu action actually runs.
@MainActor
struct DriveOpenAction {
    let perform: @MainActor () -> Void

    init?(model: DriveBrowser, session: BrowserSession, open: @escaping @MainActor (DriveItem) -> Void) {
        guard !session.isLocationPickerPresented, let item = model.itemToOpen else { return nil }
        let path = session.path
        perform = {
            guard !session.isLocationPickerPresented, session.path == path, model.itemToOpen == item else { return }
            open(item)
        }
    }
}

private struct DriveTableLayout: Hashable {
    let section: DriveSection
    let showsLocation: Bool
}

extension DriveWorkspace {
    private var revealID: UUID? {
        guard let id = session.path?.driveSelection, model.selection.contains(id) else { return nil }
        return id
    }

    private var revealWindow: NSWindow? {
        guard !searching, model.dialog == nil, model.preview == nil, !session.isLocationPickerPresented,
              NSApp.isActive, !NSWorkspace.shared.isVoiceOverEnabled,
              let window = NSApp.keyWindow, window.isMainWindow, window.attachedSheet == nil,
              !(window.firstResponder is NSTextView) else { return nil }
        return window
    }

    func refreshPasteboardChangeCount() {
        let current = NSPasteboard.general.changeCount
        if pasteboardChangeCount != current {
            pasteboardChangeCount = current
        }
    }

    var itemsArea: some View {
        let items = model.visible
        _ = pasteboardChangeCount
        let openSelection = searching ? nil : DriveOpenAction(model: model, session: session, open: open)
        let isInteractiveCanvas = !(searching || model.inlineRename != nil || model.dialog != nil || model.comparison != nil
            || model.activeLens != nil || model.preview != nil || session.isLocationPickerPresented)
        let fileCommands: DriveFileCommands?
        let viewCommands: DriveViewCommands?
        if !isInteractiveCanvas {
            fileCommands = nil
            viewCommands = nil
        } else {
            let model = self.model
            let session = self.session
            let selected = model.selected
            let mounted = isMountedInFinder
            let eligibility = DriveCommandEligibility.evaluate(
                loaded: model.loaded,
                readOnly: model.readOnly,
                inTrash: model.query.section == .trash,
                canAdd: model.canAdd,
                canDelete: model.canDelete,
                hasModalOperation: model.hasModalOperation,
                selectionCount: model.selection.count,
                singleItemIsFolder: selected?.isFolder ?? false,
                singleItemIsArchive: selected?.fileExtension == DriveArchive.fileExtension,
                canInlineRenameSingle: selected.map { model.canInlineRename($0) } ?? false,
                isMountedInFinder: mounted,
                canPasteFromPasteboard: model.canPasteFromPasteboard(),
                visibleCount: items.count
            )

            fileCommands = DriveFileCommands(
                newFolder: eligibility.canNewFolder ? { @MainActor @Sendable in model.dialog = .newFolder } : nil,
                newFolderWithSelection: eligibility.canNewFolderWithSelection ? { @MainActor @Sendable in
                    model.prepareGroup(model.selection)
                } : nil,
                newTextDocument: eligibility.canNewTextDocument ? { @MainActor @Sendable in
                    model.requestNewTextDocument()
                } : nil,
                duplicate: eligibility.canDuplicate ? { @MainActor @Sendable in model.duplicate() } : nil,
                getInfo: eligibility.canGetInfo ? { @MainActor @Sendable in
                    session.isInspectorPresented.toggle()
                } : nil,
                rename: eligibility.canRename ? { @MainActor @Sendable in
                    if let target = model.selected {
                        model.beginInlineRename(target, surface: .canvas)
                    }
                } : nil,
                quickLook: eligibility.canQuickLook ? { @MainActor @Sendable in
                    if let target = model.selected {
                        _ = model.requestQuickLook(target)
                    }
                } : nil,
                openWithDefaultApp: eligibility.canOpenWithDefaultApp ? { @MainActor @Sendable in
                    if let target = model.selected {
                        openWithDefaultApp(target)
                    }
                } : nil,
                revealInFinder: eligibility.canRevealInFinder ? { @MainActor @Sendable in
                    revealInFinderOrSave(model.selection)
                } : nil,
                revealInFinderTitle: eligibility.revealInFinderTitle,
                copyPath: eligibility.canCopyPath ? { @MainActor @Sendable in
                    copyPath(for: model.selection)
                } : nil,
                copyLink: eligibility.canCopyLink ? { @MainActor @Sendable in
                    copyDeepLink(for: model.selection)
                } : nil,
                moveToTrash: eligibility.canMoveToTrash ? { @MainActor @Sendable in
                    if model.query.section == .trash {
                        model.deletion = .items(model.selection)
                    } else {
                        model.trashOrRestore()
                    }
                } : nil,
                moveToTrashTitle: eligibility.moveToTrashTitle,
                copy: eligibility.canCopy ? { @MainActor @Sendable in
                    _ = model.copySelectionToPasteboard()
                    refreshPasteboardChangeCount()
                } : nil,
                paste: eligibility.canPaste ? { @MainActor @Sendable in
                    _ = model.pasteFromPasteboard()
                    refreshPasteboardChangeCount()
                } : nil,
                selectAll: eligibility.canSelectAll ? { @MainActor @Sendable in
                    let visibleItems = model.visible
                    model.selection = Set(visibleItems.map(\.id))
                    selectionAnchor = visibleItems.first?.id
                    lastSelection = visibleItems.last?.id
                } : nil
            )
            viewCommands = DriveViewCommands(
                isGrid: grid,
                showList: { @MainActor @Sendable in grid = false },
                showGrid: { @MainActor @Sendable in grid = true },
                openGoToFolder: model.loaded && !model.hasModalOperation ? { @MainActor @Sendable in
                    model.dialog = .goToFolder
                } : nil
            )
        }
        return Group {
            if model.query.isCrossWorkspaceSearch {
                if model.crossWorkspaceResults.isEmpty {
                    emptyView
                } else {
                    crossWorkspaceTable(model.crossWorkspaceResults)
                }
            } else if items.isEmpty { emptyView }
            else if grid { tiles(items) }
            else {
                ScrollViewReader { scroll in
                    table(items)
                        .onChange(of: revealID, initial: true) { _, id in
                            if let id { scroll.scrollTo(id) }
                        }
                        .onChange(of: filesFocused) { scrollToSearchResult(scroll) }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(.rect)
        .overlay {
            if dropTarget && DriveDropPolicy.canAcceptCanvasURLDrop(model.dropState) {
                RoundedRectangle(cornerRadius: 12)
                    .fill(.tint.opacity(0.09))
                    .strokeBorder(.tint, style: StrokeStyle(lineWidth: 2, dash: [8]))
                    .padding(8).allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard DriveDropPolicy.canAcceptCanvasURLDrop(model.dropState),
                  !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
            model.importFiles(urls)
            return true
        } isTargeted: { targeted in
            dropTarget = targeted && DriveDropPolicy.canAcceptCanvasURLDrop(model.dropState)
        }
        .focusedValue(\.driveOpen, openSelection)
        .focusedValue(\.driveFileCommands, fileCommands)
        .focusedValue(\.driveViewCommands, viewCommands)
        .onAppear {
            refreshPasteboardChangeCount()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshPasteboardChangeCount()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            refreshPasteboardChangeCount()
        }
        .onDeleteCommand {
            guard !searching, model.inlineRename == nil, !model.readOnly, !model.selection.isEmpty else { return }
            guard model.query.section != .trash else {
                if model.canDelete, !model.hasModalOperation { model.deletion = .items(model.selection) }
                return
            }
            model.trashOrRestore()
        }
        .onKeyPress(.space) {
            guard !searching, model.inlineRename == nil, model.dialog == nil,
                  !(NSApp.keyWindow?.firstResponder is NSTextView),
                  let item = model.selected, !item.isFolder, model.query.section != .trash else { return .ignored }
            if item.fileExtension == DriveArchive.fileExtension {
                model.dialog = .openBackup(item)
                return .handled
            }
            guard model.canQuickLook(item) else { return .ignored }
            return model.requestQuickLook(item) ? .handled : .ignored
        }
        .onKeyPress(.return) {
            guard !searching, model.inlineRename == nil, model.dialog == nil,
                  !(NSApp.keyWindow?.firstResponder is NSTextView) else { return .ignored }
            if model.query.isCrossWorkspaceSearch {
                guard let selectedID = crossWorkspaceSelection,
                      let result = model.crossWorkspaceResults.first(where: { $0.id == selectedID }) else {
                    return .ignored
                }
                openCrossWorkspaceResult(result)
                return .handled
            }
            if let selected = model.selected, model.canInlineRename(selected) {
                model.beginInlineRename(selected, surface: .canvas)
                return .handled
            }
            guard let openSelection else { return .ignored }
            openSelection.perform()
            return .handled
        }
    }

    private func scrollToSearchResult(_ scroll: ScrollViewProxy) {
        if filesFocused, !model.query.term.isEmpty, let item = model.selected {
            scroll.scrollTo(item.id)
        }
    }

    private func openCrossWorkspaceResult(_ result: DriveWorkspaceSearchResult) {
        searching = false
        crossWorkspaceSelection = nil
        session.navigate(to: result.targetPath)
    }

    private struct DriveWorkspaceSearchOrder: SortComparator, Sendable {
        var field: DriveSort
        var order: SortOrder = .forward

        func compare(_ lhs: DriveWorkspaceSearchResult, _ rhs: DriveWorkspaceSearchResult) -> ComparisonResult {
            DriveOrder(field: field, order: order).compare(lhs.item, rhs.item)
        }
    }

    private func crossWorkspaceTable(_ results: [DriveWorkspaceSearchResult]) -> some View {
        let sortOrder = Binding<[DriveWorkspaceSearchOrder]>(
            get: {
                [DriveWorkspaceSearchOrder(field: model.query.sort, order: model.query.ascending ? .forward : .reverse)]
            },
            set: { newOrder in
                guard let first = newOrder.first else { return }
                model.query.sort = first.field
                model.query.ascending = first.order == .forward
            }
        )
        return Table(results, selection: $crossWorkspaceSelection, sortOrder: sortOrder) {
            TableColumn("Name", sortUsing: DriveWorkspaceSearchOrder(field: .name)) { result in
                HStack(spacing: 9) {
                    DriveIcon(item: result.item, size: 26)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(result.item.name)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(result.provenanceSubtitle)
                            .lineLimit(1)
                            .truncationMode(.head)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    if result.matchedByContent {
                        Text("Matches content")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(minHeight: 38)
            }.width(min: 180, ideal: 260)
            TableColumn("Kind", sortUsing: DriveWorkspaceSearchOrder(field: .kind)) { result in
                let label = result.item.typeLabel
                Text(verbatim: label)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(label)
            }.width(min: 70, ideal: 100, max: 220)
            TableColumn("Date modified", sortUsing: DriveWorkspaceSearchOrder(field: .date)) { result in
                let date = result.item.modified
                ViewThatFits(in: .horizontal) {
                    Text(date, format: .dateTime.month(.abbreviated).day().year().hour().minute())
                    Text(date, format: .dateTime.month(.abbreviated).day().year())
                    Text(date, format: .dateTime.month(.twoDigits).day(.twoDigits).year(.twoDigits))
                }
                .lineLimit(1)
                .foregroundStyle(.secondary)
                .help(date.formatted(date: .complete, time: .standard))
            }.width(min: 100, ideal: 135, max: 220)
            TableColumn("Size", sortUsing: DriveWorkspaceSearchOrder(field: .size)) { result in
                let label = result.item.displaySize
                Text(verbatim: label)
                    .monospacedDigit()
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .help(label)
            }.width(min: 60, ideal: 84, max: 124)
        }
        .focused($filesFocused)
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .contextMenu(forSelectionType: String.self) { selected in
            if let id = selected.first,
               let result = results.first(where: { $0.id == id }) {
                Button("Open in \(result.workspace.title)") {
                    openCrossWorkspaceResult(result)
                }
            }
        } primaryAction: { selected in
            if let id = selected.first,
               let result = results.first(where: { $0.id == id }) {
                openCrossWorkspaceResult(result)
            }
        }
    }

    private func table(_ items: [DriveItem]) -> some View {
        @Bindable var model = model
        return Table(items, selection: $model.selection, sortOrder: $model.query.sortOrder) {
            TableColumn("Name", sortUsing: DriveOrder(field: .name)) { item in
                DriveTableNameCell(
                    model: model,
                    item: item,
                    locationPath: model.query.showsLocation ? path(for: item) : nil
                )
            }.width(min: 145, ideal: 210)
            TableColumn("Kind", sortUsing: DriveOrder(field: .kind)) { item in
                let label = model.catalogIndex.typeLabel(for: item)
                ViewThatFits(in: .horizontal) {
                    Text(verbatim: label).fixedSize()
                    Text(verbatim: item.compactKindLabel)
                }
                .foregroundStyle(.secondary).lineLimit(1)
                .help(label)
                .accessibilityLabel(Text(verbatim: label))
            }.width(min: 70, ideal: 100, max: 220)
            TableColumn(model.query.section == .trash ? "Date deleted" : "Date modified", sortUsing: DriveOrder(field: .date)) { item in
                let date = item.trashedAt ?? item.modified
                ViewThatFits(in: .horizontal) {
                    Text(date, format: .dateTime.month(.abbreviated).day().year().hour().minute())
                    Text(date, format: .dateTime.month(.abbreviated).day().year())
                    Text(date, format: .dateTime.month(.twoDigits).day(.twoDigits).year(.twoDigits))
                }
                .lineLimit(1).foregroundStyle(.secondary)
                .help(date.formatted(date: .complete, time: .standard))
            }.width(min: 100, ideal: 135, max: 220)
            TableColumn("Size", sortUsing: DriveOrder(field: .size)) { item in
                let label = item.displaySize
                ViewThatFits(in: .horizontal) {
                    Text(verbatim: label).fixedSize()
                    Text(verbatim: item.compactSizeLabel()).minimumScaleFactor(0.85)
                }
                .monospacedDigit().lineLimit(1).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .help(label)
                .accessibilityLabel(Text(verbatim: label))
            }.width(min: 60, ideal: 84, max: 124)
        }
        // Search adds a second line to file rows. Don't reuse AppKit's measured
        // rows across that transition, or recreate the table for every keystroke.
        .focused($filesFocused)
        .task(id: revealID) {
            // Removing the notice and swapping the search table can take
            // multiple AppKit layout passes. Never reclaim a new responder.
            guard let id = revealID, let window = revealWindow else { return }
            let previous = window.firstResponder
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled, revealID == id, revealWindow === window,
                  window.firstResponder === previous || window.firstResponder === window else { return }
            filesFocused = true
        }
        .id(DriveTableLayout(section: model.query.section, showsLocation: model.query.showsLocation))
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .contextMenu(forSelectionType: UUID.self) { selected in
            if selected.isEmpty { addActions } else { actions(selected) }
        } primaryAction: { selected in
            if selected.count == 1, let id = selected.first, let item = model.catalog.items[id] { open(item) }
        }
    }

    private func tiles(_ items: [DriveItem]) -> some View {
        DriveGridCanvasView(
            model: model,
            items: items,
            searching: searching,
            filesFocused: $filesFocused,
            revealID: revealID,
            hasRevealWindow: { revealWindow != nil },
            lastSelection: $lastSelection,
            selectionAnchor: $selectionAnchor,
            open: open,
            pathForItem: path(for:),
            selectItem: select,
            scrollToSearchResult: scrollToSearchResult,
            contextActions: actions
        )
    }

    private func select(_ item: DriveItem, in items: [DriveItem], extending: Bool, toggling: Bool = false) {
        if toggling {
            if model.selection.insert(item.id).inserted {
                selectionAnchor = item.id
            } else {
                model.selection.remove(item.id)
                selectionAnchor = DriveGridRange.anchor(selectionAnchor, selected: model.selection, in: items)
            }
            lastSelection = selectionAnchor
            return
        }
        if extending, let anchor = DriveGridRange.anchor(selectionAnchor, selected: model.selection, in: items),
           let range = DriveGridRange.ids(from: anchor, through: item.id, in: items) {
            model.selection = range
            selectionAnchor = anchor
        } else {
            model.selection = [item.id]
            selectionAnchor = item.id
        }
        lastSelection = item.id
    }

    private func path(for item: DriveItem) -> String {
        let root = model.teamDrive?.displayTitle ?? (model.readOnly ? "Shared copy" : model.account == nil ? "On My Mac" : "My Drive")
        return model.catalogIndex.locationPath(for: item, root: root)
    }

    private var emptyView: some View {
        let filtered = !model.query.term.isEmpty || model.query.hasFilters
        let section = model.query.section
        let title: String = switch section {
        case .files where model.readOnly: "This shared folder is empty"
        case .files: model.query.folder == nil ? "Bring your files together" : "This folder is empty"
        case .starred: "No starred files"
        case .recent: "No recent files"
        case .trash: "Trash is empty"
        }
        let hint: String = switch section {
        case .files where model.readOnly: "Shared copies include only the files selected by the sender."
        case .files where model.teamDrive != nil:
            "Drop files and folders here to upload them to this Labyrinth-encrypted Team Shared Drive."
        case .files: model.account == nil
            ? "Drop files and folders here, or choose them in Finder. They stay on this Mac."
            : "Drop files and folders here to upload them to your personal Space."
        case .starred: "Choose Add to Starred from a file or folder’s shortcut menu."
        case .recent: "Files you add or change will appear here."
        case .trash: "Items you move here can be restored to their original folders."
        }
        return ContentUnavailableView {
            Label(filtered ? "No matching items" : title, systemImage: filtered ? "magnifyingglass" : section.icon)
        } description: {
            Text(filtered ? "Try another name or broaden your search." : hint)
        } actions: {
            if filtered {
                if model.query.scopedFolder != nil {
                    Button("Search This Workspace") { model.query.searchScope = .thisWorkspace }.buttonStyle(.borderedProminent)
                } else if model.query.searchScope == .thisWorkspace && !model.query.term.isEmpty && model.query.section == .files {
                    Button("Search All Workspaces") { model.query.searchScope = .allWorkspaces }.buttonStyle(.borderedProminent)
                }
                if model.query.hasFilters {
                    Button("Clear Filters") { model.query.clearFilters() }
                } else {
                    Button("Clear Search") { model.clearSearch() }
                }
            } else if model.canAdd {
                let showAccountSignIn = model.account == nil && model.query.folder == nil && model.query.section == .files && accounts.accounts.isEmpty
                VStack(spacing: 10) {
                    if showAccountSignIn {
                        Button("Sign In to ATProto Account") {
                            session.isAddAccountSheetPresented = true
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    HStack {
                        if showAccountSignIn {
                            Button("Choose Files…") { chooseFiles() }
                        } else {
                            Button(model.account == nil ? "Choose Files…" : "Upload Files…") { chooseFiles() }
                                .buttonStyle(.borderedProminent)
                        }
                        Button("New Folder…") { model.dialog = .newFolder }
                        if model.account == nil && model.query.folder == nil {
                            Button("Restore Backup…") { model.dialog = .recover }
                        }
                    }
                }
            }
        }
    }

    var statusBar: some View {
        let visible = model.visible
        let transfers = model.activeTransfers
        return HStack(spacing: 8) {
            if let modal = model.modalBusy {
                ProgressView().controlSize(.small)
                Text(model.waitingLabel ?? modal + "…")
                Button("Cancel") { model.cancel() }.buttonStyle(.link)
            } else {
                if !transfers.isEmpty {
                    let count = transfers.count
                    let pct = model.aggregateTransferProgress.map { Int(($0 * 100).rounded()) }
                    Button {
                        showTransfersPopover.toggle()
                    } label: {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(DriveTheme.systemAccent)
                                .frame(width: 6, height: 6)
                            Text(pct.map { "\(count) \(count == 1 ? "transfer" : "transfers") · \($0)%" }
                                 ?? "\(count) \(count == 1 ? "transfer" : "transfers")")
                                .monospacedDigit()
                                .foregroundStyle(.primary)
                            Image(systemName: showTransfersPopover ? "chevron.down" : "chevron.up")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3)
                        .background(DriveTheme.selectionFill, in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(DriveTheme.systemAccent.opacity(0.35), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .help("Inspect or cancel active transfers")
                    .popover(isPresented: $showTransfersPopover, arrowEdge: .top) {
                        DriveActiveTransfersPopover(model: model)
                    }
                    Divider().frame(height: 14)
                }
                if model.query.isCrossWorkspaceSearch {
                    let count = model.crossWorkspaceResults.count
                    Text("\(count) \(count == 1 ? "item" : "items") across workspaces").monospacedDigit()
                    if model.omittedLockedWorkspaceCount > 0 {
                        let locked = model.omittedLockedWorkspaceCount
                        Text("·  \(locked) locked \(locked == 1 ? "vault" : "vaults") excluded")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    if !compactControls || model.selection.isEmpty {
                        Text("\(visible.count) \(visible.count == 1 ? "item" : "items")").monospacedDigit()
                    }
                    if !model.selection.isEmpty {
                        Text("\(compactControls ? "" : "·  ")\(model.selection.count) selected").monospacedDigit()
                    }
                }
                if let mutation = model.activeMutationLabel {
                    Divider().frame(height: 14)
                    ProgressView().controlSize(.mini)
                    Text(mutation + "…")
                        .lineLimit(1)
                }
                if case .loading(_, let completed, let total) = model.previewState {
                    Divider().frame(height: 14)
                    if let total, total > 0 {
                        ProgressView(value: Double(min(completed, total)), total: Double(total))
                            .frame(width: 72)
                    } else {
                        ProgressView().controlSize(.mini)
                    }
                    Text("Preparing preview…")
                        .lineLimit(1)
                    Button("Cancel") { model.cancelPreview() }.buttonStyle(.link)
                }
                Spacer()
                if model.account != nil && !model.readOnly {
                    Button {
                        if model.activeLens == .vault {
                            closeWorkspaceLens()
                        } else {
                            openWorkspaceLens(.vault)
                        }
                    } label: {
                        if model.isEncrypted {
                            Label("Encrypted", systemImage: "lock.shield.fill")
                                .foregroundStyle(model.activeLens == .vault ? Color.accentColor : Color.green)
                        } else {
                            Label("Encrypt…", systemImage: "lock.open")
                                .foregroundStyle(model.activeLens == .vault ? Color.accentColor : Color.secondary)
                        }
                    }
                    .buttonStyle(.link)
                    .accessibilityAddTraits(model.activeLens == .vault ? [.isSelected] : [])
                    .help(model.isEncrypted ? "Labyrinth end-to-end encryption is active for My Drive" : "Encrypt My Drive end-to-end with Labyrinth")
                    Divider().frame(height: 14)
                    if model.offlineConflict {
                        Button {
                            model.openOfflineConflicts()
                        } label: {
                            let count = model.offlineConflicts.count
                            Label(count > 0 ? "Resolve \(count) \(count == 1 ? "Conflict" : "Conflicts")…" : "Resolve Changes…",
                                  systemImage: "exclamationmark.icloud")
                                .foregroundStyle(.orange)
                        }
                        .buttonStyle(.link)
                    } else if let status = model.offlineStatus {
                        Button {
                            if model.activeLens == .offlineSync {
                                closeWorkspaceLens()
                            } else {
                                openWorkspaceLens(.offlineSync)
                            }
                        } label: {
                            Label(status.pending ? "Changes pending" : "Available offline",
                                  systemImage: status.pending ? "icloud.and.arrow.up" : "checkmark.icloud")
                                .foregroundStyle(model.activeLens == .offlineSync ? Color.accentColor : Color.secondary)
                        }
                        .help("Last synced " + status.lastSync.formatted())
                        .buttonStyle(.link)
                        .accessibilityAddTraits(model.activeLens == .offlineSync ? [.isSelected] : [])
                        Button("Sync Now", systemImage: "arrow.triangle.2.circlepath") { model.sync() }
                            .labelStyle(.iconOnly).buttonStyle(.borderless).help("Sync My Drive")
                    } else {
                        Button {
                            if model.activeLens == .offlineSync {
                                closeWorkspaceLens()
                            } else {
                                openWorkspaceLens(.offlineSync)
                            }
                        } label: {
                            Label("Keep Offline…", systemImage: "icloud.and.arrow.down")
                                .foregroundStyle(model.activeLens == .offlineSync ? Color.accentColor : Color.secondary)
                        }
                        .buttonStyle(.link)
                        .accessibilityAddTraits(model.activeLens == .offlineSync ? [.isSelected] : [])
                    }
                    Divider().frame(height: 14)
                }
                if !model.readOnly && !(model.account == nil && model.library.isSample) {
                    finderStatusControl
                    Divider().frame(height: 14)
                }
                Button {
                    if model.isShowingStorageLens {
                        closeWorkspaceLens()
                    } else {
                        model.showUsage()
                    }
                } label: {
                    Label("Storage", systemImage: model.account == nil ? "internaldrive" : "icloud")
                        .foregroundStyle(model.isShowingStorageLens ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.link)
                .accessibilityAddTraits(model.isShowingStorageLens ? [.isSelected] : [])
                .help(model.isShowingStorageLens
                      ? "Close Storage Lens and return to files"
                      : "Inspect current files, previous versions, and Trash in the Storage Lens")
            }
        }
        .font(.callout).foregroundStyle(.secondary)
        .labelStyle(DriveStatusLabelStyle(compact: compactControls && model.account != nil))
        .padding(.horizontal, 18).frame(height: 34)
        .onChange(of: transfers.isEmpty) { _, empty in
            if empty { showTransfersPopover = false }
        }
    }

    @ViewBuilder
    private var finderStatusControl: some View {
        DriveFinderStatusButton(model: model)
    }

    @ViewBuilder
    var finderApprovalStrip: some View {
        if !model.readOnly && !(model.account == nil && model.library.isSample) && !dismissedFinderApprovalStrip {
            DriveFinderApprovalStrip(
                model: model,
                onboardingMountAttempted: onboardingFinderMountAttempted,
                dismiss: {
                    dismissedFinderApprovalStrip = true
                    onboardingFinderMountAttempted = false
                }
            )
        }
    }
}

private struct DriveActiveTransfersPopover: View {
    let model: DriveBrowser

    var body: some View {
        let transfers = model.activeTransfers
        let aggregatePct = model.aggregateTransferProgress.map { Int(($0 * 100).rounded()) }

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("ACTIVE TRANSFERS")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if let aggregatePct {
                    Text("\(aggregatePct)%")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)

            Divider()

            if transfers.isEmpty {
                Text("No active transfers")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(16)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(transfers) { transfer in
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(spacing: 8) {
                                    Text(transfer.title)
                                        .font(.callout.weight(.medium))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer(minLength: 4)
                                    if let total = transfer.totalBytes, total > 0 {
                                        Text("\(ByteCountFormatter.string(fromByteCount: transfer.bytesCompleted, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    } else if transfer.bytesCompleted > 0 {
                                        Text(ByteCountFormatter.string(fromByteCount: transfer.bytesCompleted, countStyle: .file))
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    Button {
                                        model.cancelTransfer(id: transfer.id)
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(.secondary)
                                            .frame(width: 18, height: 18)
                                            .contentShape(.rect)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Cancel \(transfer.title)")
                                    .accessibilityLabel("Cancel \(transfer.title)")
                                }
                                if let fraction = transfer.fractionCompleted {
                                    ProgressView(value: fraction)
                                        .progressViewStyle(.linear)
                                        .tint(DriveTheme.systemAccent)
                                } else {
                                    ProgressView()
                                        .progressViewStyle(.linear)
                                        .tint(DriveTheme.systemAccent)
                                }
                            }
                        }
                    }
                    .padding(12)
                }
                .frame(maxHeight: 220)
            }

            if transfers.count > 1 {
                Divider()
                HStack {
                    Spacer(minLength: 0)
                    Button("Cancel All") {
                        model.cancelAllTransfers()
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
            }
        }
        .frame(width: 300)
    }
}

private struct DriveDropTargetModifier: ViewModifier {
    let model: DriveBrowser
    let item: DriveItem
    let cornerRadius: CGFloat
    @State private var isInternalTargeted = false
    @State private var isURLTargeted = false

    private var dropState: DriveDropState {
        model.dropState
    }

    private var canDragOut: Bool {
        DriveDropPolicy.canDragOut(dropState)
    }

    private var isFolderDropHighlighted: Bool {
        (isInternalTargeted && DriveDropPolicy.canAcceptInternalDrop(dropState, isFolder: item.isFolder))
            || (isURLTargeted && DriveDropPolicy.canHighlightFolderURLDrop(dropState, isFolder: item.isFolder))
    }

    func body(content: Content) -> some View {
        let draggableContent = content.background {
            if canDragOut {
                DriveFilePromiseDragBridge(model: model, item: item)
            }
        }
        // Only attach folder drop destinations to folders so Finder file drops over
        // regular file rows bubble cleanly to the canvas drop overlay instead of
        // swallowing `isTargeted` with no visual feedback.
        if !item.isFolder {
            draggableContent
        } else {
            draggableContent
                .overlay {
                    if isFolderDropHighlighted {
                        RoundedRectangle(cornerRadius: cornerRadius)
                            .fill(DriveTheme.dropTargetFill)
                            .overlay(
                                RoundedRectangle(cornerRadius: cornerRadius)
                                    .strokeBorder(DriveTheme.systemAccent, lineWidth: 2)
                            )
                            .allowsHitTesting(false)
                    }
                }
                .dropDestination(for: URL.self) { urls, _ in
                    guard !urls.isEmpty, urls.allSatisfy(\.isFileURL),
                          DriveDropPolicy.canAcceptFolderURLDrop(dropState, isFolder: true) else { return false }
                    model.importFiles(urls, intoFolder: item.id, allowFromAnySection: true)
                    return true
                } isTargeted: { targeted in
                    isURLTargeted = targeted && DriveDropPolicy.canHighlightFolderURLDrop(dropState, isFolder: true)
                }
                .dropDestination(for: DriveDrag.self) { payloads, _ in
                    guard DriveDropPolicy.canAcceptInternalDrop(dropState, isFolder: true),
                          let payload = payloads.first else { return false }
                    return DriveDragCoordinator.shared.resolveInternalDrop(payload, into: item.id, on: model)
                } isTargeted: { targeted in
                    isInternalTargeted = targeted && DriveDropPolicy.canAcceptInternalDrop(dropState, isFolder: true)
                }
        }
    }
}

private struct DriveTableNameCell: View {
    let model: DriveBrowser
    let item: DriveItem
    let locationPath: String?
    @State private var isHovered = false

    private var isRenaming: Bool {
        model.inlineRename == DriveInlineRename(itemID: item.id, surface: .canvas)
    }

    private var isSingleSelected: Bool {
        model.selection == [item.id]
    }

    private var canMutate: Bool {
        !model.readOnly && model.query.section != .trash
    }

    var body: some View {
        HStack(spacing: 9) {
            DriveIcon(item: item, size: 26)
            VStack(alignment: .leading, spacing: 1) {
                if isRenaming {
                    DriveInlineNameField(model: model, item: item)
                } else if isSingleSelected && model.canInlineRename(item) {
                    Text(item.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .onTapGesture {
                            model.beginInlineRename(item, surface: .canvas)
                        }
                } else {
                    Text(item.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if let locationPath {
                    HStack(spacing: 6) {
                        Text(locationPath)
                            .lineLimit(1)
                            .truncationMode(.head)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if model.localContentMatchIDs.contains(item.id) {
                            Text("· Matches content")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            Spacer(minLength: 4)
            DriveStarButton(
                starred: item.starred,
                interactive: canMutate,
                isContainerHovered: isHovered,
                font: .caption
            ) {
                model.toggleStar(for: item)
            }
        }
        .padding(.horizontal, 4)
        .contentShape(.rect)
        .frame(minHeight: 38)
        .onHover { isHovered = $0 }
        .modifier(DriveDropTargetModifier(model: model, item: item, cornerRadius: 8))
    }
}

/// Bridges local `DriveThumbnail` with opt-in remote thumbnails (`model.fetchRemoteThumbnails`)
/// so remote drives never download file payloads unless the user explicitly enables previews.
struct DriveAdaptiveThumbnail: View {
    let model: DriveBrowser
    let item: DriveItem
    let size: CGFloat
    @State private var rendered: CGImage?
    @State private var renderedVersionID: UUID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    private struct RemoteRequestID: Hashable {
        let itemID: UUID
        let versionID: UUID?
        let enabled: Bool
    }

    var body: some View {
        if !model.isRemoteOnlyStorage {
            DriveThumbnail(model: model, item: item, size: size)
        } else {
            let enabled = model.allowsAutomaticThumbnails && DriveThumbnails.supports(item)
            let version = enabled ? item.current : nil
            let isMatchingThumbnail = rendered != nil && version != nil && renderedVersionID == version?.id
            let cornerRadius = max(4, min(DriveTheme.Radius.control, size * 0.08))

            Group {
                if let rendered, isMatchingThumbnail {
                    Image(decorative: rendered, scale: 2)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
                        .overlay(
                            RoundedRectangle(cornerRadius: cornerRadius)
                                .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
                        )
                        .frame(maxWidth: size * 1.65, maxHeight: size * 1.24)
                        .accessibilityLabel(item.typeLabel)
                        .transition(reduceMotion ? .identity : .opacity)
                } else {
                    DriveIcon(item: item, size: size)
                }
            }
            .animation(DriveTheme.Motion.quick(reduceMotion: reduceMotion), value: renderedVersionID)
            .task(id: RemoteRequestID(itemID: item.id, versionID: version?.id, enabled: enabled)) {
                guard let version else {
                    rendered = nil
                    renderedVersionID = nil
                    return
                }
                if renderedVersionID != version.id {
                    rendered = nil
                    renderedVersionID = nil
                }
                let thumbnail = try? await model.thumbnailImage(for: item)
                guard !Task.isCancelled else { return }
                rendered = thumbnail
                renderedVersionID = thumbnail == nil ? nil : version.id
            }
        }
    }
}

private struct DriveGridTileView<ContextMenuContent: View>: View {
    let model: DriveBrowser
    let item: DriveItem
    let selected: Bool
    let isSingleSelected: Bool
    let locationPath: String?
    let onOpen: () -> Void
    let onSelect: () -> Void
    @ViewBuilder let contextMenuContent: () -> ContextMenuContent
    @State private var isHovered = false

    private var isRenaming: Bool {
        model.inlineRename == DriveInlineRename(itemID: item.id, surface: .canvas)
    }

    private var canMutate: Bool {
        !model.readOnly && model.query.section != .trash
    }

    var body: some View {
        VStack(spacing: 7) {
            ZStack(alignment: .topTrailing) {
                DriveAdaptiveThumbnail(model: model, item: item, size: 62)
                    .frame(maxWidth: .infinity)
                    .frame(height: 80)
                DriveStarButton(
                    starred: item.starred,
                    interactive: canMutate,
                    isContainerHovered: isHovered,
                    font: .callout
                ) {
                    model.toggleStar(for: item)
                }
            }
            if isRenaming {
                DriveInlineNameField(model: model, item: item, font: .body.weight(.medium), alignment: .center)
            } else if isSingleSelected && model.canInlineRename(item) {
                Text(item.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .fontWeight(.medium)
                    .onTapGesture {
                        model.beginInlineRename(item, surface: .canvas)
                    }
            } else {
                Text(item.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .fontWeight(.medium)
            }
            Text(locationPath ?? (item.isFolder ? "Folder" : item.displaySize))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.head)
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity)
        .padding(12)
        .background(selected ? DriveTheme.selectionFill : DriveTheme.subtleSurfaceFill, in: .rect(cornerRadius: DriveTheme.Radius.tile))
        .overlay(RoundedRectangle(cornerRadius: DriveTheme.Radius.tile).strokeBorder(selected ? DriveTheme.systemAccent : Color.clear))
        .contentShape(.rect)
        .onHover { isHovered = $0 }
        .onTapGesture(count: 2) {
            guard !isRenaming else { return }
            onOpen()
        }
        .onTapGesture {
            guard !isRenaming else { return }
            onSelect()
        }
        .help(locationPath.map { "\($0)  ›  \(item.name)" } ?? item.name)
        .contextMenu { contextMenuContent() }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
        .accessibilityAction { onOpen() }
        .modifier(DriveDropTargetModifier(model: model, item: item, cornerRadius: 12))
    }
}

@MainActor
final class DriveGridTileFrameStore {
    private(set) var frames: [UUID: CGRect] = [:]

    var isEmpty: Bool {
        frames.isEmpty
    }

    func setFrame(_ frame: CGRect, for id: UUID) {
        frames[id] = frame
    }

    func removeFrame(for id: UUID) {
        frames.removeValue(forKey: id)
    }

    func removeAll() {
        frames.removeAll()
    }

    func prune(keeping validIDs: Set<UUID>) {
        guard !frames.isEmpty else { return }
        frames = frames.filter { validIDs.contains($0.key) }
    }

    func intersectingIDs(in rect: CGRect, validIDs: Set<UUID>? = nil) -> Set<UUID> {
        var intersecting = Set<UUID>()
        for (id, frame) in frames where frame.intersects(rect) {
            if let validIDs, !validIDs.contains(id) {
                continue
            }
            intersecting.insert(id)
        }
        return intersecting
    }
}

@MainActor @Observable
final class DriveGridMarqueeState {
    var rect: CGRect?
    @ObservationIgnored var startPoint: CGPoint?
    @ObservationIgnored var initialSelection: Set<UUID> = []
    @ObservationIgnored var didChangeSelection = false

    func beginIfNeeded(at startLocation: CGPoint, initialSelection: Set<UUID>) -> Bool {
        guard startPoint == nil else { return false }
        startPoint = startLocation
        self.initialSelection = initialSelection
        didChangeSelection = false
        return true
    }

    func update(to location: CGPoint) -> CGRect {
        let origin = startPoint ?? location
        let normalized = DriveMarqueeSelection.rect(from: origin, to: location)
        rect = normalized
        return normalized
    }

    func reset() {
        if rect != nil {
            rect = nil
        }
        startPoint = nil
        initialSelection = []
        didChangeSelection = false
    }
}

private struct DriveGridMarqueeOverlayView: View {
    let marqueeState: DriveGridMarqueeState

    var body: some View {
        if let rect = marqueeState.rect {
            Rectangle()
                .fill(DriveTheme.marqueeFill)
                .overlay(
                    Rectangle()
                        .strokeBorder(DriveTheme.systemAccent, lineWidth: 1)
                )
                .frame(width: rect.width, height: rect.height)
                .offset(x: rect.minX, y: rect.minY)
                .allowsHitTesting(false)
        }
    }
}

private struct DriveGridCanvasView<ContextMenuContent: View>: View {
    let model: DriveBrowser
    let items: [DriveItem]
    let searching: Bool
    let filesFocused: FocusState<Bool>.Binding
    let revealID: UUID?
    let hasRevealWindow: () -> Bool
    @Binding var lastSelection: UUID?
    @Binding var selectionAnchor: UUID?
    let open: (DriveItem) -> Void
    let pathForItem: (DriveItem) -> String
    let selectItem: (DriveItem, [DriveItem], Bool, Bool) -> Void
    let scrollToSearchResult: (ScrollViewProxy) -> Void
    @ViewBuilder let contextActions: (Set<UUID>) -> ContextMenuContent

    @State private var frameStore = DriveGridTileFrameStore()
    @State private var marqueeState = DriveGridMarqueeState()

    var body: some View {
        GeometryReader { bounds in
            let columns = max(1, Int((bounds.size.width - 20) / 158))
            let sizing = GridItem(.flexible(minimum: 72, maximum: 226), spacing: 12)
            ScrollViewReader { scroll in
                ScrollView {
                    ZStack(alignment: .topLeading) {
                        Color.clear
                            .frame(minWidth: bounds.size.width, minHeight: bounds.size.height)
                            .contentShape(.rect)
                            .onTapGesture {
                                if model.inlineRename != nil {
                                    model.cancelInlineRename()
                                }
                                let modifiers = NSEvent.modifierFlags
                                if !modifiers.contains(.command) && !modifiers.contains(.shift) {
                                    model.selection = []
                                    lastSelection = nil
                                    selectionAnchor = nil
                                }
                            }

                        LazyVGrid(columns: Array(repeating: sizing, count: columns), spacing: 12) {
                            ForEach(items) { item in
                                let selected = model.selection.contains(item.id)
                                let isSingleSelected = model.selection == [item.id]
                                DriveGridTileView(
                                    model: model,
                                    item: item,
                                    selected: selected,
                                    isSingleSelected: isSingleSelected,
                                    locationPath: model.query.showsLocation ? pathForItem(item) : nil,
                                    onOpen: { open(item) },
                                    onSelect: {
                                        let modifiers = NSEvent.modifierFlags
                                        selectItem(item, items, modifiers.contains(.shift), modifiers.contains(.command))
                                    },
                                    contextMenuContent: {
                                        contextActions(selected ? model.selection : [item.id])
                                    }
                                )
                                .onGeometryChange(for: CGRect.self) { proxy in
                                    proxy.frame(in: .named("driveGridCanvas"))
                                } action: { frame in
                                    frameStore.setFrame(frame, for: item.id)
                                }
                                .onDisappear {
                                    frameStore.removeFrame(for: item.id)
                                }
                                .id(item.id)
                            }
                        }
                        .padding(16)

                        DriveGridMarqueeOverlayView(marqueeState: marqueeState)
                    }
                    .coordinateSpace(name: "driveGridCanvas")
                    .gesture(
                        DragGesture(minimumDistance: 4, coordinateSpace: .named("driveGridCanvas"))
                            .onChanged { value in
                                guard model.inlineRename == nil else {
                                    marqueeState.reset()
                                    return
                                }
                                if marqueeState.beginIfNeeded(at: value.startLocation, initialSelection: model.selection) {
                                    filesFocused.wrappedValue = true
                                }
                                let rect = marqueeState.update(to: value.location)
                                let intersecting = frameStore.intersectingIDs(in: rect)
                                let modifiers = NSEvent.modifierFlags
                                let updated = DriveMarqueeSelection.updatedSelection(
                                    initial: marqueeState.initialSelection,
                                    intersecting: intersecting,
                                    command: modifiers.contains(.command),
                                    shift: modifiers.contains(.shift)
                                )
                                if model.selection != updated {
                                    model.selection = updated
                                    marqueeState.didChangeSelection = true
                                }
                            }
                            .onEnded { _ in
                                let shouldUpdateAnchor = marqueeState.didChangeSelection
                                marqueeState.reset()
                                guard shouldUpdateAnchor else { return }
                                selectionAnchor = DriveGridRange.anchor(selectionAnchor, selected: model.selection, in: items)
                                lastSelection = selectionAnchor
                            }
                    )
                }
                .onChange(of: model.query) {
                    frameStore.removeAll()
                    marqueeState.reset()
                }
                .onChange(of: items) { _, updatedItems in
                    guard !frameStore.isEmpty else { return }
                    frameStore.prune(keeping: Set(updatedItems.map(\.id)))
                }
                .onChange(of: model.inlineRename) { _, rename in
                    if rename != nil {
                        marqueeState.reset()
                    }
                }
                .onChange(of: revealID, initial: true) { _, id in
                    if let id {
                        scroll.scrollTo(id)
                        if hasRevealWindow() { filesFocused.wrappedValue = true }
                    }
                }
                .onChange(of: filesFocused.wrappedValue) { scrollToSearchResult(scroll) }
                .focusable()
                .focused(filesFocused)
                .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow]) { press in
                    guard !searching, model.inlineRename == nil, !items.isEmpty,
                          press.modifiers.intersection([.command, .control, .option]).isEmpty else { return .ignored }
                    let delta = switch press.key {
                    case .leftArrow: -1
                    case .rightArrow: 1
                    case .upArrow: -columns
                    default: columns
                    }
                    let selected = DriveGridRange.anchor(lastSelection, selected: model.selection, in: items)
                    let current = items.firstIndex { $0.id == selected }
                    let next = current.map { min(max(0, $0 + delta), items.count - 1) } ?? 0
                    selectItem(items[next], items, press.modifiers.contains(.shift), false)
                    scroll.scrollTo(items[next].id)
                    return .handled
                }
                .onExitCommand {
                    guard model.inlineRename == nil else { return }
                    model.selection = []
                    lastSelection = nil
                    selectionAnchor = nil
                }
            }
        }
    }
}

private struct DriveStatusLabelStyle: LabelStyle {
    let compact: Bool

    func makeBody(configuration: Configuration) -> some View {
        if compact {
            Label(configuration).labelStyle(.iconOnly)
        } else {
            Label(configuration).labelStyle(.titleAndIcon)
        }
    }
}

private struct DriveFinderStatusButton: View {
    @Bindable var model: DriveBrowser
    @Environment(DriveFinderController.self) private var finderController: DriveFinderController?
    @State private var isPopoverPresented = false

    var body: some View {
        if let finderController, !finderController.isDisabled {
            let teamURI = model.teamDrive?.spaceURI
            let mounted = teamURI.map { finderController.isMounted(forTeamSpaceURI: $0) }
                ?? finderController.isMounted(for: model.account?.id)
            let domainID = teamURI.map { finderController.domainID(forTeamSpaceURI: $0) }
                ?? finderController.domainID(for: model.account?.id)
            let userEnabled = teamURI.map { finderController.isUserEnabled(forTeamSpaceURI: $0) }
                ?? finderController.isUserEnabled(for: model.account?.id)
            let needsEnable = mounted && finderController.registeredDomainIDs.contains(domainID) && !userEnabled
            let status = teamURI.flatMap { finderController.status(forTeamSpaceURI: $0) }
                ?? finderController.status(for: model.account?.id)
            let isPaused = model.account != nil && finderController.isPaused(accountDID: model.account?.id)
            let syncState: DriveSyncHealthState? = isPaused ? .paused : status?.state
            let pendingCount = status?.pendingChangesCount ?? 0

            HStack(spacing: 6) {
                if needsEnable {
                    Button {
                        isPopoverPresented.toggle()
                    } label: {
                        Label("Enable in Settings…", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                    .buttonStyle(.link)
                    .help("Enable ATProtoDrive under System Settings → Login Items & Extensions → File Providers")
                } else if mounted {
                    Button {
                        isPopoverPresented.toggle()
                    } label: {
                        Label(syncStateLabel(syncState, pendingCount: pendingCount), systemImage: syncState?.systemImage ?? "folder.badge.gearshape")
                            .monospacedDigit()
                            .foregroundStyle(statusButtonColor(for: syncState))
                    }
                    .buttonStyle(.link)
                    .help("Inspect Finder sync status and pending files")

                    Button("Open in Finder", systemImage: "folder") {
                        Task { await finderController.openInFinder(domainID: domainID) }
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Open this drive in Finder")
                } else {
                    Button("Show in Finder…", systemImage: "folder.badge.plus") {
                        isPopoverPresented.toggle()
                    }
                    .buttonStyle(.link)
                    .help("Mount this drive in Finder’s sidebar")
                }
            }
            .popover(isPresented: $isPopoverPresented, arrowEdge: .top) {
                DriveFinderStatusPopover(model: model) {
                    isPopoverPresented = false
                }
            }
        }
    }

    private func syncStateLabel(_ state: DriveSyncHealthState?, pendingCount: Int) -> String {
        switch state {
        case .conflict: "Conflict"
        case .vaultLocked: "Unlock needed"
        case .authRequired: "Sign in needed"
        case .pendingUpload:
            pendingCount > 0 ? "Pending · \(pendingCount)" : "Pending"
        case .syncing:
            pendingCount > 0 ? "Syncing · \(pendingCount) pending" : "Syncing"
        case .limited: "Waiting for server"
        case .paused: "Sync paused"
        case .offline: "Offline"
        case .error: "Sync error"
        case .upToDate, .none: "In Finder"
        }
    }

    private func statusButtonColor(for state: DriveSyncHealthState?) -> Color {
        switch state {
        case .conflict, .vaultLocked, .authRequired: .orange
        case .error: .red
        case .syncing, .pendingUpload: .accentColor
        case .upToDate, .offline, .limited, .paused, .none: .secondary
        }
    }
}

/// Pure presentation state for `DriveFinderApprovalStrip` so macOS File Provider and Login Items
/// approval banners remain unit-testable without instantiating live system extensions.
struct DriveFinderApprovalStripState: Equatable, Sendable {
    let message: String
    let showExtensionsSettings: Bool
    let showLoginItemsSettings: Bool
    let showRegisterHelper: Bool

    nonisolated static func resolve(
        isControllerDisabled: Bool,
        isMounted: Bool,
        isRegistered: Bool,
        isUserEnabled: Bool,
        hasAccount: Bool,
        needsLoginItemsApproval: Bool,
        needsHelperRegistration: Bool,
        onboardingMountAttempted: Bool,
        lastError: String?
    ) -> DriveFinderApprovalStripState? {
        guard !isControllerDisabled else { return nil }
        let needsExtensionApproval = isMounted && isRegistered && !isUserEnabled
        let needsLoginApproval = isMounted && hasAccount && needsLoginItemsApproval
        let trimmedError = onboardingMountAttempted
            ? lastError?.trimmingCharacters(in: .whitespacesAndNewlines)
            : nil
        let mountError = (trimmedError?.isEmpty == false) ? trimmedError : nil
        let showHelperRegistration = onboardingMountAttempted && hasAccount && needsHelperRegistration

        guard needsExtensionApproval || needsLoginApproval || showHelperRegistration || mountError != nil else {
            return nil
        }

        let message: String
        if needsExtensionApproval && needsLoginApproval {
            message = "Approve ATProtoDrive in File Providers and Login Items in System Settings to finish Finder setup."
        } else if needsExtensionApproval {
            message = "Enable ATProtoDrive in System Settings → Login Items & Extensions → File Providers to show this drive in Finder."
        } else if needsLoginApproval {
            message = "Allow ATProtoDrive in Login Items so My Drive keeps syncing when the app is closed."
        } else if let mountError {
            message = mountError
        } else {
            message = "Background sync helper is not registered yet."
        }

        return DriveFinderApprovalStripState(
            message: message,
            showExtensionsSettings: needsExtensionApproval,
            showLoginItemsSettings: needsLoginApproval,
            showRegisterHelper: showHelperRegistration && !needsLoginApproval
        )
    }
}

private struct DriveFinderApprovalStrip: View {
    @Bindable var model: DriveBrowser
    let onboardingMountAttempted: Bool
    let dismiss: () -> Void
    @Environment(DriveFinderController.self) private var finderController: DriveFinderController?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        if let finderController {
            let teamURI = model.teamDrive?.spaceURI
            let domainID = teamURI.map { finderController.domainID(forTeamSpaceURI: $0) }
                ?? finderController.domainID(for: model.account?.id)
            let isMounted = teamURI.map { finderController.isMounted(forTeamSpaceURI: $0) }
                ?? finderController.isMounted(for: model.account?.id)
            let isUserEnabled = teamURI.map { finderController.isUserEnabled(forTeamSpaceURI: $0) }
                ?? finderController.isUserEnabled(for: model.account?.id)

            if let stripState = DriveFinderApprovalStripState.resolve(
                isControllerDisabled: finderController.isDisabled,
                isMounted: isMounted,
                isRegistered: finderController.registeredDomainIDs.contains(domainID),
                isUserEnabled: isUserEnabled,
                hasAccount: model.account != nil,
                needsLoginItemsApproval: finderController.needsLoginItemsApproval,
                needsHelperRegistration: finderController.needsHelperRegistration,
                onboardingMountAttempted: onboardingMountAttempted,
                lastError: finderController.lastError
            ) {
                VStack(spacing: 0) {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(DriveTheme.conflictAmber)
                            .accessibilityHidden(true)
                        Text(stripState.message)
                            .font(.callout)
                            .lineLimit(2)
                        Spacer(minLength: 0)
                        if stripState.showExtensionsSettings {
                            Button("Open Extensions Settings…") {
                                finderController.openExtensionsSettings()
                            }
                            .controlSize(.small)
                            .fixedSize()
                        }
                        if stripState.showLoginItemsSettings {
                            Button("Open Login Items…") {
                                finderController.openLoginItemsSettings()
                            }
                            .controlSize(.small)
                            .fixedSize()
                        }
                        if stripState.showRegisterHelper {
                            Button("Register Helper") {
                                Task { await finderController.retryRegisterBackgroundAgent() }
                            }
                            .controlSize(.small)
                            .fixedSize()
                        }
                        Button("Dismiss", systemImage: "xmark", action: dismiss)
                            .labelStyle(.iconOnly)
                            .buttonStyle(.plain)
                            .help("Dismiss Finder setup notice")
                            .accessibilityLabel("Dismiss Finder setup notice")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(DriveTheme.recessedFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))
                    DriveHairline(.horizontal)
                }
            }
        }
    }
}
