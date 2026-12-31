import AppKit
import Observation
import SwiftUI

@MainActor
public struct BrowserRefreshAction: Sendable {
    public let perform: @MainActor @Sendable () async -> Void

    public init(perform: @escaping @MainActor @Sendable () async -> Void) {
        self.perform = perform
    }
}

@MainActor
public struct BrowserFocusSearchAction: Sendable {
    public let perform: @MainActor @Sendable () -> Void

    public init(perform: @escaping @MainActor @Sendable () -> Void) {
        self.perform = perform
    }
}

/// Stable trigger object for views that publish `browserFocusSearchAction`
/// without churning focused scene values on body re-evaluations.
@MainActor
@Observable
public final class BrowserSearchFocusTrigger {
    public private(set) var request: Int = 0
    @ObservationIgnored public lazy var action = BrowserFocusSearchAction { [weak self] in
        self?.request &+= 1
    }

    public init() {}
}

@MainActor
struct DriveFileCommands: Sendable {
    let newFolder: (@MainActor @Sendable () -> Void)?
    let newFolderWithSelection: (@MainActor @Sendable () -> Void)?
    let newTextDocument: (@MainActor @Sendable () -> Void)?
    let duplicate: (@MainActor @Sendable () -> Void)?
    let getInfo: (@MainActor @Sendable () -> Void)?
    let rename: (@MainActor @Sendable () -> Void)?
    let quickLook: (@MainActor @Sendable () -> Void)?
    let openWithDefaultApp: (@MainActor @Sendable () -> Void)?
    let revealInFinder: (@MainActor @Sendable () -> Void)?
    let revealInFinderTitle: String
    let copyPath: (@MainActor @Sendable () -> Void)?
    let copyLink: (@MainActor @Sendable () -> Void)?
    let moveToTrash: (@MainActor @Sendable () -> Void)?
    let moveToTrashTitle: String
    let copy: (@MainActor @Sendable () -> Void)?
    let paste: (@MainActor @Sendable () -> Void)?
    let selectAll: (@MainActor @Sendable () -> Void)?

    init(
        newFolder: (@MainActor @Sendable () -> Void)? = nil,
        newFolderWithSelection: (@MainActor @Sendable () -> Void)? = nil,
        newTextDocument: (@MainActor @Sendable () -> Void)? = nil,
        duplicate: (@MainActor @Sendable () -> Void)? = nil,
        getInfo: (@MainActor @Sendable () -> Void)? = nil,
        rename: (@MainActor @Sendable () -> Void)? = nil,
        quickLook: (@MainActor @Sendable () -> Void)? = nil,
        openWithDefaultApp: (@MainActor @Sendable () -> Void)? = nil,
        revealInFinder: (@MainActor @Sendable () -> Void)? = nil,
        revealInFinderTitle: String = "Reveal in Finder",
        copyPath: (@MainActor @Sendable () -> Void)? = nil,
        copyLink: (@MainActor @Sendable () -> Void)? = nil,
        moveToTrash: (@MainActor @Sendable () -> Void)? = nil,
        moveToTrashTitle: String = "Move to Trash",
        copy: (@MainActor @Sendable () -> Void)? = nil,
        paste: (@MainActor @Sendable () -> Void)? = nil,
        selectAll: (@MainActor @Sendable () -> Void)? = nil
    ) {
        self.newFolder = newFolder
        self.newFolderWithSelection = newFolderWithSelection
        self.newTextDocument = newTextDocument
        self.duplicate = duplicate
        self.getInfo = getInfo
        self.rename = rename
        self.quickLook = quickLook
        self.openWithDefaultApp = openWithDefaultApp
        self.revealInFinder = revealInFinder
        self.revealInFinderTitle = revealInFinderTitle
        self.copyPath = copyPath
        self.copyLink = copyLink
        self.moveToTrash = moveToTrash
        self.moveToTrashTitle = moveToTrashTitle
        self.copy = copy
        self.paste = paste
        self.selectAll = selectAll
    }
}

