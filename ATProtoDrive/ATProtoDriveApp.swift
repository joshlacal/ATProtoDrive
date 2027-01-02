//
//  ATProtoDriveApp.swift
//  ATProtoDrive
//

import AppKit
import DriveCore
import Observation
import Petrel
import ServiceManagement
import SwanSpaces
import SwiftUI

/// App-wide coordinator shared across the main browser window, native Settings scene,
/// and Menu Bar extra for deep-link dispatch and Settings tab selection.
@MainActor
@Observable
final class DriveAppCoordinator {
    let lifecycle = AppLifecycleCoordinator()
    var selectedSettingsTab: DriveSettingsTab = .general
    var highlightedSettingsAccountDID: String?
    var pendingDeepLink: DriveDeepLinkRoute?
    private(set) var deepLinkToken = 0
    var hasCompletedInitialRestore = false

    func dispatch(_ route: DriveDeepLinkRoute) {
        pendingDeepLink = route
        deepLinkToken &+= 1
    }

    func consumePendingDeepLink() -> DriveDeepLinkRoute? {
        defer { pendingDeepLink = nil }
        return pendingDeepLink
    }

    func prepareSettings(tab: DriveSettingsTab, accountDID: String? = nil) {
        selectedSettingsTab = tab
        highlightedSettingsAccountDID = accountDID
    }

    @discardableResult
    func handleInProcessURL(
        _ url: URL,
        openSettings: OpenSettingsAction,
        openWindow: OpenWindowAction
    ) -> Bool {
        guard let route = DriveDeepLinkRoute.parse(url) else { return false }
        switch route {
        case .settings(let tab, let accountDID):
            prepareSettings(tab: tab, accountDID: accountDID)
            NSApp.activate(ignoringOtherApps: true)
            openSettings()
        case .open:
            Self.activateMainWindow(openWindow: openWindow)
        default:
            dispatch(route)
            Self.activateMainWindow(openWindow: openWindow)
        }
        return true
    }

    nonisolated static func shouldReuseMainWindow(
        canBecomeMain: Bool,
        isVisible: Bool,
        isMiniaturized: Bool,
        identifier: String?
    ) -> Bool {
        guard canBecomeMain, isVisible || isMiniaturized else { return false }
        return !(identifier?.localizedCaseInsensitiveContains("settings") ?? false)
    }

    static func activateMainWindow(openWindow: OpenWindowAction) {
        NSApp.activate(ignoringOtherApps: true)
        if let window = NSApp.windows.first(where: { window in
            shouldReuseMainWindow(
                canBecomeMain: window.canBecomeMain,
                isVisible: window.isVisible,
                isMiniaturized: window.isMiniaturized,
                identifier: window.identifier?.rawValue
            )
        }) {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeKeyAndOrderFront(nil)
        } else {
            openWindow(id: "main")
        }
    }
}

/// Pure resolver mapping a `DriveDeepLinkTarget` (`domain`, `account`, `team`)
/// against known accounts, reconnect-required accounts, and Finder team drives.
enum DriveResolvedTarget: Equatable, Sendable {
    case local
    case account(did: String)
    case team(accountDID: String, spaceURI: String)
    case unresolved
}

enum DriveDeepLinkResolver {
    static func resolve(
        _ target: DriveDeepLinkTarget,
        accountDIDs: [String],
        reconnectAccountDIDs: [String] = [],
        enabledTeamDrives: [DrivePersistedTeamDriveRecord] = [],
        statusAccountByDomainID: [String: String] = [:],
        fallbackConflictDID: String? = nil,
        defaultAccountDID: String? = nil,
        defaultToLocalWhenEmpty: Bool = true
    ) -> DriveResolvedTarget {
        if let teamURI = target.teamSpaceURI {
            if let explicitAccount = target.accountDID {
                return .team(accountDID: explicitAccount, spaceURI: teamURI)
            }
            if let team = enabledTeamDrives.first(where: { $0.spaceURI == teamURI }) {
                return .team(accountDID: team.accountDID, spaceURI: team.spaceURI)
            }
            if let fallbackAccount = defaultAccountDID ?? accountDIDs.first {
                return .team(accountDID: fallbackAccount, spaceURI: teamURI)
            }
            return .unresolved
        }

        if let accountDID = target.accountDID {
            return .account(did: accountDID)
        }

        if let domainID = target.domainID {
            if domainID == DriveDomainDescriptor.localDomainRawID || domainID.lowercased() == "local" {
                return .local
            }
            if let team = enabledTeamDrives.first(where: {
                DriveDomainDescriptor.domainRawID(forTeamSpaceURI: $0.spaceURI) == domainID
            }) {
                return .team(accountDID: team.accountDID, spaceURI: team.spaceURI)
            }
            let allDIDs = accountDIDs + reconnectAccountDIDs
            if let matchedDID = allDIDs.first(where: {
                DriveDomainDescriptor.domainRawID(forAccountDID: $0) == domainID
            }) {
                return .account(did: matchedDID)
            }
            if let statusDID = statusAccountByDomainID[domainID] {
                return .account(did: statusDID)
            }
            return .unresolved
        }

        if let fallbackConflictDID {
            return .account(did: fallbackConflictDID)
        }
        if let defaultAccountDID, !defaultToLocalWhenEmpty {
            return .account(did: defaultAccountDID)
        }
        return defaultToLocalWhenEmpty ? .local : .unresolved
    }

    static func parseShareLinkURL(_ url: URL) -> SpaceRef? {
        DriveShareLink.parse(url)
    }
}

@MainActor
private struct BrowserSceneRoot: View {
    @Environment(AccountStore.self) private var accountStore
    @Environment(DriveLibrary.self) private var library
    @Environment(BackupStore.self) private var backupStore
    @Environment(TransferQueue.self) private var transferQueue
    @Environment(DriveFinderController.self) private var finderController
    @Environment(DriveAppCoordinator.self) private var appCoordinator
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    @State private var pendingArchive: DriveArchive.OpenFile?
    @State private var pendingShareLink: SpaceRef?
    @State private var shareLinkNotice: String?
    @State private var queuedDeepLink: DriveDeepLinkRoute?
    @State private var session: BrowserSession
    @State private var publicRepositoryStore: PublicRepositoryStore
    private let recentRepositoryStore: RecentRepositoryStore
    private let isFixtureMode: Bool
    #if DEBUG
    @State private var fixtureReadiness: FixtureReadiness = .idle
    private static let fixtureDefaults = UserDefaults(suiteName: "ATProtoDrive.Sample.\(UUID().uuidString)")!
    #endif

