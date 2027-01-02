//
//  AppLifecycleCoordinatorTests.swift
//  ATProtoDriveTests
//

import AppKit
import Foundation
import Testing
@testable import ATProtoDrive
@testable import DriveCore

@MainActor
private final class SpyLifecyclePromptPresenter: AppLifecyclePromptPresenting {
    var windowClosePrompts: [WindowClosePromptContext] = []
    var appQuitPrompts: [AppQuitPromptContext] = []
    var windowCloseHandler: (@MainActor (WindowClosePromptContext) async -> WindowCloseDecision)?
    var appQuitHandler: (@MainActor (AppQuitPromptContext) async -> AppQuitDecision)?

    func presentWindowClosePrompt(
        context: WindowClosePromptContext,
        for window: NSWindow?
    ) async -> WindowCloseDecision {
        windowClosePrompts.append(context)
        if let windowCloseHandler {
            return await windowCloseHandler(context)
        }
        return .keepEditing
    }

    func presentAppQuitPrompt(
        context: AppQuitPromptContext
    ) async -> AppQuitDecision {
        appQuitPrompts.append(context)
        if let appQuitHandler {
            return await appQuitHandler(context)
        }
        return .cancel
    }
}

@MainActor
private final class SpyOriginalWindowDelegate: NSObject, NSWindowDelegate {
    var shouldCloseReturnValue = true
    var shouldCloseCallCount = 0
    var didResizeCallCount = 0

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        shouldCloseCallCount += 1
        return shouldCloseReturnValue
    }

    func windowDidResize(_ notification: Notification) {
        didResizeCallCount += 1
    }
}

@Suite("App lifecycle close and quit guards")
@MainActor
struct AppLifecycleCoordinatorTests {
    private func waitUntil(
        timeout: Duration = .seconds(3),
        condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test("Clean windows and zero active transfers close and quit immediately with no prompts")
    func cleanFastPathClosesWindowAndTerminatesImmediately() {
        let presenter = SpyLifecyclePromptPresenter()
        let coordinator = AppLifecycleCoordinator(
            promptPresenter: presenter,
            activeTransferCountProvider: { 0 }
        )
        let session = BrowserSession()
        coordinator.registerWindow(session: session)

        #expect(!session.hasUnsavedChanges)
        #expect(coordinator.handleWindowShouldClose(windowID: session.windowID))
        #expect(presenter.windowClosePrompts.isEmpty)

        var replyValue: Bool?
        let terminateReply = coordinator.handleApplicationShouldTerminate { shouldTerminate in
            replyValue = shouldTerminate
        }
        #expect(terminateReply == .terminateNow)
        #expect(replyValue == nil)
        #expect(presenter.appQuitPrompts.isEmpty)
    }

    @Test("Dirty DriveDocumentStudio close supports Keep Editing, Save and Close, and Discard and Close")
    func dirtyDriveDocumentStudioCloseFlows() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root)
        let disk = library.disk
        let seeded = try await DriveFiles.text(
            "# Initial",
            named: "README.md",
            parent: nil,
            catalog: DriveCatalog(),
            storage: disk
        )
        let item = try #require(seeded.catalog.items.values.first)

        let browser = DriveBrowser(storage: disk, library: library, queue: .inMemory())
        await browser.load()
        browser.requestEdit(item)
        try await waitUntil { browser.stage?.draft != nil && browser.busy == nil }

        let draft = try #require(browser.stage?.draft)
        draft.text = "# Updated content"
        #expect(draft.changed)

        let session = BrowserSession()
        session.registerDriveBrowser(browser)
        #expect(session.hasUnsavedChanges)
        #expect(session.activeDirtyEditor?.kind == .driveDocument)
        #expect(session.activeDirtyEditor?.displayName == "README.md")
        #expect(session.activeDirtyEditor?.canSave == true)

        let presenter = SpyLifecyclePromptPresenter()
        let coordinator = AppLifecycleCoordinator(
            promptPresenter: presenter,
            activeTransferCountProvider: { 0 }
        )
        var closeCount = 0
        coordinator.registerWindow(session: session) {
            closeCount += 1
        }

