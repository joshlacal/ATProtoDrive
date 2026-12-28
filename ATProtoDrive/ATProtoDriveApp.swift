//
//  ATProtoDriveApp.swift
//  ATProtoDrive
//

import SwiftUI
import Petrel
import SwanSpaces

@MainActor
private struct BrowserSceneRoot: View {
    @Environment(AccountStore.self) private var accountStore
    @Environment(DriveLibrary.self) private var library
    @Environment(BackupStore.self) private var backupStore
    @Environment(TransferQueue.self) private var transferQueue
    @State private var pendingArchive: DriveArchive.OpenFile?
    @State private var pendingShareLink: SpaceRef?
    @State private var shareLinkNotice: String?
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
        let startInSpaces = ProcessInfo.processInfo.environment["ATPROTODRIVE_INITIAL_DESTINATION"] == "spaces"
        #else
        let startInSpaces = false
        #endif
        _session = State(initialValue: BrowserSession(selectedSource: startInSpaces || isFixtureMode ? nil : .global(.localDrive)))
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
        .onOpenURL { url in
            if let backup = DriveArchive.OpenFile(url) {
                pendingArchive = backup
            } else if let shareRef = DriveShareLink.parse(url) {
                routeShareLink(shareRef)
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
        .onChange(of: accountStore.accounts.count) { _, _ in
            if let pending = pendingShareLink, let account = preferredAccount(for: pending) {
                pendingShareLink = nil
                openShareLink(pending, in: account)
            }
        }
        .onChange(of: accountStore.activeAccount?.id) { _, _ in
            if let pending = pendingShareLink, let account = preferredAccount(for: pending) {
                pendingShareLink = nil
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
                session.selectSource(.global(.addAccount))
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
            DriveArchiveSheet(source: nil, library: library, store: backupStore, queue: transferQueue, initialURL: file.url) {
                session.selectSource(.global(.localDrive))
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

    private func preferredAccount(for shareRef: SpaceRef) -> AccountStore.Account? {
        if let active = accountStore.activeAccount {
            return active
        }
        return accountStore.accounts.first
    }

    private func routeShareLink(_ shareRef: SpaceRef) {
        if let account = preferredAccount(for: shareRef) {
            openShareLink(shareRef, in: account)
        } else {
            pendingShareLink = shareRef
            shareLinkNotice = "Connect an ATProto account to open this shared copy. Once signed in, ATProtoDrive will open it automatically."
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

@main
struct ATProtoDriveApp: App {
    @State private var accountStore = AccountStore()
    @State private var transferQueue: TransferQueue
    @State private var backupStore: BackupStore
    @State private var driveLibrary: DriveLibrary
    @State private var finderController: DriveFinderController
    private let publicRepositoryService: any PublicRepositoryServing
    private let publicBlobService: any PublicBlobServing
    private let recentRepositoryStore: RecentRepositoryStore
    private let isFixtureMode: Bool

    init() {
        let isTesting = DriveSharedContainer.isTestingEnvironment()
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

        if fixtureMode || isTesting {
            _transferQueue = State(initialValue: TransferQueue.inMemory())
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
            _driveLibrary = State(initialValue: sampleLibrary)
            _finderController = State(initialValue: DriveFinderController(library: sampleLibrary, isDisabled: true))
        } else {
            DriveSharedContainer.migrateLegacyLibraryIfNeeded()
            _transferQueue = State(initialValue: TransferQueue())
            _backupStore = State(initialValue: BackupStore())
            let liveLibrary = DriveLibrary()
            _driveLibrary = State(initialValue: liveLibrary)
            _finderController = State(initialValue: DriveFinderController(library: liveLibrary, isDisabled: false))
        }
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
            .task {
                if !isFixtureMode && !DriveSharedContainer.isTestingEnvironment() {
                    accountStore.onAccountRemoved = { [weak finderController] did in
                        await finderController?.handleAccountRemoved(did: did)
                    }
                    accountStore.onAccountAuthenticated = { [weak finderController] did in
                        await finderController?.handleAccountReconnected(did: did)
                    }
                    await accountStore.restore()
                    await finderController.syncAccountsManifest(accountStore.accounts)
                    await finderController.refresh()
                    await backupStore.reload()
                }
                await recentRepositoryStore.restore()
            }
        }
        .defaultSize(width: 1280, height: 800)
        .commands {
            BrowserCommands()
        }

        MenuBarExtra(
            "ATProtoDrive",
            systemImage: finderController.aggregateHealthState.systemImage,
            isInserted: Binding(
                get: { finderController.showMenuBarExtra },
                set: { finderController.showMenuBarExtra = $0 }
            )
        ) {
            DriveMenuBarView()
                .environment(finderController)
                .environment(accountStore)
        }
        .menuBarExtraStyle(.window)
    }
}