    init(
        publicRepositoryService: any PublicRepositoryServing,
        publicBlobService: any PublicBlobServing,
        recentRepositoryStore: RecentRepositoryStore,
        isFixtureMode: Bool = false
    ) {
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        let startInSpaces = env["ATPROTODRIVE_INITIAL_DESTINATION"] == "spaces"
        let isPublicBrowserFixture = env["ATPROTODRIVE_FIXTURE_MODE"] == "public-browser"
        let forceDeveloperTools = startInSpaces || isPublicBrowserFixture
        #else
        let startInSpaces = false
        let forceDeveloperTools = false
        #endif
        _session = State(initialValue: BrowserSession(
            selectedSource: startInSpaces || isFixtureMode ? nil : .global(.localDrive),
            forceDeveloperTools: forceDeveloperTools
        ))
        _publicRepositoryStore = State(initialValue: PublicRepositoryStore(
            service: publicRepositoryService,
            blobService: publicBlobService
        ))
        self.recentRepositoryStore = recentRepositoryStore
        self.isFixtureMode = isFixtureMode
    }

    var body: some View {
        Group {
            #if DEBUG
            if isFixtureMode {
                switch fixtureReadiness {
                case .idle, .loading:
                    ProgressView("Loading fixture...")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .ready:
                    MainWindowView(
                        session: session,
                        publicRepositoryStore: publicRepositoryStore,
                        recentRepositoryStore: recentRepositoryStore
                    )
                    .defaultAppStorage(Self.fixtureDefaults)
                    .environment(\.publicBlobPayloadService, PublicBrowserFixture.payloadService)
                    .accessibilityIdentifier("public-browser-ready")
                case .failed(let failure):
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text(failure.errorDescription ?? "Unknown failure")
                            .font(.headline)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                MainWindowView(
                    session: session,
                    publicRepositoryStore: publicRepositoryStore,
                    recentRepositoryStore: recentRepositoryStore
                )
            }
            #else
            MainWindowView(
                session: session,
                publicRepositoryStore: publicRepositoryStore,
                recentRepositoryStore: recentRepositoryStore
            )
            #endif
        }
        .background(
            WindowLifecycleBridge(
                session: session,
                isDocumentEdited: session.hasUnsavedChanges,
                coordinator: appCoordinator.lifecycle
            )
        )
        .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        .onOpenURL { url in
            if let backup = DriveArchive.OpenFile(url) {
                DriveAppCoordinator.activateMainWindow(openWindow: openWindow)
                pendingArchive = backup
            } else if let shareRef = DriveDeepLinkResolver.parseShareLinkURL(url) {
                DriveAppCoordinator.activateMainWindow(openWindow: openWindow)
                routeShareLink(shareRef, allowDeferUntilRestore: true)
            } else if let route = DriveDeepLinkRoute.parse(url) {
                handleDeepLink(route, allowDeferUntilRestore: true)
            } else if url.scheme?.caseInsensitiveCompare(DriveOAuthConfiguration.callbackScheme) == .orderedSame {
                Task {
                    do {
                        try await accountStore.handleCallback(url)
                    } catch {
                        // Error is already recorded in accountStore.oauthAttemptState for active sign-in / reconnect views.
                    }
                }
            }
        }
        .onChange(of: appCoordinator.deepLinkToken) { _, _ in
            if let route = appCoordinator.consumePendingDeepLink() {
                handleDeepLink(route, allowDeferUntilRestore: true)
            }
        }
        .onAppear {
            appCoordinator.lifecycle.registerWindow(session: session)
            if let route = appCoordinator.consumePendingDeepLink() {
                handleDeepLink(route, allowDeferUntilRestore: true)
            }
        }
        .onDisappear {
            appCoordinator.lifecycle.unregisterWindow(id: session.windowID)
        }
        .onChange(of: appCoordinator.hasCompletedInitialRestore) { _, restored in
            guard restored else { return }
            if let deferred = queuedDeepLink {
                queuedDeepLink = nil
                handleDeepLink(deferred, allowDeferUntilRestore: false)
            }
            if let pending = pendingShareLink {
                if let account = preferredAccount(for: pending) {
                    pendingShareLink = nil
                    shareLinkNotice = nil
                    openShareLink(pending, in: account)
                } else {
                    shareLinkNotice = "Connect an ATProto account to open this shared copy. Once signed in, ATProtoDrive will open it automatically."
                }
            }
        }
        .onChange(of: accountStore.accounts.count) { _, _ in
            if let deferred = queuedDeepLink {
                queuedDeepLink = nil
                handleDeepLink(deferred, allowDeferUntilRestore: !appCoordinator.hasCompletedInitialRestore)
            }
            if let pending = pendingShareLink, let account = preferredAccount(for: pending) {
                pendingShareLink = nil
                shareLinkNotice = nil
                openShareLink(pending, in: account)
            }
        }
        .onChange(of: accountStore.activeAccount?.id) { _, _ in
            if let pending = pendingShareLink, let account = preferredAccount(for: pending) {
                pendingShareLink = nil
                shareLinkNotice = nil
                openShareLink(pending, in: account)
            }
        }
        .alert(
            "Sign In to Open Shared Copy",
            isPresented: Binding(
                get: { shareLinkNotice != nil },
                set: { if !$0 { shareLinkNotice = nil } }
            )
        ) {
            Button("Sign In…") {
                shareLinkNotice = nil
                session.isAddAccountSheetPresented = true
            }
            Button("OK", role: .cancel) {
                shareLinkNotice = nil
            }
        } message: {
            if let shareLinkNotice {
                Text(shareLinkNotice)
            }
        }
        .sheet(item: $pendingArchive) { file in
            DriveArchiveSheet(source: nil, library: library, store: backupStore, queue: transferQueue, initialURL: file.url) { destination in
                session.selectSource(destination)
            }
        }
        #if DEBUG
        .onChange(of: accountStore.activeAccount?.id) { _, activeID in
            guard !isFixtureMode,
                  session.selectedSource == nil,
                  ProcessInfo.processInfo.environment["ATPROTODRIVE_INITIAL_DESTINATION"] == "spaces",
                  let activeID
            else { return }
            session.selectSource(.account(did: activeID, destination: .spaces))
        }
        .task {
            guard isFixtureMode, fixtureReadiness == .idle else { return }
            fixtureReadiness = .loading
            do {
                if ProcessInfo.processInfo.environment["ATPROTODRIVE_INITIAL_DESTINATION"] == "activity" {
                    transferQueue.seedActivitySample()
                    session.selectSource(.global(.localActivity))
                    fixtureReadiness = .ready
                    return
                }
                if library.isSample {
                    try await DriveSample.seed(library.disk)
                    session.selectSource(.global(.localDrive))
                    fixtureReadiness = .ready
                    if let rawTab = ProcessInfo.processInfo.environment["ATPROTODRIVE_OPEN_SETTINGS"]?.lowercased() {
                        let tab = DriveSettingsTab(rawValue: rawTab) ?? .finder
                        appCoordinator.prepareSettings(tab: tab)
                        openSettings()
                    }
                    return
                }
                try await PublicBrowserFixture.bootstrap(
                    session: session,
                    repositoryStore: publicRepositoryStore,
                    recentRepositoryStore: recentRepositoryStore,
                    showPublicFiles: ProcessInfo.processInfo.environment["ATPROTODRIVE_INITIAL_DESTINATION"] == "public-files"
                )
                fixtureReadiness = .ready
            } catch is CancellationError {
                fixtureReadiness = .idle
            } catch {
                let failure = BrowserFailure.normalize(error)
                fixtureReadiness = .failed(failure)
            }
        }
        #endif
    }

    private func handleDeepLink(_ route: DriveDeepLinkRoute, allowDeferUntilRestore: Bool) {
        switch route {
        case .open:
            DriveAppCoordinator.activateMainWindow(openWindow: openWindow)

        case .settings(let tab, let accountDID):
            appCoordinator.prepareSettings(tab: tab, accountDID: accountDID)
            NSApp.activate(ignoringOtherApps: true)
            openSettings()

        case .finderSync(let domainID, let connectAccount):
            DriveAppCoordinator.activateMainWindow(openWindow: openWindow)
            session.openFinderSyncUtility(
                selectingDomainID: domainID,
                showConnectAccount: connectAccount
            )

        case .reconnect(let accountDID):
            DriveAppCoordinator.activateMainWindow(openWindow: openWindow)
            let resolvedDID = accountDID
                ?? accountStore.reconnectRequiredAccounts.first?.id
                ?? accountStore.activeAccount?.id
                ?? accountStore.accounts.first?.id
            if let did = resolvedDID {
                if accountStore.account(for: did) == nil
                    && accountStore.reconnectRequiredAccount(for: did) == nil
                    && allowDeferUntilRestore && !appCoordinator.hasCompletedInitialRestore {
                    queuedDeepLink = route
                    return
                }
                session.goToLocation(.account(did: did, destination: .serverAndAccount))
            } else if allowDeferUntilRestore && !appCoordinator.hasCompletedInitialRestore {
                queuedDeepLink = route
            } else {
                appCoordinator.prepareSettings(tab: .accounts)
                openSettings()
            }

        case .backups(let accountDID):
            DriveAppCoordinator.activateMainWindow(openWindow: openWindow)
            if let accountDID {
                if accountStore.account(for: accountDID) == nil
                    && allowDeferUntilRestore && !appCoordinator.hasCompletedInitialRestore {
                    queuedDeepLink = route
                    return
                }
                session.goToLocation(.account(did: accountDID, destination: .backups))
            } else {
                session.goToLocation(.global(.recovery))
            }

        case .activity(let accountDID):
            DriveAppCoordinator.activateMainWindow(openWindow: openWindow)
            if let accountDID {
                if accountStore.account(for: accountDID) == nil
                    && allowDeferUntilRestore && !appCoordinator.hasCompletedInitialRestore {
                    queuedDeepLink = route
                    return
                }
                session.goToLocation(.account(did: accountDID, destination: .activity))
            } else {
                session.goToLocation(.global(.localActivity))
            }

        case .reveal(let target, let folderID, let itemID, let rawSection):
            DriveAppCoordinator.activateMainWindow(openWindow: openWindow)
            let resolved = resolveTarget(target, defaultToLocalWhenEmpty: true)
            if resolved == .unresolved {
                if allowDeferUntilRestore && !appCoordinator.hasCompletedInitialRestore {
                    queuedDeepLink = route
                }
                return
            }
            let section = rawSection.flatMap { raw in
                DriveSection.allCases.first { $0.rawValue.caseInsensitiveCompare(raw) == .orderedSame }
            } ?? .files
            let targetIdentity = targetIdentity(for: resolved, section: section)
            navigateToTarget(resolved, section: section, folderID: folderID, itemID: itemID)
            if let itemID, section == .files, folderID == nil, let targetIdentity {
                session.requestDriveAction(BrowserSession.DrivePendingAction(
                    targetSource: targetIdentity.source,
                    teamSpaceURI: targetIdentity.teamSpaceURI,
                    kind: .revealItem(itemID, preferredSection: section)
                ))
            }

        case .conflicts(let target, let itemID):
            DriveAppCoordinator.activateMainWindow(openWindow: openWindow)
            let conflictDID = finderController.statuses.values
                .first(where: { $0.state == .conflict })?.accountDID
            let resolved = resolveTarget(
                target,
                fallbackConflictDID: conflictDID,
                defaultToLocalWhenEmpty: false
            )
            if resolved == .unresolved {
                if allowDeferUntilRestore && !appCoordinator.hasCompletedInitialRestore {
                    queuedDeepLink = route
                }
                return
            }
            let targetIdentity = targetIdentity(for: resolved, section: .files)
            navigateToTarget(resolved, section: .files, folderID: nil, itemID: itemID)
            if let targetIdentity {
                session.requestDriveAction(BrowserSession.DrivePendingAction(
                    targetSource: targetIdentity.source,
                    teamSpaceURI: targetIdentity.teamSpaceURI,
                    kind: .openConflicts(itemID: itemID)
                ))
            }

        case .unlock(let target):
            DriveAppCoordinator.activateMainWindow(openWindow: openWindow)
            let lockedDID = finderController.statuses.values
                .first(where: { $0.state == .vaultLocked })?.accountDID
            let resolved = resolveTarget(
                target,
                fallbackConflictDID: lockedDID,
                defaultToLocalWhenEmpty: false
            )
            if resolved == .unresolved {
                if allowDeferUntilRestore && !appCoordinator.hasCompletedInitialRestore {
                    queuedDeepLink = route
                }
                return
            }
            let targetIdentity = targetIdentity(for: resolved, section: .files)
            navigateToTarget(resolved, section: .files, folderID: nil, itemID: nil)
            if let targetIdentity {
                session.requestDriveAction(BrowserSession.DrivePendingAction(
                    targetSource: targetIdentity.source,
                    teamSpaceURI: targetIdentity.teamSpaceURI,
                    kind: .focusUnlock
                ))
            }

        case .sync(let target):
            DriveAppCoordinator.activateMainWindow(openWindow: openWindow)
            let resolved = resolveTarget(target, defaultToLocalWhenEmpty: false)
            switch resolved {
            case .account(let did):
                session.requestDriveLens(.offlineSync, for: did)
            case .team(let accountDID, let spaceURI):
                navigateToTarget(.team(accountDID: accountDID, spaceURI: spaceURI), section: .files, folderID: nil, itemID: nil)
            case .local:
                session.goToLocation(.global(.localDrive))
            case .unresolved:
                if allowDeferUntilRestore && !appCoordinator.hasCompletedInitialRestore {
                    queuedDeepLink = route
                } else {
                    appCoordinator.prepareSettings(tab: .finder)
                    openSettings()
                }
            }
        }
    }

    private func resolveTarget(
        _ target: DriveDeepLinkTarget,
        fallbackConflictDID: String? = nil,
        defaultToLocalWhenEmpty: Bool
    ) -> DriveResolvedTarget {
        let statusAccountByDomainID = Dictionary(
            uniqueKeysWithValues: finderController.statuses.compactMap { key, status in
                status.accountDID.map { (key, $0) }
            }
        )
        return DriveDeepLinkResolver.resolve(
            target,
            accountDIDs: accountStore.accounts.map(\.id),
            reconnectAccountDIDs: accountStore.reconnectRequiredAccounts.map(\.id),
            enabledTeamDrives: finderController.config.enabledTeamDrives,
            statusAccountByDomainID: statusAccountByDomainID,
            fallbackConflictDID: fallbackConflictDID,
            defaultAccountDID: accountStore.activeAccount?.id ?? accountStore.accounts.first?.id,
            defaultToLocalWhenEmpty: defaultToLocalWhenEmpty
        )
    }

    private func targetIdentity(
        for resolved: DriveResolvedTarget,
        section: DriveSection
    ) -> (source: BrowserSource, teamSpaceURI: String?)? {
        switch resolved {
        case .local:
            return (section.localSource, nil)
        case .account(let did):
            return (.account(did: did, destination: .drive), nil)
        case .team(let accountDID, let spaceURI):
            return (.account(did: accountDID, destination: .teamDrives), spaceURI)
        case .unresolved:
            return nil
        }
    }

    private func navigateToTarget(
        _ resolved: DriveResolvedTarget,
        section: DriveSection,
        folderID: UUID?,
        itemID: UUID?
    ) {
        switch resolved {
        case .local:
            let source = section.localSource
            var path = BrowserPath(source: source)
            path.driveFolder = section == .files ? folderID : nil
            path.driveSelection = itemID
            path.driveSection = section.rawValue
            if session.selectedSource?.isLocalDrive == true {
                session.navigate(to: path)
            } else {
                session.selectSource(source)
                if path != BrowserPath(source: source) {
                    session.navigate(to: path)
                }
            }
        case .account(let did):
            let source = section.accountSource(for: did)
            var path = BrowserPath(source: source)
            path.driveFolder = section == .files ? folderID : nil
            path.driveSelection = itemID
            path.driveSection = section.rawValue
            if session.selectedSource?.accountDriveDID == did {
                session.navigate(to: path)
            } else {
                session.selectSource(source)
                if path != BrowserPath(source: source) {
                    session.navigate(to: path)
                }
            }
        case .team(let accountDID, let spaceURI):
            let source = BrowserSource.account(did: accountDID, destination: .teamDrives)
            var path = BrowserPath(source: source)
            path.driveTeamSpaceURI = spaceURI
            path.driveFolder = section == .files ? folderID : nil
            path.driveSelection = itemID
            path.driveSection = section.rawValue
            if session.selectedSource != source {
                session.selectSource(source)
            }
            session.navigate(to: path)
        case .unresolved:
            break
        }
    }

    private func preferredAccount(for shareRef: SpaceRef) -> AccountStore.Account? {
        if let active = accountStore.activeAccount {
            return active
        }
        return accountStore.accounts.first
    }

    private func routeShareLink(_ shareRef: SpaceRef, allowDeferUntilRestore: Bool) {
        if let account = preferredAccount(for: shareRef) {
            shareLinkNotice = nil
            openShareLink(shareRef, in: account)
        } else {
            pendingShareLink = shareRef
            if !allowDeferUntilRestore || appCoordinator.hasCompletedInitialRestore {
                shareLinkNotice = "Connect an ATProto account to open this shared copy. Once signed in, ATProtoDrive will open it automatically."
            }
        }
    }

    private func openShareLink(_ shareRef: SpaceRef, in account: AccountStore.Account) {
        let source: BrowserSource = .account(did: account.id, destination: .sharedDrive)
        session.selectSource(source)
        var path = BrowserPath(source: source)
        path.driveShareURI = shareRef.uriString()
        session.navigate(to: path)
    }
}

@MainActor
final class ATProtoDriveAppDelegate: NSObject, NSApplicationDelegate {
    static weak var sharedCoordinator: DriveAppCoordinator?
    weak var coordinator: DriveAppCoordinator?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let activeCoordinator = coordinator ?? Self.sharedCoordinator else {
            return .terminateNow
        }
        return activeCoordinator.lifecycle.handleApplicationShouldTerminate { shouldTerminate in
            sender.reply(toApplicationShouldTerminate: shouldTerminate)
        }
    }
}

