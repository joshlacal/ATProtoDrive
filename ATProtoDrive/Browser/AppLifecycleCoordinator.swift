//
//  AppLifecycleCoordinator.swift
//  ATProtoDrive
//

import AppKit
import DriveCore
import Observation
import SwiftUI

public enum WindowCloseDecision: Equatable, Sendable {
    case saveAndClose
    case discardAndClose
    case keepEditing
}

public enum AppQuitDecision: Equatable, Sendable {
    case saveAndQuit
    case discardAndQuit
    case cancel
}

public struct WindowClosePromptContext: Equatable, Sendable {
    public let windowID: UUID
    public let documentName: String
    public let canSave: Bool

    public init(windowID: UUID, documentName: String, canSave: Bool) {
        self.windowID = windowID
        self.documentName = documentName
        self.canSave = canSave
    }
}

public struct AppQuitPromptContext: Equatable, Sendable {
    public let dirtyDraftNames: [String]
    public let activeTransferCount: Int
    public let canSaveAllDrafts: Bool

    public init(
        dirtyDraftNames: [String],
        activeTransferCount: Int,
        canSaveAllDrafts: Bool
    ) {
        self.dirtyDraftNames = dirtyDraftNames
        self.activeTransferCount = activeTransferCount
        self.canSaveAllDrafts = canSaveAllDrafts
    }
}

@MainActor
public protocol AppLifecyclePromptPresenting: AnyObject {
    func presentWindowClosePrompt(
        context: WindowClosePromptContext,
        for window: NSWindow?
    ) async -> WindowCloseDecision

    func presentAppQuitPrompt(
        context: AppQuitPromptContext
    ) async -> AppQuitDecision
}

@MainActor
public final class NativeAppLifecyclePromptPresenter: AppLifecyclePromptPresenting {
    public init() {}

    public func presentWindowClosePrompt(
        context: WindowClosePromptContext,
        for window: NSWindow?
    ) async -> WindowCloseDecision {
        let alert = NSAlert()
        alert.alertStyle = .warning
        if context.canSave {
            alert.messageText = "Do you want to save the changes made to “\(context.documentName)”?"
            alert.informativeText = "Your changes will be lost if you don’t save them."
            alert.addButton(withTitle: "Save and Close")
            let keepEditing = alert.addButton(withTitle: "Keep Editing")
            keepEditing.keyEquivalent = "\u{1b}"
            let discard = alert.addButton(withTitle: "Discard and Close")
            discard.hasDestructiveAction = true
        } else {
            alert.messageText = "Discard unsaved changes in “\(context.documentName)”?"
            alert.informativeText = "This draft cannot be saved right now. Your changes will be lost if you close the window."
            let keepEditing = alert.addButton(withTitle: "Keep Editing")
            keepEditing.keyEquivalent = "\u{1b}"
            let discard = alert.addButton(withTitle: "Discard and Close")
            discard.hasDestructiveAction = true
        }

        let response: NSApplication.ModalResponse
        if let window {
            response = await withCheckedContinuation { continuation in
                alert.beginSheetModal(for: window) { modalResponse in
                    continuation.resume(returning: modalResponse)
                }
            }
        } else {
            NSApp.activate(ignoringOtherApps: true)
            response = alert.runModal()
        }

        if context.canSave {
            switch response {
            case .alertFirstButtonReturn:
                return .saveAndClose
            case .alertThirdButtonReturn:
                return .discardAndClose
            default:
                return .keepEditing
            }
        } else {
            switch response {
            case .alertSecondButtonReturn:
                return .discardAndClose
            default:
                return .keepEditing
            }
        }
    }

    public func presentAppQuitPrompt(
        context: AppQuitPromptContext
    ) async -> AppQuitDecision {
        NSApp.activate(ignoringOtherApps: true)

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = Self.quitMessageText(for: context)
        alert.informativeText = Self.quitInformativeText(for: context)

        let offersSaveAndQuit = !context.dirtyDraftNames.isEmpty && context.canSaveAllDrafts
        if offersSaveAndQuit {
            alert.addButton(withTitle: "Save and Quit")
            let cancel = alert.addButton(withTitle: "Cancel")
            cancel.keyEquivalent = "\u{1b}"
            let discard = alert.addButton(withTitle: "Discard and Quit")
            discard.hasDestructiveAction = true
        } else {
            let cancel = alert.addButton(withTitle: "Cancel")
            cancel.keyEquivalent = "\u{1b}"
            let destructiveTitle = context.dirtyDraftNames.isEmpty ? "Quit Anyway" : "Discard and Quit"
            let quit = alert.addButton(withTitle: destructiveTitle)
            quit.hasDestructiveAction = true
        }

        let response = alert.runModal()
        if offersSaveAndQuit {
            switch response {
            case .alertFirstButtonReturn:
                return .saveAndQuit
            case .alertThirdButtonReturn:
                return .discardAndQuit
            default:
                return .cancel
            }
        } else {
            switch response {
            case .alertSecondButtonReturn:
                return .discardAndQuit
            default:
                return .cancel
            }
        }
    }