        // 1. Keep Editing leaves window open and preserves draft.
        presenter.windowCloseHandler = { _ in .keepEditing }
        #expect(!coordinator.handleWindowShouldClose(windowID: session.windowID))
        try await waitUntil { presenter.windowClosePrompts.count == 1 }
        try await Task.sleep(for: .milliseconds(20))
        #expect(closeCount == 0)
        #expect(draft.changed)

        // 2. Save and Close commits the draft and triggers programmatic close.
        presenter.windowCloseHandler = { _ in .saveAndClose }
        #expect(!coordinator.handleWindowShouldClose(windowID: session.windowID))
        try await waitUntil { closeCount == 1 }
        #expect(!draft.changed)
        #expect(!session.hasUnsavedChanges)
        #expect(draft.item?.versions.count == 2)

        // 3. Discard and Close reverts/closes stage and triggers programmatic close.
        draft.text = "# Discard me"
        #expect(session.hasUnsavedChanges)
        presenter.windowCloseHandler = { _ in .discardAndClose }
        #expect(!coordinator.handleWindowShouldClose(windowID: session.windowID))
        try await waitUntil { closeCount == 2 }
        #expect(browser.stage == nil)
        #expect(!session.hasUnsavedChanges)
    }

    @Test("DriveDocumentStudio save failure aborts window close and preserves draft")
    func driveDocumentStudioSaveFailureAbortsWindowClose() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root)
        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        await browser.load()

        // Target a nonexistent folder UUID so DriveFiles.text throws on save.
        let draft = DriveTextDraft(item: nil, value: "", targetFolder: UUID())
        draft.name = "Orphan.md"
        draft.text = "Unsaved body"
        browser.stage = .document(draft)

        let session = BrowserSession()
        session.registerDriveBrowser(browser)
        #expect(session.hasUnsavedChanges)
        #expect(session.activeDirtyEditor?.canSave == true)

        let presenter = SpyLifecyclePromptPresenter()
        presenter.windowCloseHandler = { _ in .saveAndClose }
        let coordinator = AppLifecycleCoordinator(
            promptPresenter: presenter,
            activeTransferCountProvider: { 0 }
        )
        var closeCount = 0
        coordinator.registerWindow(session: session) {
            closeCount += 1
        }

        #expect(!coordinator.handleWindowShouldClose(windowID: session.windowID))
        try await waitUntil { presenter.windowClosePrompts.count == 1 && browser.studioProblem != nil }
        try await Task.sleep(for: .milliseconds(30))

        #expect(closeCount == 0)
        #expect(browser.studioProblem != nil)
        #expect(draft.changed)
        #expect(draft.text == "Unsaved body")
        #expect(session.hasUnsavedChanges)
    }

    @Test("Dirty RecordDocumentStudio close handles Keep Editing, save failure, save success, and discard")
    func dirtyRecordDocumentStudioCloseFlows() async throws {
        let initialJSON = """
        {
          "$type": "app.bsky.feed.post",
          "text": "Hello"
        }
        """
        let recordSession = RecordStudioSession(
            collection: "app.bsky.feed.post",
            rkey: "3k2yihcrp6f2c",
            isEditing: true,
            baseCID: "bafyreiexample",
            initialJSON: initialJSON,
            diffDebounceNanoseconds: 0
        )
        recordSession.updateRawJSON("""
        {
          "$type": "app.bsky.feed.post",
          "text": "Edited"
        }
        """)

        let browserSession = BrowserSession()
        var studioClosedCount = 0
        browserSession.registerActiveStudio(recordSession) {
            studioClosedCount += 1
        }

        var shouldSucceedSave = false
        recordSession.saveHandler = { [weak recordSession] in
            guard let recordSession else { return false }
            if shouldSucceedSave {
                recordSession.markSaved(cid: "bafyreinewcid")
                return true
            }
            recordSession.apiError = "Simulated network failure"
            return false
        }

        #expect(browserSession.hasUnsavedChanges)
        #expect(browserSession.activeDirtyEditor?.kind == .recordDocument)
        #expect(browserSession.activeDirtyEditor?.displayName == "app.bsky.feed.post/3k2yihcrp6f2c")
        #expect(browserSession.activeDirtyEditor?.canSave == true)

        let presenter = SpyLifecyclePromptPresenter()
        let coordinator = AppLifecycleCoordinator(
            promptPresenter: presenter,
            activeTransferCountProvider: { 0 }
        )
        var windowCloseCount = 0
        coordinator.registerWindow(session: browserSession) {
            windowCloseCount += 1
        }

        // Save failure keeps window open and preserves error + dirty state.
        presenter.windowCloseHandler = { _ in .saveAndClose }
        #expect(!coordinator.handleWindowShouldClose(windowID: browserSession.windowID))
        try await waitUntil { recordSession.apiError != nil }
        try await Task.sleep(for: .milliseconds(20))
        #expect(windowCloseCount == 0)
        #expect(recordSession.isDirty)
        #expect(recordSession.apiError == "Simulated network failure")

        // Save success clears dirty state and closes the window.
        shouldSucceedSave = true
        #expect(!coordinator.handleWindowShouldClose(windowID: browserSession.windowID))
        try await waitUntil { windowCloseCount == 1 }
        #expect(!recordSession.isDirty)
        #expect(!browserSession.hasUnsavedChanges)

        // Discard and Close reverts draft, closes studio, and closes window.
        recordSession.updateRawJSON("""
        {
          "$type": "app.bsky.feed.post",
          "text": "Discard edit"
        }
        """)
        #expect(browserSession.hasUnsavedChanges)
        presenter.windowCloseHandler = { _ in .discardAndClose }
        #expect(!coordinator.handleWindowShouldClose(windowID: browserSession.windowID))
        try await waitUntil { windowCloseCount == 2 }
        #expect(!recordSession.isDirty)
        #expect(studioClosedCount == 1)
    }

    @Test("Multi-window dirty aggregation isolates close and aggregates quit with save-failure abort")
    func multiWindowDirtyAggregationAndQuitSaveFailure() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root)
        let seeded = try await DriveFiles.text(
            "v1",
            named: "Notes.md",
            parent: nil,
            catalog: DriveCatalog(),
            storage: library.disk
        )
        let item = try #require(seeded.catalog.items.values.first)
        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        await browser.load()
        browser.requestEdit(item)
        try await waitUntil { browser.stage?.draft != nil && browser.busy == nil }
        let driveDraft = try #require(browser.stage?.draft)
        driveDraft.text = "v2"

        let window1Session = BrowserSession()
        window1Session.registerDriveBrowser(browser)

        let recordSession = RecordStudioSession(
            collection: "app.bsky.feed.post",
            rkey: "rkey1",
            isEditing: true,
            baseCID: "bafy1",
            initialJSON: "{\"$type\":\"app.bsky.feed.post\",\"text\":\"one\"}",
            diffDebounceNanoseconds: 0
        )
        recordSession.updateRawJSON("{\"$type\":\"app.bsky.feed.post\",\"text\":\"two\"}")
        var recordSaveShouldSucceed = false
        recordSession.saveHandler = { [weak recordSession] in
            guard let recordSession else { return false }
            if recordSaveShouldSucceed {
                recordSession.markSaved(cid: "bafy2")
                return true
            }
            recordSession.conflictMessage = "CID conflict"
            return false
        }
        let window2Session = BrowserSession()
        window2Session.registerActiveStudio(recordSession) {}

        let cleanWindowSession = BrowserSession()

        let presenter = SpyLifecyclePromptPresenter()
        var flushCount = 0
        let coordinator = AppLifecycleCoordinator(
            promptPresenter: presenter,
            activeTransferCountProvider: { 0 },
            flushPersistenceHandler: {
                flushCount += 1
            }
        )
        coordinator.registerWindow(session: window1Session)
        coordinator.registerWindow(session: window2Session)
        coordinator.registerWindow(session: cleanWindowSession)

        // Clean window closes immediately without prompting.
        #expect(coordinator.handleWindowShouldClose(windowID: cleanWindowSession.windowID))
        #expect(presenter.windowClosePrompts.isEmpty)

        // Quit aggregates both dirty windows; failure on window 2 aborts quit.
        presenter.appQuitHandler = { _ in .saveAndQuit }
        var firstReply: Bool?
        let reply1 = coordinator.handleApplicationShouldTerminate { shouldTerminate in
            firstReply = shouldTerminate
        }
        #expect(reply1 == .terminateLater)
        try await waitUntil { firstReply != nil }
        #expect(firstReply == false)
        #expect(flushCount == 0)
        #expect(presenter.appQuitPrompts.count == 1)
        #expect(presenter.appQuitPrompts[0].dirtyDraftNames == ["Notes.md", "app.bsky.feed.post/rkey1"])
        #expect(presenter.appQuitPrompts[0].canSaveAllDrafts)
        #expect(!driveDraft.changed)
        #expect(recordSession.isDirty)

        // Re-dirty window 1 and allow window 2 to succeed -> both save, flush runs, quit proceeds.
        driveDraft.text = "v3"
        recordSaveShouldSucceed = true
        var secondReply: Bool?
        let reply2 = coordinator.handleApplicationShouldTerminate { shouldTerminate in
            secondReply = shouldTerminate
        }
        #expect(reply2 == .terminateLater)
        try await waitUntil { secondReply != nil }
        #expect(secondReply == true)
        #expect(flushCount == 1)
        #expect(!driveDraft.changed)
        #expect(!recordSession.isDirty)
    }

    @Test("Active TransferQueue jobs guard app quit, prevent duplicate prompts, and flush persistence on confirm")
    func activeTransferQueueQuitGuardAndReentrancy() async throws {
        let presenter = SpyLifecyclePromptPresenter()
        var activeTransfers = 2
        var flushCount = 0
        var resumeQuitPrompt: (@MainActor (AppQuitDecision) -> Void)?

        presenter.appQuitHandler = { _ in
            await withCheckedContinuation { continuation in
                resumeQuitPrompt = { decision in
                    continuation.resume(returning: decision)
                }
            }
        }

        let coordinator = AppLifecycleCoordinator(
            promptPresenter: presenter,
            activeTransferCountProvider: { activeTransfers },
            flushPersistenceHandler: {
                flushCount += 1
            }
        )

        var firstReply: Bool?
        let status1 = coordinator.handleApplicationShouldTerminate { shouldTerminate in
            firstReply = shouldTerminate
        }
        #expect(status1 == .terminateLater)
        try await waitUntil { resumeQuitPrompt != nil }
        #expect(presenter.appQuitPrompts.count == 1)
        #expect(presenter.appQuitPrompts[0].activeTransferCount == 2)
        #expect(presenter.appQuitPrompts[0].dirtyDraftNames.isEmpty)
        #expect(!presenter.appQuitPrompts[0].canSaveAllDrafts)

        // Duplicate quit request while prompt is open is ignored without presenting a second alert.
        var duplicateReply: Bool?
        let duplicateStatus = coordinator.handleApplicationShouldTerminate { shouldTerminate in
            duplicateReply = shouldTerminate
        }
        #expect(duplicateStatus == .terminateLater)
        #expect(presenter.appQuitPrompts.count == 1)
        #expect(duplicateReply == nil)

        // Cancel returns false without flushing.
        resumeQuitPrompt?(.cancel)
        resumeQuitPrompt = nil
        try await waitUntil { firstReply != nil }
        #expect(firstReply == false)
        #expect(flushCount == 0)

        // Confirming Quit Anyway flushes persistence and replies true.
        var secondReply: Bool?
        let status2 = coordinator.handleApplicationShouldTerminate { shouldTerminate in
            secondReply = shouldTerminate
        }
        #expect(status2 == .terminateLater)
        try await waitUntil { resumeQuitPrompt != nil }
        resumeQuitPrompt?(.discardAndQuit)
        try await waitUntil { secondReply != nil }
        #expect(secondReply == true)
        #expect(flushCount == 1)

        // Once active transfers drop to zero, termination takes the fast path.
        activeTransfers = 0
        #expect(coordinator.handleApplicationShouldTerminate { _ in } == .terminateNow)
    }

    @Test("ForwardingWindowDelegateProxy forwards selectors, intercepts close, restores delegate, and syncs isDocumentEdited")
    func forwardingDelegateAndDocumentEditedSync() {
        ensureAppKitInitialized()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        let originalDelegate = SpyOriginalWindowDelegate()
        window.delegate = originalDelegate

        let session = BrowserSession()
        let presenter = SpyLifecyclePromptPresenter()
        let coordinator = AppLifecycleCoordinator(
            promptPresenter: presenter,
            activeTransferCountProvider: { 0 }
        )

        let anchor = WindowLifecycleAnchorNSView()
        anchor.configure(session: session, isDocumentEdited: true, coordinator: coordinator)
        window.contentView?.addSubview(anchor)
        anchor.applyToWindow()

        #expect(window.isDocumentEdited)
        #expect(window.delegate === anchor.delegateProxy)
        #expect(anchor.delegateProxy.originalDelegate === originalDelegate)
        #expect(anchor.delegateProxy.responds(to: #selector(NSWindowDelegate.windowDidResize(_:))))
        #expect(
            (anchor.delegateProxy.forwardingTarget(for: #selector(NSWindowDelegate.windowDidResize(_:))) as AnyObject?)
                === originalDelegate
        )

        // Clean session delegates through to originalDelegate.windowShouldClose.
        originalDelegate.shouldCloseReturnValue = true
        #expect(anchor.delegateProxy.windowShouldClose(window))
        #expect(originalDelegate.shouldCloseCallCount == 1)

        // Flipping isDocumentEdited updates window chrome immediately.
        anchor.configure(session: session, isDocumentEdited: false, coordinator: coordinator)
        anchor.applyToWindow()
        #expect(!window.isDocumentEdited)

        // Teardown restores originalDelegate and resets isDocumentEdited.
        anchor.configure(session: session, isDocumentEdited: true, coordinator: coordinator)
        anchor.applyToWindow()
        #expect(window.isDocumentEdited)
        anchor.teardown()
        #expect(window.delegate === originalDelegate)
        #expect(!window.isDocumentEdited)
    }

    @Test("RecordStudioSession Revert routes through confirmation when dirty and reverts only on confirm")
    func recordStudioSessionRevertRequiresConfirmationWhenDirty() {
        let initialJSON = """
        {
          "$type": "app.bsky.feed.post",
          "text": "Original"
        }
        """
        let studio = RecordStudioSession(
            collection: "app.bsky.feed.post",
            rkey: "3k2yihcrp6f2c",
            isEditing: true,
            baseCID: "bafy1",
            initialJSON: initialJSON,
            diffDebounceNanoseconds: 0
        )

        // Clean draft reverts immediately with no confirmation strip.
        #expect(studio.requestRevert())
        #expect(studio.pendingTransition == nil)

        // Dirty draft defers revert to unsavedChangesStrip confirmation.
        studio.updateRawJSON("""
        {
          "$type": "app.bsky.feed.post",
          "text": "Modified"
        }
        """)
        #expect(studio.isDirty)
        #expect(!studio.requestRevert())
        #expect(studio.pendingTransition != nil)
        #expect(studio.pendingTransition?.confirmTitle == "Revert Changes")
        #expect(studio.isDirty)

        // Canceling keeps the modified draft intact.
        studio.cancelPendingTransition()
        #expect(studio.pendingTransition == nil)
        #expect(studio.isDirty)
        #expect(studio.workingJSON.contains("Modified"))

        // Confirming reverts the draft back to baseJSON.
        #expect(!studio.requestRevert())
        studio.confirmPendingTransition()
        #expect(studio.pendingTransition == nil)
        #expect(!studio.isDirty)
        #expect(studio.workingJSON == studio.baseJSON)
    }
}