public enum ATProtoDriveEntryPoint {
    @MainActor
    public static func run() {
        ATProtoDriveApp.main()
    }
}

struct ATProtoDriveApp: App {
    @NSApplicationDelegateAdaptor(ATProtoDriveAppDelegate.self) private var appDelegate
    static func isHostedTestLaunch(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        #if DEBUG
        return environment["ATPROTODRIVE_TEST_HOST"] == "1"
            || environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestSessionIdentifier"] != nil
        #else
        _ = environment
        return false
        #endif
    }
    @State private var accountStore: AccountStore
    @State private var transferQueue: TransferQueue
    @State private var backupStore: BackupStore
    @State private var driveLibrary: DriveLibrary
    @State private var finderController: DriveFinderController
    @State private var appCoordinator: DriveAppCoordinator
    private let publicRepositoryService: any PublicRepositoryServing
    private let publicBlobService: any PublicBlobServing
    private let recentRepositoryStore: RecentRepositoryStore
    private let isFixtureMode: Bool

    init() {
        let accounts = AccountStore()
        _accountStore = State(initialValue: accounts)
        let isTesting = Self.isHostedTestLaunch()
        if !isTesting {
            BlobPayloadService.sweepStalePreviewDirectories()
        }

        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        let driveSample = env["ATPROTODRIVE_FIXTURE_MODE"] == "drive"
        let fixtureMode = env["ATPROTODRIVE_FIXTURE_MODE"] == "public-browser" || driveSample
        self.isFixtureMode = fixtureMode
        if fixtureMode {
            self.publicRepositoryService = FixturePublicRepositoryService(
                fullFirstPage: env["ATPROTODRIVE_FIXTURE_FULL_PAGE"] == "1"
            )
            self.publicBlobService = FixturePublicBlobService()
            self.recentRepositoryStore = RecentRepositoryStore(
                persistence: MemoryRecentRepositoryPersistence()
            )
        } else {
            self.publicRepositoryService = PublicRepositoryService()
            self.publicBlobService = PublicBlobService()
            do {
                self.recentRepositoryStore = RecentRepositoryStore(
                    persistence: try FileRecentRepositoryPersistence.live()
                )
            } catch {
                self.recentRepositoryStore = RecentRepositoryStore(
                    persistence: MemoryRecentRepositoryPersistence()
                )
            }
        }
        #else
        let driveSample = false
        let fixtureMode = false
        self.isFixtureMode = false
        self.publicRepositoryService = PublicRepositoryService()
        self.publicBlobService = PublicBlobService()
        do {
            self.recentRepositoryStore = RecentRepositoryStore(
                persistence: try FileRecentRepositoryPersistence.live()
            )
        } catch {
            self.recentRepositoryStore = RecentRepositoryStore(
                persistence: MemoryRecentRepositoryPersistence()
            )
        }
        #endif

        let coordinator = DriveAppCoordinator()
        let queue: TransferQueue
        if fixtureMode || isTesting {
            _accountStore = State(initialValue: AccountStore(useLivePersistence: false))
            queue = TransferQueue.inMemory()
            let ephemeralBackupsDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("ATProtoDrive-EphemeralBackups-\(UUID().uuidString)", isDirectory: true)
            _backupStore = State(initialValue: BackupStore(rootDirectory: ephemeralBackupsDir))
            let sampleLibrary = DriveLibrary(
                root: FileManager.default.temporaryDirectory.appendingPathComponent("ATD-Sample-\(UUID().uuidString)"),
                isSample: driveSample
            )
            #if DEBUG
            if driveSample, let destination = env["ATPROTODRIVE_INITIAL_DESTINATION"] {
                sampleLibrary.sampleDocument = DriveLibrary.SampleDocument(rawValue: destination)
            }
            #endif
            queue.registerDriveDescriptorReplayer(library: sampleLibrary, accountStore: accounts)
            _driveLibrary = State(initialValue: sampleLibrary)
            _finderController = State(initialValue: DriveFinderController(library: sampleLibrary, isDisabled: true))
        } else {
            DriveSharedContainer.migrateLegacyLibraryIfNeeded()
            _accountStore = State(initialValue: AccountStore())
            queue = TransferQueue(restoreOnInit: false)
            _backupStore = State(initialValue: BackupStore())
            let liveLibrary = DriveLibrary()
            queue.registerDriveDescriptorReplayer(library: liveLibrary, accountStore: accounts)
            _driveLibrary = State(initialValue: liveLibrary)
            _finderController = State(initialValue: DriveFinderController(library: liveLibrary, isDisabled: false))
        }
        coordinator.lifecycle.attachTransferQueue(queue)
        ATProtoDriveAppDelegate.sharedCoordinator = coordinator
        _transferQueue = State(initialValue: queue)
        _appCoordinator = State(initialValue: coordinator)
    }