    static func quitMessageText(for context: AppQuitPromptContext) -> String {
        let draftCount = context.dirtyDraftNames.count
        let transferCount = context.activeTransferCount
        if draftCount > 0 && transferCount > 0 {
            return "Quit ATProtoDrive with unsaved changes and active transfers?"
        }
        if draftCount == 1, let name = context.dirtyDraftNames.first {
            return "You have unsaved changes in “\(name)”."
        }
        if draftCount > 1 {
            return "You have \(draftCount) unsaved drafts."
        }
        if transferCount == 1 {
            return "1 transfer is still in progress."
        }
        return "\(transferCount) transfers are still in progress."
    }

    static func quitInformativeText(for context: AppQuitPromptContext) -> String {
        var sections: [String] = []
        if !context.dirtyDraftNames.isEmpty {
            let maxListed = 5
            let listed = context.dirtyDraftNames.prefix(maxListed).map { "• \($0)" }
            var draftBlock = "Unsaved drafts:\n" + listed.joined(separator: "\n")
            if context.dirtyDraftNames.count > maxListed {
                draftBlock += "\n• and \(context.dirtyDraftNames.count - maxListed) more"
            }
            sections.append(draftBlock)
        }
        if context.activeTransferCount > 0 {
            let transferLabel = context.activeTransferCount == 1
                ? "1 active transfer will be interrupted."
                : "\(context.activeTransferCount) active transfers will be interrupted."
            sections.append("\(transferLabel) Interrupted transfers can be retried after relaunch.")
        }
        return sections.joined(separator: "\n\n")
    }
}

/// Centralized macOS window-close and app-termination coordinator.
///
/// Tracks open `BrowserSession` windows across `WindowGroup(id: "main")` scenes,
/// coordinates dirty-editor close sheets and consolidated app-quit prompts, and
/// flushes `TransferQueue` persistence before allowing termination.
@MainActor
@Observable
public final class AppLifecycleCoordinator {
    private struct RegisteredWindow {
        let id: UUID
        weak var session: BrowserSession?
        weak var window: NSWindow?
        var isBypassingCloseGuard = false
        var isHandlingClosePrompt = false
        var onProgrammaticClose: (@MainActor () -> Void)?
    }

    private struct DirtyWindowEntry {
        let windowID: UUID
        let descriptor: BrowserSession.DirtyEditorDescriptor
    }

    @ObservationIgnored private var windows: [UUID: RegisteredWindow] = [:]
    @ObservationIgnored private var windowOrder: [UUID] = []
    @ObservationIgnored private weak var transferQueue: TransferQueue?
    @ObservationIgnored private let promptPresenter: any AppLifecyclePromptPresenting
    @ObservationIgnored private let shouldBypassModalPrompts: @MainActor () -> Bool
    @ObservationIgnored private let activeTransferCountOverride: (@MainActor () -> Int)?
    @ObservationIgnored private let flushPersistenceOverride: (@MainActor @Sendable () async -> Void)?
    @ObservationIgnored private let flushTimeout: Duration

    public private(set) var isTerminating = false

    public var registeredWindowCount: Int {
        pruneDeadWindows()
        return windows.count
    }

    public init(
        promptPresenter: (any AppLifecyclePromptPresenting)? = nil,
        bypassModalPrompts: Bool? = nil,
        activeTransferCountProvider: (@MainActor () -> Int)? = nil,
        flushPersistenceHandler: (@MainActor @Sendable () async -> Void)? = nil,
        flushTimeout: Duration = .seconds(3)
    ) {
        self.promptPresenter = promptPresenter ?? NativeAppLifecyclePromptPresenter()
        if let bypassModalPrompts {
            self.shouldBypassModalPrompts = { bypassModalPrompts }
        } else if promptPresenter != nil {
            // Injected presenters (e.g. unit tests) should always run unless explicitly bypassed.
            self.shouldBypassModalPrompts = { false }
        } else {
            self.shouldBypassModalPrompts = Self.defaultShouldBypassModalPrompts
        }
        self.activeTransferCountOverride = activeTransferCountProvider
        self.flushPersistenceOverride = flushPersistenceHandler
        self.flushTimeout = flushTimeout
    }