@MainActor
struct DriveViewCommands {
    let isGrid: Bool
    let showList: @MainActor @Sendable () -> Void
    let showGrid: @MainActor @Sendable () -> Void
    let openGoToFolder: (@MainActor @Sendable () -> Void)?
}

/// Pure eligibility matrix for Drive keyboard & menu commands so unit tests can
/// assert Finder-idiomatic command availability without synthesizing AppKit focus.
struct DriveCommandEligibility: Equatable, Sendable {
    let canNewFolder: Bool
    let canNewFolderWithSelection: Bool
    let canNewTextDocument: Bool
    let canDuplicate: Bool
    let canGetInfo: Bool
    let canRename: Bool
    let canQuickLook: Bool
    let canOpenWithDefaultApp: Bool
    let canRevealInFinder: Bool
    let revealInFinderTitle: String
    let canCopyPath: Bool
    let canCopyLink: Bool
    let canMoveToTrash: Bool
    let moveToTrashTitle: String
    let canCopy: Bool
    let canPaste: Bool
    let canSelectAll: Bool

    static func evaluate(
        loaded: Bool,
        readOnly: Bool,
        inTrash: Bool,
        canAdd: Bool,
        canDelete: Bool,
        hasModalOperation: Bool,
        selectionCount: Int,
        singleItemIsFolder: Bool,
        singleItemIsArchive: Bool,
        canInlineRenameSingle: Bool,
        isMountedInFinder: Bool,
        canPasteFromPasteboard: Bool,
        visibleCount: Int = 0
    ) -> DriveCommandEligibility {
        let activeSelection = loaded && selectionCount > 0
        let activeNonTrashSelection = activeSelection && !inTrash
        let writableSelection = activeNonTrashSelection && !readOnly && !hasModalOperation
        let singleFile = activeNonTrashSelection && selectionCount == 1 && !singleItemIsFolder
        return DriveCommandEligibility(
            canNewFolder: canAdd,
            canNewFolderWithSelection: canAdd && selectionCount > 0,
            canNewTextDocument: canAdd,
            canDuplicate: writableSelection,
            canGetInfo: loaded,
            canRename: writableSelection && selectionCount == 1 && canInlineRenameSingle,
            canQuickLook: singleFile && !hasModalOperation,
            canOpenWithDefaultApp: singleFile && !singleItemIsArchive && !hasModalOperation,
            canRevealInFinder: loaded && (isMountedInFinder || activeNonTrashSelection),
            revealInFinderTitle: isMountedInFinder ? "Reveal in Finder" : "Save to Finder…",
            canCopyPath: loaded,
            canCopyLink: loaded && !inTrash,
            canMoveToTrash: activeSelection && !readOnly && !hasModalOperation && (!inTrash || canDelete),
            moveToTrashTitle: inTrash ? "Delete Permanently…" : "Move to Trash",
            canCopy: activeNonTrashSelection && !readOnly,
            canPaste: canAdd && canPasteFromPasteboard,
            canSelectAll: loaded && visibleCount > 0 && !hasModalOperation
        )
    }
}

public extension FocusedValues {
    @Entry var browserRefreshAction: BrowserRefreshAction?
    @Entry var browserSession: BrowserSession?
    @Entry var browserFocusSearchAction: BrowserFocusSearchAction?
}

extension FocusedValues {
    @Entry var driveOpen: DriveOpenAction?
    @Entry var driveFileCommands: DriveFileCommands?
    @Entry var driveViewCommands: DriveViewCommands?
    @Entry var enclosingFolderSession: BrowserSession?
    @Entry var folderBrowser: DriveBrowser?
    @Entry var driveTextDraft: DriveTextDraft?
    @Entry var driveComparisonPresented: Bool?
}

public struct BrowserCommands: Commands {
    private let accountStore: AccountStore
    private let recentRepositoryStore: RecentRepositoryStore
    @AppStorage(BrowserPreferences.showDeveloperToolsKey) private var showDeveloperTools = false
    @FocusedValue(\.driveTextDraft) private var editor
    @FocusedValue(\.folderBrowser) private var folderBrowser
    @FocusedValue(\.browserRefreshAction) private var focusedRefreshAction
    @FocusedValue(\.browserSession) private var focusedSession
    @FocusedValue(\.browserFocusSearchAction) private var focusedSearchAction
    @FocusedValue(\.driveFileCommands) private var focusedFileCommands
    @FocusedValue(\.driveViewCommands) private var focusedViewCommands