    var body: some Scene {
        WindowGroup(id: "main") {
            BrowserSceneRoot(
                publicRepositoryService: publicRepositoryService,
                publicBlobService: publicBlobService,
                recentRepositoryStore: recentRepositoryStore,
                isFixtureMode: isFixtureMode
            )
            .environment(accountStore)
            .environment(transferQueue)
            .environment(backupStore)
            .environment(driveLibrary)
            .environment(finderController)
            .environment(appCoordinator)
            .task {
                appDelegate.coordinator = appCoordinator
                appCoordinator.lifecycle.attachTransferQueue(transferQueue)
                let isTesting = Self.isHostedTestLaunch()
                if !isTesting {
                    Task.detached(priority: .utility) {
                        DriveDragExporter.cleanupStaleExports()
                    }
                }
                let runLiveStores = !isFixtureMode && !isTesting
                let accountStore = self.accountStore
                let controller = self.finderController
                let backupStore = self.backupStore
                let transferQueue = self.transferQueue
                let recentRepositoryStore = self.recentRepositoryStore
                if runLiveStores {
                    accountStore.onAccountRemoved = { [weak controller] did in
                        await controller?.handleAccountRemoved(did: did)
                    }
                    accountStore.onAccountAuthenticated = { [weak controller] did in
                        await controller?.handleAccountReconnected(did: did)
                    }
                }
                await Self.runStartupTasks(
                    runLiveStores: runLiveStores,
                    restoreAccountsAndFinder: {
                        await accountStore.restore()
                        await controller.syncAccountsManifest(
                            accountStore.accounts,
                            disconnectedAccounts: accountStore.disconnectedAccounts
                        )
                        await controller.refresh()
                    },
                    restoreTransfers: {
                        await transferQueue.restore()
                    },
                    reloadBackups: {
                        await backupStore.reload()
                    },
                    restoreRecentRepositories: {
                        await recentRepositoryStore.restore()
                    }
                )
                appCoordinator.hasCompletedInitialRestore = true
            }
        }
        .defaultSize(width: 1280, height: 800)
        .commands {
            BrowserCommands(
                accountStore: accountStore,
                recentRepositoryStore: recentRepositoryStore
            )
        }

        Settings {
            DriveSettingsView()
                .environment(accountStore)
                .environment(finderController)
                .environment(driveLibrary)
                .environment(appCoordinator)
                .environment(transferQueue)
        }

        MenuBarExtra(
            "ATProtoDrive",
            systemImage: finderController.menuBarSystemImage,
            isInserted: Binding(
                get: { finderController.showMenuBarExtra },
                set: { finderController.showMenuBarExtra = $0 }
            )
        ) {
            DriveMenuBarView()
                .environment(finderController)
                .environment(accountStore)
                .environment(appCoordinator)
        }
        .menuBarExtraStyle(.window)
    }