    private static func defaultShouldBypassModalPrompts() -> Bool {
        if DriveSharedContainer.isTestingEnvironment() {
            return true
        }
        #if DEBUG
        if ProcessInfo.processInfo.environment["ATPROTODRIVE_FIXTURE_MODE"] != nil {
            return true
        }
        #endif
        return false
    }

    public func attachTransferQueue(_ queue: TransferQueue) {
        transferQueue = queue
    }

    public func registerWindow(
        session: BrowserSession,
        window: NSWindow? = nil,
        onProgrammaticClose: (@MainActor () -> Void)? = nil
    ) {
        let id = session.windowID
        if var existing = windows[id] {
            existing.session = session
            if let window {
                existing.window = window
            }
            if let onProgrammaticClose {
                existing.onProgrammaticClose = onProgrammaticClose
            }
            windows[id] = existing
        } else {
            windows[id] = RegisteredWindow(
                id: id,
                session: session,
                window: window,
                onProgrammaticClose: onProgrammaticClose
            )
            windowOrder.append(id)
        }
    }

    public func attachWindow(_ window: NSWindow, for session: BrowserSession) {
        registerWindow(session: session, window: window)
    }

    public func detachWindow(_ window: NSWindow, for windowID: UUID) {
        guard var entry = windows[windowID] else { return }
        if entry.window === window {
            entry.window = nil
            windows[windowID] = entry
        }
    }

    public func unregisterWindow(id: UUID) {
        windows.removeValue(forKey: id)
        windowOrder.removeAll { $0 == id }
    }

    public func dirtyDraftNames() -> [String] {
        collectDirtyEditors().map(\.descriptor.displayName)
    }

    /// Evaluates whether a registered window should close immediately.
    ///
    /// Returns `true` immediately for clean windows or confirmed programmatic closes.
    /// For dirty windows, returns `false` and presents a window-attached confirmation sheet.
    public func handleWindowShouldClose(windowID: UUID) -> Bool {
        pruneDeadWindows()
        guard let entry = windows[windowID], let session = entry.session else {
            return true
        }
        if entry.isBypassingCloseGuard {
            windows[windowID]?.isBypassingCloseGuard = false
            return true
        }
        guard let dirty = session.activeDirtyEditor else {
            return true
        }
        if shouldBypassModalPrompts() {
            return true
        }
        if entry.isHandlingClosePrompt || isTerminating {
            return false
        }

        windows[windowID]?.isHandlingClosePrompt = true
        let context = WindowClosePromptContext(
            windowID: windowID,
            documentName: dirty.displayName,
            canSave: dirty.canSave
        )
        let targetWindow = entry.window
        Task { @MainActor [weak self] in
            await self?.runWindowCloseFlow(
                windowID: windowID,
                context: context,
                targetWindow: targetWindow
            )
        }
        return false
    }

    /// Evaluates whether the application should terminate immediately.
    ///
    /// Returns `.terminateNow` when all open windows are clean and `TransferQueue.activeCount == 0`.
    /// Otherwise returns `.terminateLater`, presents one consolidated prompt, performs any requested
    /// saves, flushes `TransferQueue` persistence with a bounded timeout, and invokes `reply`.
    public func handleApplicationShouldTerminate(
        reply: @escaping @MainActor (Bool) -> Void
    ) -> NSApplication.TerminateReply {
        pruneDeadWindows()
        if isTerminating {
            return .terminateLater
        }

        let dirtyEntries = collectDirtyEditors()
        let activeTransfers = currentActiveTransferCount()

        if dirtyEntries.isEmpty && activeTransfers == 0 {
            return .terminateNow
        }

        if shouldBypassModalPrompts() {
            return .terminateNow
        }

        isTerminating = true
        let context = AppQuitPromptContext(
            dirtyDraftNames: dirtyEntries.map(\.descriptor.displayName),
            activeTransferCount: activeTransfers,
            canSaveAllDrafts: !dirtyEntries.isEmpty && dirtyEntries.allSatisfy(\.descriptor.canSave)
        )
        Task { @MainActor [weak self] in
            await self?.runTerminationFlow(context: context, reply: reply)
        }
        return .terminateLater
    }