    @FocusedValue(\.driveComparisonPresented) private var comparing

    // A comparison has its own navigation. Do not send keyboard commands
    // through the sheet to the file list or to a second presentation.
    private var session: BrowserSession? { comparing == true ? nil : focusedSession }
    private var refreshAction: BrowserRefreshAction? { comparing == true ? nil : focusedRefreshAction }
    private var focusSearchAction: BrowserFocusSearchAction? { comparing == true ? nil : focusedSearchAction }
    private var fileCommands: DriveFileCommands? { (comparing == true || editor != nil) ? nil : focusedFileCommands }
    private var viewCommands: DriveViewCommands? { (comparing == true || editor != nil) ? nil : focusedViewCommands }

    @FocusedValue(\.driveOpen) private var driveOpen
    @FocusedValue(\.enclosingFolderSession) private var enclosingFolderSession

    private var effectiveShowDeveloperTools: Bool {
        showDeveloperTools || session?.forceDeveloperTools == true
    }

    private var isTextResponderOrSheet: Bool {
        guard let window = NSApp.keyWindow else { return true }
        return window.sheetParent != nil || window.attachedSheet != nil || window.firstResponder is NSTextView
    }

    public init(
        accountStore: AccountStore,
        recentRepositoryStore: RecentRepositoryStore
    ) {
        self.accountStore = accountStore
        self.recentRepositoryStore = recentRepositoryStore
    }

    @ViewBuilder
    private func goDestinationButton(for row: DriveSidebarRow) -> some View {
        Button(row.title, systemImage: row.symbolName) {
            switch row.source {
            case .global(.openPublicRepository):
                session?.presentOmniPalette(intent: .openPublicRepository)
            case .global(.openSpace):
                session?.presentOmniPalette(intent: .openSpace)
            case .global(.addAccount):
                session?.isAddAccountSheetPresented = true
            default:
                session?.goToLocation(row.source)
            }
        }
        .disabled(editor != nil || session == nil || session?.isLocationPickerPresented == true)
    }