    @MainActor
    static func runStartupTasks(
        runLiveStores: Bool,
        restoreAccountsAndFinder: @escaping @MainActor @Sendable () async -> Void,
        restoreTransfers: @escaping @MainActor @Sendable () async -> Void = {},
        reloadBackups: @escaping @MainActor @Sendable () async -> Void,
        restoreRecentRepositories: @escaping @MainActor @Sendable () async -> Void
    ) async {
        if runLiveStores {
            async let accountsAndFinder: Void = restoreAccountsAndFinder()
            async let transfers: Void = restoreTransfers()
            async let backups: Void = reloadBackups()
            async let recents: Void = restoreRecentRepositories()
            _ = await (accountsAndFinder, transfers, backups, recents)
        } else {
            await restoreRecentRepositories()
        }
    }
}

// MARK: - Native macOS Settings Scene (⌘,)

struct DriveSettingsView: View {
    @Environment(AccountStore.self) private var accountStore
    @Environment(DriveFinderController.self) private var finderController
    @Environment(DriveLibrary.self) private var library
    @Environment(DriveAppCoordinator.self) private var appCoordinator
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var coordinator = appCoordinator
        TabView(selection: $coordinator.selectedSettingsTab) {
            DriveGeneralSettingsTab()
                .tabItem {
                    Label(DriveSettingsTab.general.title, systemImage: DriveSettingsTab.general.symbolName)
                }
                .tag(DriveSettingsTab.general)

            DriveFinderSettingsTab(openMainWindow: {
                DriveAppCoordinator.activateMainWindow(openWindow: openWindow)
            })
                .tabItem {
                    Label(DriveSettingsTab.finder.title, systemImage: DriveSettingsTab.finder.symbolName)
                }
                .tag(DriveSettingsTab.finder)

            DriveAccountsSettingsTab(openMainWindow: {
                DriveAppCoordinator.activateMainWindow(openWindow: openWindow)
            })
                .tabItem {
                    Label(DriveSettingsTab.accounts.title, systemImage: DriveSettingsTab.accounts.symbolName)
                }
                .tag(DriveSettingsTab.accounts)
        }
        .frame(width: 560, height: 460)
        .task {
            await finderController.refresh()
        }
    }
}