    private func runWindowCloseFlow(
        windowID: UUID,
        context: WindowClosePromptContext,
        targetWindow: NSWindow?
    ) async {
        defer {
            windows[windowID]?.isHandlingClosePrompt = false
        }

        let decision = await promptPresenter.presentWindowClosePrompt(
            context: context,
            for: targetWindow
        )

        switch decision {
        case .keepEditing:
            return

        case .discardAndClose:
            windows[windowID]?.session?.activeDirtyEditor?.discard()
            performBypassedClose(windowID: windowID)

        case .saveAndClose:
            guard let editor = windows[windowID]?.session?.activeDirtyEditor else {
                performBypassedClose(windowID: windowID)
                return
            }
            guard editor.canSave else { return }
            let saved = await editor.save()
            if saved, windows[windowID]?.session?.activeDirtyEditor == nil {
                performBypassedClose(windowID: windowID)
            }
        }
    }

    private func runTerminationFlow(
        context: AppQuitPromptContext,
        reply: @escaping @MainActor (Bool) -> Void
    ) async {
        defer {
            isTerminating = false
        }

        let decision = await promptPresenter.presentAppQuitPrompt(context: context)
        switch decision {
        case .cancel:
            reply(false)

        case .discardAndQuit:
            for entry in collectDirtyEditors() {
                entry.descriptor.discard()
            }
            await flushTransfersWithTimeout()
            reply(true)

        case .saveAndQuit:
            let dirtyEntries = collectDirtyEditors()
            for entry in dirtyEntries {
                guard entry.descriptor.canSave else {
                    reply(false)
                    return
                }
                let saved = await entry.descriptor.save()
                if !saved {
                    reply(false)
                    return
                }
            }
            if !collectDirtyEditors().isEmpty {
                reply(false)
                return
            }
            await flushTransfersWithTimeout()
            reply(true)
        }
    }

    private func performBypassedClose(windowID: UUID) {
        guard var entry = windows[windowID] else { return }
        entry.isBypassingCloseGuard = true
        windows[windowID] = entry
        if let customClose = entry.onProgrammaticClose {
            customClose()
        } else {
            entry.window?.close()
        }
        windows[windowID]?.isBypassingCloseGuard = false
    }

    private func currentActiveTransferCount() -> Int {
        if let activeTransferCountOverride {
            return activeTransferCountOverride()
        }
        return transferQueue?.activeCount ?? 0
    }

    private func flushTransfersWithTimeout() async {
        let flushAction: (@MainActor @Sendable () async -> Void)?
        if let flushPersistenceOverride {
            flushAction = flushPersistenceOverride
        } else if let queue = transferQueue {
            flushAction = { [weak queue] in
                await queue?.flushPersistence()
            }
        } else {
            flushAction = nil
        }

        guard let flushAction else { return }
        let timeout = flushTimeout
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await flushAction()
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
            }
            _ = await group.next()
            group.cancelAll()
        }
    }

    private func collectDirtyEditors() -> [DirtyWindowEntry] {
        pruneDeadWindows()
        var result: [DirtyWindowEntry] = []
        for id in windowOrder {
            guard let session = windows[id]?.session,
                  let descriptor = session.activeDirtyEditor else {
                continue
            }
            result.append(DirtyWindowEntry(windowID: id, descriptor: descriptor))
        }
        return result
    }

    private func pruneDeadWindows() {
        var deadIDs: [UUID] = []
        for (id, entry) in windows where entry.session == nil {
            deadIDs.append(id)
        }
        guard !deadIDs.isEmpty else { return }
        for id in deadIDs {
            windows.removeValue(forKey: id)
        }
        let deadSet = Set(deadIDs)
        windowOrder.removeAll { deadSet.contains($0) }
    }
}

/// Forwarding `NSWindowDelegate` proxy that preserves SwiftUI's internal window delegate
/// while intercepting `windowShouldClose(_:)`.
final class ForwardingWindowDelegateProxy: NSObject, NSWindowDelegate {
    nonisolated(unsafe) weak var originalDelegate: (any NSWindowDelegate)?
    @MainActor var shouldCloseHandler: (@MainActor () -> Bool)?