    public var body: some Commands {
        SidebarCommands()
        CommandGroup(after: .newItem) {
            if editor == nil {
                Button("New Folder…") {
                    guard !isTextResponderOrSheet else { return }
                    fileCommands?.newFolder?()
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(fileCommands?.newFolder == nil)

                Button("New Folder with Selection…") {
                    guard !isTextResponderOrSheet else { return }
                    fileCommands?.newFolderWithSelection?()
                }
                .keyboardShortcut("n", modifiers: [.command, .control])
                .disabled(fileCommands?.newFolderWithSelection == nil)

                Button("New Text Document…") {
                    guard !isTextResponderOrSheet else { return }
                    fileCommands?.newTextDocument?()
                }
                .keyboardShortcut("n", modifiers: [.command, .option])
                .disabled(fileCommands?.newTextDocument == nil)

                Divider()

                Button("Open With Default App") {
                    guard !isTextResponderOrSheet else { return }
                    fileCommands?.openWithDefaultApp?()
                }
                .keyboardShortcut("o", modifiers: .command)
                .disabled(fileCommands?.openWithDefaultApp == nil)

                Button("Quick Look") {
                    guard !isTextResponderOrSheet else { return }
                    fileCommands?.quickLook?()
                }
                .disabled(fileCommands?.quickLook == nil)

                Button(fileCommands?.revealInFinderTitle ?? "Reveal in Finder") {
                    guard !isTextResponderOrSheet else { return }
                    fileCommands?.revealInFinder?()
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(fileCommands?.revealInFinder == nil)

                Button("Get Info") {
                    guard !isTextResponderOrSheet else { return }
                    if let getInfo = fileCommands?.getInfo {
                        getInfo()
                    } else if session?.supportsInspector == true {
                        session?.isInspectorPresented.toggle()
                    }
                }
                .keyboardShortcut("i", modifiers: .command)
                .disabled(fileCommands?.getInfo == nil && session?.supportsInspector != true)

                Divider()

                Button("Rename") {
                    guard !isTextResponderOrSheet else { return }
                    fileCommands?.rename?()
                }
                .disabled(fileCommands?.rename == nil)

                Button("Duplicate") {
                    guard !isTextResponderOrSheet else { return }
                    fileCommands?.duplicate?()
                }
                .keyboardShortcut("d", modifiers: .command)
                .disabled(fileCommands?.duplicate == nil)

                Button(fileCommands?.moveToTrashTitle ?? "Move to Trash") {
                    guard !isTextResponderOrSheet else { return }
                    fileCommands?.moveToTrash?()
                }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(fileCommands?.moveToTrash == nil)
            }

            Divider()

            Button("Add Account…") {
                session?.isAddAccountSheetPresented = true
            }
            .disabled(editor != nil || session == nil)

            if showDeveloperTools {
                Button("Open Public Repository…") {
                    session?.isOpenPublicRepositorySheetPresented = true
                }
                .disabled(editor != nil || session == nil)

                Button("Open Space by URI…") {
                    session?.isOpenSpaceSheetPresented = true
                }
                .disabled(editor != nil || session == nil)
            }
        }
        CommandMenu("Go") {
            Button("Enclosing Folder") {
                guard !isTextResponderOrSheet else { return }
                enclosingFolderSession?.requestEnclosingFolder()
            }
            .keyboardShortcut(enclosingFolderSession == nil ? nil : KeyboardShortcut(.upArrow, modifiers: .command))
            .disabled(enclosingFolderSession == nil)

            Button("Open Selection") {
                guard !isTextResponderOrSheet else { return }
                driveOpen?.perform()
            }
            .keyboardShortcut(driveOpen == nil ? nil : KeyboardShortcut(.downArrow, modifiers: .command))
            .disabled(driveOpen == nil)

            Button("Go to Location…") {
                session?.presentOmniPalette()
            }
            .keyboardShortcut("k", modifiers: .command)
            .disabled(editor != nil || session == nil || session?.isLocationPickerPresented == true)

            // In an editor, ⇧⌘G is the standard Find Previous shortcut.
            // In a Drive folder, ⇧⌘G matches Finder's Go to Folder sheet; elsewhere it opens the Omni-Palette.
            if editor == nil {
                Button(viewCommands?.openGoToFolder != nil ? "Go to Folder…" : "Open Location…") {
                    guard !isTextResponderOrSheet else { return }
                    if let openGoToFolder = viewCommands?.openGoToFolder {
                        openGoToFolder()
                    } else {
                        session?.presentOmniPalette()
                    }
                }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(viewCommands?.openGoToFolder == nil && (session == nil || session?.isLocationPickerPresented == true))
            }

            Divider()
            let goGroups = DriveSidebarProjection.groupedRows(
                from: DriveSidebarProjection.rows(
                    accounts: DriveSidebarProjection.accountSummaries(from: accountStore),
                    openedRepositories: (session?.openedPublicRepositories ?? []) + recentRepositoryStore.entries,
                    showDeveloperTools: effectiveShowDeveloperTools
                )
            )
            ForEach(goGroups) { group in
                if group.section == .library {
                    Section(group.title) {
                        ForEach(group.rows) { row in
                            goDestinationButton(for: row)
                        }
                    }
                } else {
                    Menu(group.title) {
                        ForEach(group.rows) { row in
                            goDestinationButton(for: row)
                        }
                    }
                }
            }
        }

        CommandGroup(replacing: .help) {
            Button("Files and Recovery Guide") {
                DriveRecoveryResources.openGuide()
            }
            .keyboardShortcut("?", modifiers: .command)
        }

        CommandGroup(after: .sidebar) {
            if let viewCommands {
                Button {
                    guard !isTextResponderOrSheet else { return }
                    viewCommands.showList()
                } label: {
                    if !viewCommands.isGrid {
                        Label("as List", systemImage: "checkmark")
                    } else {
                        Text("as List")
                    }
                }
                .keyboardShortcut("1", modifiers: .command)

                Button {
                    guard !isTextResponderOrSheet else { return }
                    viewCommands.showGrid()
                } label: {
                    if viewCommands.isGrid {
                        Label("as Grid", systemImage: "checkmark")
                    } else {
                        Text("as Grid")
                    }
                }
                .keyboardShortcut("2", modifiers: .command)

                Divider()
            }

            Button("Back") {
                session?.goBack()
            }
            .keyboardShortcut("[", modifiers: .command)
            .disabled(editor != nil || session?.canGoBack != true)

            Button("Forward") {
                session?.goForward()
            }
            .keyboardShortcut("]", modifiers: .command)
            .disabled(editor != nil || session?.canGoForward != true)

            Button(session?.isInspectorPresented == true ? "Hide Inspector" : "Show Inspector") {
                session?.isInspectorPresented.toggle()
            }
            .keyboardShortcut("i", modifiers: [.option, .command])
            .disabled(editor != nil || session?.supportsInspector != true)

            Divider()

            Toggle("Show Developer Tools", isOn: $showDeveloperTools)
        }

        CommandGroup(replacing: .pasteboard) {
            let isFileCanvas = !isTextResponderOrSheet && fileCommands != nil

            Button("Cut") {
                guard isTextResponderOrSheet || fileCommands == nil else { return }
                NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: nil)
            }
            .keyboardShortcut("x", modifiers: .command)
            .disabled(isFileCanvas)

            Button("Copy") {
                if !isTextResponderOrSheet, let fileCommands {
                    fileCommands.copy?()
                } else {
                    NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil)
                }
            }
            .keyboardShortcut("c", modifiers: .command)
            .disabled(isFileCanvas && fileCommands?.copy == nil)

            Button("Paste") {
                if !isTextResponderOrSheet, let fileCommands {
                    fileCommands.paste?()
                } else {
                    NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil)
                }
            }
            .keyboardShortcut("v", modifiers: .command)
            .disabled(isFileCanvas && fileCommands?.paste == nil)

            Button("Delete") {
                guard isTextResponderOrSheet || fileCommands == nil else { return }
                NSApp.sendAction(#selector(NSText.delete(_:)), to: nil, from: nil)
            }
            .disabled(isFileCanvas)

            Button("Select All") {
                if !isTextResponderOrSheet, let fileCommands {
                    fileCommands.selectAll?()
                } else {
                    NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
                }
            }
            .keyboardShortcut("a", modifiers: .command)
            .disabled(isFileCanvas && fileCommands?.selectAll == nil)
        }

        CommandGroup(after: .pasteboard) {
            if editor == nil {
                Button("Copy Path") {
                    guard !isTextResponderOrSheet else { return }
                    fileCommands?.copyPath?()
                }
                .keyboardShortcut("c", modifiers: [.option, .command])
                .disabled(fileCommands?.copyPath == nil)

                Button("Copy ATProtoDrive Link") {
                    guard !isTextResponderOrSheet else { return }
                    fileCommands?.copyLink?()
                }
                .keyboardShortcut("c", modifiers: [.shift, .option, .command])
                .disabled(fileCommands?.copyLink == nil)

                Divider()
            }

            Button("Refresh") {
                Task {
                    await refreshAction?.perform()
                }
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(editor != nil || refreshAction == nil)
        }

        CommandGroup(after: .textEditing) {
            Button("Find…") {
                if let editor { editor.requestFind() } else { focusSearchAction?.perform() }
            }
            .keyboardShortcut("f", modifiers: .command)
            .disabled(editor == nil && focusSearchAction == nil)
            if let editor {
                Button("Find Next") { editor.requestFind(.next) }
                    .keyboardShortcut("g", modifiers: .command)
                Button("Find Previous") { editor.requestFind(.previous) }
                    .keyboardShortcut("g", modifiers: [.command, .shift])
            }
        }
    }
}