private struct DriveGeneralSettingsTab: View {
    @Environment(DriveFinderController.self) private var finderController
    @AppStorage("ATProtoDrive.showGrid") private var showGrid = false
    @AppStorage("ATProtoDrive.inspectorWidth") private var inspectorWidth = Double(DriveInspectorLayout.inspectorWidth)
    @AppStorage("ATProtoDrive.showRepresentedURL") private var showRepresentedURL = true
    @AppStorage(BrowserPreferences.showDeveloperToolsKey) private var showDeveloperTools = false

    var body: some View {
        Form {
            Section("File Browser") {
                Picker("Default view", selection: $showGrid) {
                    Label("List", systemImage: "list.bullet").tag(false)
                    Label("Grid", systemImage: "square.grid.2x2").tag(true)
                }
                .pickerStyle(.segmented)

                Toggle("Show Finder proxy icon in window titlebar", isOn: $showRepresentedURL)
                    .help("Displays the mounted CloudStorage folder icon next to the window title when a drive is mounted in Finder.")

                LabeledContent("Inspector width") {
                    HStack(spacing: 10) {
                        Text("\(Int(inspectorWidth.rounded())) pt")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                        Button("Reset Default") {
                            inspectorWidth = Double(DriveInspectorLayout.inspectorWidth)
                        }
                        .controlSize(.small)
                        .disabled(Int(inspectorWidth.rounded()) == Int(DriveInspectorLayout.inspectorWidth))
                    }
                }
            }

            Section("Menu Bar") {
                Toggle(
                    "Show ATProtoDrive in menu bar",
                    isOn: Binding(
                        get: { finderController.showMenuBarExtra },
                        set: { finderController.showMenuBarExtra = $0 }
                    )
                )
                .disabled(finderController.isDisabled)

                if finderController.isDisabled {
                    Text("Menu bar and Finder controls are paused during temporary sample sessions.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Developer Tools") {
                Toggle("Show Developer Tools", isOn: $showDeveloperTools)
                Text("Reveals AT Protocol inspection tools (Overview, Public Records, Public Files, Spaces, Private App State, Opened & Recent repositories, and direct URI actions) in the sidebar and menus.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Documentation") {
                LabeledContent("Offline recovery & Finder sync") {
                    Button("Open Files and Recovery Guide") {
                        DriveRecoveryResources.openGuide()
                    }
                    .controlSize(.small)
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct DriveFinderSettingsTab: View {
    @Environment(AccountStore.self) private var accountStore
    @Environment(DriveFinderController.self) private var finderController
    @Environment(DriveAppCoordinator.self) private var appCoordinator
    let openMainWindow: () -> Void
    @State private var isSyncingAll = false

    private var allPaused: Bool {
        finderController.config.syncPaused
            || (!finderController.config.enabledAccountDIDs.isEmpty
                && finderController.config.enabledAccountDIDs.allSatisfy {
                    finderController.config.pausedAccountDIDs.contains($0)
                })
    }

    var body: some View {
        Form {
            if finderController.isDisabled {
                Section {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Sample Session Active")
                                .font(.callout.weight(.medium))
                            Text("Finder File Provider mounting and background sync are disabled in temporary sample libraries.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "info.circle")
                            .foregroundStyle(DriveTheme.systemAccent)
                    }
                }
            }

            Section {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Finder & Sync Workspace")
                            .font(.callout.weight(.medium))
                        Text("Inspect local cache footprint, evict copies, re-index Finder, and clean up stale domains in the main window.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Button("Open Finder & Sync…") {
                        openMainWindow()
                        appCoordinator.dispatch(.finderSync(domainID: nil, connectAccount: false))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }

            Section("System Integration") {
                LabeledContent("File Provider Extension") {
                    HStack(spacing: 8) {
                        if finderController.hasDisabledMountedDomains {
                            Label("Approval Needed", systemImage: "exclamationmark.triangle.fill")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(DriveTheme.conflictAmber)
                            Button("Extensions Settings…") {
                                finderController.openExtensionsSettings()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        } else if !finderController.registeredDomainIDs.isEmpty {
                            Label("Active", systemImage: "checkmark.circle.fill")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(DriveTheme.encryptedGreen)
                        } else {
                            Text(finderController.isDisabled ? "Paused in sample" : "No drives mounted")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Button {
                            Task { await finderController.refresh() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.borderless)
                        .disabled(finderController.isDisabled)
                        .help("Refresh Finder status")
                        .accessibilityLabel("Refresh Finder status")
                    }
                }

                Toggle(
                    "Sync in background when ATProtoDrive is closed",
                    isOn: Binding(
                        get: { finderController.config.backgroundSyncEnabled },
                        set: { enabled in Task { await finderController.setBackgroundSyncEnabled(enabled) } }
                    )
                )
                .disabled(finderController.isDisabled)

                if finderController.agentStatus == .requiresApproval {
                    LabeledContent("Background Helper") {
                        HStack(spacing: 8) {
                            Label("Login Items Approval Required", systemImage: "person.badge.clock")
                                .font(.caption)
                                .foregroundStyle(DriveTheme.conflictAmber)
                            Button("Open Login Items…") {
                                finderController.openLoginItemsSettings()
                            }
                            .controlSize(.small)
                        }
                    }
                }

                Picker(
                    "Sync interval",
                    selection: Binding(
                        get: { finderController.config.clampedPollIntervalSeconds },
                        set: { seconds in Task { await finderController.setPollInterval(seconds) } }
                    )
                ) {
                    Text("Every 30 seconds").tag(30)
                    Text("Every 1 minute").tag(60)
                    Text("Every 5 minutes").tag(300)
                    Text("Every 15 minutes").tag(900)
                }
                .disabled(finderController.isDisabled)

                if !finderController.config.enabledAccountDIDs.isEmpty || !finderController.config.enabledTeamDrives.isEmpty {
                    LabeledContent("Cloud sync") {
                        HStack(spacing: 8) {
                            Button(allPaused ? "Resume All" : "Pause All") {
                                Task { await finderController.setSyncPaused(!allPaused) }
                            }
                            .controlSize(.small)
                            .disabled(finderController.isDisabled)

                            Button(isSyncingAll ? "Syncing…" : "Sync All Now") {
                                isSyncingAll = true
                                Task {
                                    defer { isSyncingAll = false }
                                    await finderController.syncAllNow(accounts: accountStore.accounts)
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(finderController.isDisabled || isSyncingAll)
                        }
                    }
                }
            }

            Section("Drives in Finder Sidebar") {
                localDriveRow

                ForEach(accountStore.accounts) { account in
                    accountDriveRow(account)
                }

                ForEach(finderController.config.enabledTeamDrives) { team in
                    teamDriveRow(team)
                }

                if accountStore.accounts.isEmpty {
                    Text("Sign in to an ATProto account under Accounts to mount My Drive or Team Drives in Finder.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let error = finderController.lastError, !error.isEmpty {
                Section("Last Error") {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(DriveTheme.destructiveRed)
                        .textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var localDriveRow: some View {
        let domainID = DriveDomainDescriptor.localDomainRawID
        let mounted = finderController.isMounted(for: nil)
        let busy = finderController.busyDomainIDs.contains(domainID)
        return HStack(spacing: 10) {
            Image(systemName: "internaldrive")
                .foregroundStyle(.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(DriveDomainDescriptor.localDisplayName)
                    .font(.body.weight(.medium))
                Text(mounted ? "Local library mounted in Finder" : "Local files on this Mac")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if mounted && !finderController.isDisabled {
                Button("Open") {
                    Task { await finderController.openInFinder(domainID: domainID) }
                }
                .controlSize(.small)
            }
            if busy {
                ProgressView().controlSize(.small)
            }
            Toggle("", isOn: Binding(
                get: { mounted },
                set: { enabled in Task { await finderController.setLocalDriveEnabled(enabled) } }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(finderController.isDisabled || busy)
        }
    }

    private func accountDriveRow(_ account: AccountStore.Account) -> some View {
        let domainID = finderController.domainID(for: account.id)
        let mounted = finderController.isMounted(for: account.id)
        let status = finderController.status(for: account.id)
        let paused = finderController.isPaused(accountDID: account.id)
        let effectiveState: DriveSyncHealthState? = mounted ? (paused ? .paused : (status?.state ?? .upToDate)) : nil
        let busy = finderController.busyDomainIDs.contains(domainID)

        return HStack(spacing: 10) {
            Image(systemName: "icloud")
                .foregroundStyle(DriveTheme.systemAccent)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(account.handle)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let effectiveState {
                    let pending = status?.pendingChangesCount ?? 0
                    Text(pending > 0 ? "\(effectiveState.displayLabel) · \(pending) pending" : effectiveState.displayLabel)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(healthColor(for: effectiveState))
                } else {
                    Text(account.id)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 8)
            if mounted && !finderController.isDisabled {
                Button(paused ? "Resume" : "Pause") {
                    Task { await finderController.setAccountSyncPaused(!paused, did: account.id) }
                }
                .controlSize(.small)

                Button("Open") {
                    Task { await finderController.openInFinder(domainID: domainID) }
                }
                .controlSize(.small)
            }
            if busy {
                ProgressView().controlSize(.small)
            }
            Toggle("", isOn: Binding(
                get: { mounted },
                set: { enabled in Task { await finderController.setAccountFinderEnabled(enabled, account: account) } }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(finderController.isDisabled || busy)
        }
    }

    private func teamDriveRow(_ team: DrivePersistedTeamDriveRecord) -> some View {
        let domainID = finderController.domainID(forTeamSpaceURI: team.spaceURI)
        let mounted = finderController.isMounted(forTeamSpaceURI: team.spaceURI)
        let paused = finderController.isPaused(accountDID: team.accountDID)
        let status = finderController.status(forTeamSpaceURI: team.spaceURI)
        let effectiveState: DriveSyncHealthState = paused ? .paused : (status?.state ?? .upToDate)
        let busy = finderController.busyDomainIDs.contains(domainID)
        let account = accountStore.account(for: team.accountDID)
        return HStack(spacing: 10) {
            Image(systemName: "person.3")
                .foregroundStyle(.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(team.displayName)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("Team Drive · \(effectiveState.displayLabel)")
                    .font(.caption)
                    .foregroundStyle(healthColor(for: effectiveState))
            }
            Spacer(minLength: 8)
            if mounted && !finderController.isDisabled {
                Button(paused ? "Resume" : "Pause") {
                    Task { await finderController.setAccountSyncPaused(!paused, did: team.accountDID) }
                }
                .controlSize(.small)

                Button("Open") {
                    Task { await finderController.openInFinder(domainID: domainID) }
                }
                .controlSize(.small)
            }
            if busy {
                ProgressView().controlSize(.small)
            }
            Toggle("", isOn: Binding(
                get: { mounted },
                set: { enabled in
                    Task {
                        await finderController.setTeamDriveFinderEnabled(
                            enabled,
                            teamRecord: team,
                            account: account
                        )
                    }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(finderController.isDisabled || busy)
        }
    }

    private func healthColor(for state: DriveSyncHealthState) -> Color {
        switch state {
        case .upToDate: DriveTheme.encryptedGreen
        case .syncing, .pendingUpload: DriveTheme.systemAccent
        case .conflict, .vaultLocked, .authRequired: DriveTheme.conflictAmber
        case .error: DriveTheme.destructiveRed
        case .offline, .limited, .paused: .secondary
        }
    }
}

private struct DriveAccountsSettingsTab: View {
    private struct PendingAccountRemoval: Identifiable {
        let id: String
        let handle: String
    }

    @Environment(AccountStore.self) private var accountStore
    @Environment(DriveAppCoordinator.self) private var appCoordinator
    @Environment(TransferQueue.self) private var transferQueue: TransferQueue?
    let openMainWindow: () -> Void
    @State private var retryingRestoreDIDs: Set<String> = []
    @State private var reconnectingDIDs: Set<String> = []
    @State private var removingDIDs: Set<String> = []
    @State private var feedbackMessages: [String: String] = [:]
    @State private var errorMessages: [String: String] = [:]
    @State private var pendingRemovalAccount: PendingAccountRemoval?

    private func isRowBusy(for did: String) -> Bool {
        retryingRestoreDIDs.contains(did)
            || reconnectingDIDs.contains(did)
            || removingDIDs.contains(did)
            || accountStore.isAwaitingOAuth(for: did)
    }

    private func displayHandle(for handle: String, did: String) -> String {
        let raw = handle.isEmpty ? did : handle
        if raw.hasPrefix("did:") || raw.hasPrefix("@") {
            return raw
        }
        return "@\(raw)"
    }

    private func effectiveErrorMessage(for did: String) -> String? {
        if let inline = errorMessages[did] {
            return inline
        }
        if case .failed(let targetDID, let message) = accountStore.oauthAttemptState,
           targetDID == did,
           !message.isEmpty {
            return message
        }
        return nil
    }

    var body: some View {
        Form {
            Section("Connected Accounts") {
                if accountStore.accounts.isEmpty && accountStore.reconnectRequiredAccounts.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("No ATProto accounts connected.")
                            .foregroundStyle(.secondary)
                        Text("Local files in On My Mac work offline without an account. Sign in to enable My Drive, Team Drives, and cloud Finder sync.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }

                ForEach(accountStore.accounts) { account in
                    let isBusy = isRowBusy(for: account.id)
                    let isRemoving = removingDIDs.contains(account.id)
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            Image(systemName: "person.crop.circle.fill")
                                .font(.title3)
                                .foregroundStyle(DriveTheme.systemAccent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(account.handle)
                                    .font(.body.weight(.medium))
                                    .lineLimit(1)
                                Text(account.id)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer(minLength: 8)
                        }

                        HStack(spacing: 8) {
                            Button("Open Drive") {
                                openMainWindow()
                                appCoordinator.dispatch(.reveal(
                                    target: DriveDeepLinkTarget(accountDID: account.id),
                                    folderID: nil,
                                    itemID: nil,
                                    section: "files"
                                ))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(isBusy)

                            Button("Server & Account") {
                                openMainWindow()
                                appCoordinator.dispatch(.reconnect(accountDID: account.id))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(isBusy)

                            Spacer(minLength: 0)

                            Button(isRemoving ? "Removing…" : "Remove Account", role: .destructive) {
                                pendingRemovalAccount = PendingAccountRemoval(id: account.id, handle: account.handle)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(isBusy)
                        }

                        rowStatusMessages(for: account.id)
                    }
                    .padding(.vertical, 2)
                }

                ForEach(accountStore.reconnectRequiredAccounts) { account in
                    let disconnected = accountStore.disconnectedAccount(for: account.id)
                    let isTransient = disconnected?.reason.isPotentiallyTransient ?? false
                    let isRetrying = retryingRestoreDIDs.contains(account.id)
                    let isReconnecting = reconnectingDIDs.contains(account.id) || accountStore.isAwaitingOAuth(for: account.id)
                    let isRemoving = removingDIDs.contains(account.id)
                    let isBusy = isRowBusy(for: account.id)
                    let highlighted = appCoordinator.highlightedSettingsAccountDID == account.id

                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(DriveTheme.conflictAmber)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(account.handle.isEmpty ? account.id : account.handle)
                                    .font(.body.weight(.medium))
                                    .lineLimit(1)
                                Text("Reconnect Required · \(account.reason)")
                                    .font(.caption)
                                    .foregroundStyle(DriveTheme.conflictAmber)
                                    .lineLimit(2)
                            }
                            Spacer(minLength: 8)
                        }

                        HStack(spacing: 8) {
                            if isTransient {
                                Button(isRetrying ? "Retrying…" : "Retry Restore") {
                                    performRetryRestore(for: account.id, handle: account.handle)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(isBusy)
                            } else {
                                Button(isRetrying ? "Retrying…" : "Retry Restore") {
                                    performRetryRestore(for: account.id, handle: account.handle)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(isBusy)
                            }

                            if isTransient {
                                Button(isReconnecting ? "Reconnecting…" : "Reconnect…") {
                                    performReconnect(for: account.id, handle: account.handle)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(isBusy)
                            } else {
                                Button(isReconnecting ? "Reconnecting…" : "Reconnect…") {
                                    performReconnect(for: account.id, handle: account.handle)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(isBusy)
                            }

                            Button("Server & Account") {
                                openMainWindow()
                                appCoordinator.dispatch(.reconnect(accountDID: account.id))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(isBusy)

                            Spacer(minLength: 0)

                            Button(isRemoving ? "Removing…" : "Remove Account", role: .destructive) {
                                pendingRemovalAccount = PendingAccountRemoval(id: account.id, handle: account.handle)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(isBusy)
                        }

                        rowStatusMessages(for: account.id)
                    }
                    .padding(.vertical, highlighted ? 6 : 2)
                }

                HStack {
                    Button("Manage in Finder & Sync…") {
                        openMainWindow()
                        appCoordinator.dispatch(.finderSync(domainID: nil, connectAccount: false))
                    }
                    .controlSize(.small)

                    Spacer()

                    Button("Connect Account in Workspace…", systemImage: "person.badge.plus") {
                        openMainWindow()
                        appCoordinator.dispatch(.finderSync(domainID: nil, connectAccount: true))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }

            Section("Encryption & Privacy") {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Labyrinth End-to-End Encryption")
                            .font(.callout.weight(.medium))
                        Text("My Drive, Team Drives, and .atdlock offline backups encrypt filenames, versions, and file blocks on this Mac before upload. Recovery codes stay in your macOS Keychain.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "lock.shield.fill")
                        .foregroundStyle(DriveTheme.vaultIndigoGradient)
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: accountStore.oauthAttemptState) { _, newState in
            switch newState {
            case .awaitingCallback(let targetDID, _, _, _):
                if let targetDID {
                    errorMessages.removeValue(forKey: targetDID)
                    feedbackMessages.removeValue(forKey: targetDID)
                }
            case .succeeded(let accountDID):
                errorMessages.removeValue(forKey: accountDID)
            case .idle, .failed:
                break
            }
        }
        .confirmationDialog(
            "Remove from ATProtoDrive",
            isPresented: Binding(
                get: { pendingRemovalAccount != nil },
                set: { if !$0 { pendingRemovalAccount = nil } }
            ),
            presenting: pendingRemovalAccount
        ) { target in
            Button("Remove from ATProtoDrive", role: .destructive) {
                pendingRemovalAccount = nil
                performRemove(did: target.id)
            }
            Button("Cancel", role: .cancel) {
                pendingRemovalAccount = nil
            }
        } message: { target in
            Text(ServerAndAccountView.removeConfirmationMessage(
                for: target.handle.isEmpty ? target.id : target.handle
            ))
        }
    }

    @ViewBuilder
    private func rowStatusMessages(for did: String) -> some View {
        if let feedback = feedbackMessages[did] {
            Label(feedback, systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(DriveTheme.encryptedGreen)
        }
        if let error = effectiveErrorMessage(for: did) {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(DriveTheme.destructiveRed)
        }
    }

    private func performRetryRestore(for did: String, handle: String) {
        retryingRestoreDIDs.insert(did)
        errorMessages.removeValue(forKey: did)
        feedbackMessages.removeValue(forKey: did)
        let displayName = displayHandle(for: handle, did: did)

        Task {
            defer { retryingRestoreDIDs.remove(did) }
            let restored = await accountStore.retryRestore(did: did)
            if restored {
                errorMessages.removeValue(forKey: did)
                feedbackMessages[did] = "Restored \(displayName)."
            } else {
                errorMessages[did] = "Couldn’t restore the saved session. Try Reconnect to sign in again."
            }
        }
    }

    private func performReconnect(for did: String, handle: String) {
        reconnectingDIDs.insert(did)
        errorMessages.removeValue(forKey: did)
        feedbackMessages.removeValue(forKey: did)
        let displayName = displayHandle(for: handle, did: did)

        Task {
            defer { reconnectingDIDs.remove(did) }
            do {
                try await accountStore.reconnect(did: did)
                errorMessages.removeValue(forKey: did)
                feedbackMessages[did] = "Reconnected \(displayName)."
            } catch DriveOAuthError.userCancelled {
                errorMessages[did] = "Reconnect was canceled."
            } catch {
                errorMessages[did] = "Reconnect failed: \(error.localizedDescription)"
            }
        }
    }

    private func performRemove(did: String) {
        guard appCoordinator.lifecycle.dirtyDraftNames().isEmpty else {
            errorMessages[did] = "Save or discard open drafts before removing an account."
            return
        }
        removingDIDs.insert(did)
        errorMessages.removeValue(forKey: did)
        feedbackMessages.removeValue(forKey: did)
        let queue = transferQueue

        Task {
            defer { removingDIDs.remove(did) }
            await accountStore.removeAccountSafely(did: did) { accountDIDs in
                _ = await queue?.markAccountsUnavailable(accountDIDs)
            }
            errorMessages.removeValue(forKey: did)
            feedbackMessages.removeValue(forKey: did)
        }
    }
}