    @MainActor
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if let shouldCloseHandler, !shouldCloseHandler() {
            return false
        }
        if let originalDelegate,
           originalDelegate.responds(to: #selector(NSWindowDelegate.windowShouldClose(_:))) {
            return originalDelegate.windowShouldClose?(sender) ?? true
        }
        return true
    }

    override func responds(to aSelector: Selector!) -> Bool {
        if aSelector == #selector(NSWindowDelegate.windowShouldClose(_:)) {
            return true
        }
        if super.responds(to: aSelector) {
            return true
        }
        return originalDelegate?.responds(to: aSelector) ?? false
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if let originalDelegate, originalDelegate.responds(to: aSelector) {
            return originalDelegate
        }
        return super.forwardingTarget(for: aSelector)
    }
}

/// Window-root `NSViewRepresentable` bridge synchronizing `NSWindow.isDocumentEdited`
/// and installing a forwarding `NSWindowDelegate` proxy for close interception.
struct WindowLifecycleBridge: NSViewRepresentable {
    let session: BrowserSession
    let isDocumentEdited: Bool
    let coordinator: AppLifecycleCoordinator

    func makeNSView(context: Context) -> WindowLifecycleAnchorNSView {
        let view = WindowLifecycleAnchorNSView()
        view.configure(
            session: session,
            isDocumentEdited: isDocumentEdited,
            coordinator: coordinator
        )
        return view
    }

    func updateNSView(_ nsView: WindowLifecycleAnchorNSView, context: Context) {
        nsView.configure(
            session: session,
            isDocumentEdited: isDocumentEdited,
            coordinator: coordinator
        )
        nsView.applyToWindow()
    }

    static func dismantleNSView(_ nsView: WindowLifecycleAnchorNSView, coordinator: ()) {
        nsView.teardown()
    }
}

final class WindowLifecycleAnchorNSView: NSView {
    private weak var session: BrowserSession?
    private weak var coordinator: AppLifecycleCoordinator?
    private weak var attachedWindow: NSWindow?
    private var desiredDocumentEdited = false
    let delegateProxy = ForwardingWindowDelegateProxy()

    func configure(
        session: BrowserSession,
        isDocumentEdited: Bool,
        coordinator: AppLifecycleCoordinator
    ) {
        self.session = session
        self.desiredDocumentEdited = isDocumentEdited
        self.coordinator = coordinator
        let windowID = session.windowID
        delegateProxy.shouldCloseHandler = { [weak coordinator] in
            guard let coordinator else { return true }
            return coordinator.handleWindowShouldClose(windowID: windowID)
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            detachFromCurrentWindow()
        } else if let current = attachedWindow, current !== newWindow {
            detachFromCurrentWindow()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            applyToWindow()
        }
    }

    func applyToWindow() {
        guard let window else { return }
        if attachedWindow !== window {
            if attachedWindow != nil {
                detachFromCurrentWindow()
            }
            attachedWindow = window
            if let session {
                coordinator?.attachWindow(window, for: session)
            }
        }
        installDelegateProxyIfNeeded(on: window)
        if window.isDocumentEdited != desiredDocumentEdited {
            window.isDocumentEdited = desiredDocumentEdited
        }
    }

    func teardown() {
        detachFromCurrentWindow()
        delegateProxy.shouldCloseHandler = nil
        session = nil
        coordinator = nil
    }

    private func installDelegateProxyIfNeeded(on window: NSWindow) {
        guard window.delegate !== delegateProxy else { return }
        if let existingProxy = window.delegate as? ForwardingWindowDelegateProxy {
            delegateProxy.originalDelegate = existingProxy.originalDelegate
        } else {
            delegateProxy.originalDelegate = window.delegate
        }
        window.delegate = delegateProxy
    }

    private func detachFromCurrentWindow() {
        guard let targetWindow = window ?? attachedWindow else {
            attachedWindow = nil
            return
        }
        if targetWindow.delegate === delegateProxy {
            targetWindow.delegate = delegateProxy.originalDelegate
        }
        delegateProxy.originalDelegate = nil
        if targetWindow.isDocumentEdited {
            targetWindow.isDocumentEdited = false
        }
        if let windowID = session?.windowID {
            coordinator?.detachWindow(targetWindow, for: windowID)
        }
        attachedWindow = nil
    }
}
