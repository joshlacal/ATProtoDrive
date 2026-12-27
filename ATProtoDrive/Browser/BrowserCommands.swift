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
    @Entry var enclosingFolderSession: BrowserSession?
    @Entry var folderBrowser: DriveBrowser?
    @Entry var driveComparisonPresented: Bool?
}

public struct BrowserCommands: Commands {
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

    @FocusedValue(\.enclosingFolderSession) private var enclosingFolderSession

    public init() {}

    public var body: some Commands {
        SidebarCommands()
        CommandMenu("Go") {
            Button("Enclosing Folder") {
                guard let window = NSApp.keyWindow, window.sheetParent == nil, window.attachedSheet == nil,
                      !(window.firstResponder is NSTextView) else { return }
                enclosingFolderSession?.requestEnclosingFolder()
            }
            .keyboardShortcut(enclosingFolderSession == nil ? nil : KeyboardShortcut(.upArrow, modifiers: .command))
            .disabled(enclosingFolderSession == nil)

            Button("Go to Location…") {
                session?.isLocationPickerPresented = true
            }
            .keyboardShortcut("k", modifiers: .command)
            .disabled(session == nil || session?.isLocationPickerPresented == true)

            Button("Go to Folder…") {
                folderBrowser?.dialog = .goToFolder
            }
            .keyboardShortcut("g", modifiers: [.command, .shift])
            .disabled(folderBrowser == nil || session?.isLocationPickerPresented == true)

            Divider()
            ForEach(DriveSidebarProjection.rows(accounts: [], openedRepositories: [])) { row in
                if row.source == .global(.openPublicRepository) { Divider() }
                Button(row.title, systemImage: row.symbolName) {
                    session?.goToLocation(row.source)
                }
                .disabled(session == nil || session?.isLocationPickerPresented == true)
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
            .disabled(session?.canGoBack != true)

            Button("Forward") {
                session?.goForward()
            }
            .keyboardShortcut("]", modifiers: .command)
            .disabled(session?.canGoForward != true)

            Button(session?.isInspectorPresented == true ? "Hide Inspector" : "Show Inspector") {
                session?.isInspectorPresented.toggle()
            }
            .keyboardShortcut("i", modifiers: [.option, .command])
            .disabled(session?.supportsInspector != true)
        }

        CommandGroup(after: .pasteboard) {
            Button("Refresh") {
                Task {
                    await refreshAction?.perform()
                }
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(refreshAction == nil)
        }

        CommandGroup(after: .textEditing) {
            Button("Find…") {
                focusSearchAction?.perform()
            }
            .keyboardShortcut("f", modifiers: .command)
            .disabled(focusSearchAction == nil)
        }
    }
}
