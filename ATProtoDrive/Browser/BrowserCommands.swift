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

public extension FocusedValues {
    @Entry var browserRefreshAction: BrowserRefreshAction?
    @Entry var browserSession: BrowserSession?
    @Entry var browserFocusSearchAction: BrowserFocusSearchAction?
}

extension FocusedValues {
    @Entry var driveOpen: DriveOpenAction?
    @Entry var enclosingFolderSession: BrowserSession?
    @Entry var folderBrowser: DriveBrowser?
    @Entry var driveTextDraft: DriveTextDraft?
    @Entry var driveComparisonPresented: Bool?
}

public struct BrowserCommands: Commands {
    @AppStorage(BrowserPreferences.showDeveloperToolsKey) private var showDeveloperTools = false
    @FocusedValue(\.driveTextDraft) private var editor
    @FocusedValue(\.folderBrowser) private var folderBrowser
    @FocusedValue(\.browserRefreshAction) private var focusedRefreshAction
    @FocusedValue(\.browserSession) private var focusedSession
    @FocusedValue(\.browserFocusSearchAction) private var focusedSearchAction

    @FocusedValue(\.driveComparisonPresented) private var comparing

    // A comparison has its own navigation. Do not send keyboard commands
    // through the sheet to the file list or to a second presentation.
    private var session: BrowserSession? { comparing == true ? nil : focusedSession }
    private var refreshAction: BrowserRefreshAction? { comparing == true ? nil : focusedRefreshAction }
    private var focusSearchAction: BrowserFocusSearchAction? { comparing == true ? nil : focusedSearchAction }

    @FocusedValue(\.driveOpen) private var driveOpen
    @FocusedValue(\.enclosingFolderSession) private var enclosingFolderSession

    public init() {}

    public var body: some Commands {
        SidebarCommands()
        CommandGroup(after: .newItem) {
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
                guard let window = NSApp.keyWindow, window.sheetParent == nil, window.attachedSheet == nil,
                      !(window.firstResponder is NSTextView) else { return }
                enclosingFolderSession?.requestEnclosingFolder()
            }
            .keyboardShortcut(enclosingFolderSession == nil ? nil : KeyboardShortcut(.upArrow, modifiers: .command))
            .disabled(enclosingFolderSession == nil)

            Button("Open Selection") {
                guard let window = NSApp.keyWindow, window.sheetParent == nil, window.attachedSheet == nil,
                      !(window.firstResponder is NSTextView) else { return }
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
            if editor == nil {
                Button("Open Location…") {
                    session?.presentOmniPalette()
                }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(session == nil || session?.isLocationPickerPresented == true)
            }

            Divider()
            ForEach(DriveSidebarProjection.rows(accounts: [], openedRepositories: [], showDeveloperTools: showDeveloperTools)) { row in
                Button(row.title, systemImage: row.symbolName) {
                    switch row.source {
                    case .global(.openPublicRepository):
                        session?.presentOmniPalette(intent: .openPublicRepository)
                    case .global(.openSpace):
                        session?.presentOmniPalette(intent: .openSpace)
                    case .global(.addAccount):
                        session?.presentOmniPalette(intent: .addAccount)
                    default:
                        session?.goToLocation(row.source)
                    }
                }
                .disabled(editor != nil || session == nil || session?.isLocationPickerPresented == true)
            }
        }

        CommandGroup(replacing: .help) {
            Button("Files and Recovery Guide") {
                DriveRecoveryResources.openGuide()
            }
            .keyboardShortcut("?", modifiers: .command)
        }

        CommandGroup(after: .sidebar) {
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

        CommandGroup(after: .pasteboard) {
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
