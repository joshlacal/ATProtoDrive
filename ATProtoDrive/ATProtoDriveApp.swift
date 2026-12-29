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
                let runLiveStores = !isFixtureMode && !DriveSharedContainer.isTestingEnvironment()
                let accountStore = self.accountStore
                let finderController = self.finderController
                let backupStore = self.backupStore
                let recentRepositoryStore = self.recentRepositoryStore
                if runLiveStores {
                    accountStore.onAccountRemoved = { [weak finderController] did in
                        await finderController?.handleAccountRemoved(did: did)
                    }
                    accountStore.onAccountAuthenticated = { [weak finderController] did in
                        await finderController?.handleAccountReconnected(did: did)
                    }
                }
                await Self.runStartupTasks(
                    runLiveStores: runLiveStores,
                    restoreAccountsAndFinder: {
                        await accountStore.restore()
                        await finderController.syncAccountsManifest(accountStore.accounts)
                        await finderController.refresh()
                    },
                    reloadBackups: {
                        await backupStore.reload()
                    },
                    restoreRecentRepositories: {
                        await recentRepositoryStore.restore()
                    }
                )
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

    @MainActor
    static func runStartupTasks(
        runLiveStores: Bool,
        restoreAccountsAndFinder: @escaping @MainActor () async -> Void,
        reloadBackups: @escaping @MainActor () async -> Void,
        restoreRecentRepositories: @escaping @MainActor () async -> Void
    ) async {
        await withTaskGroup(of: Void.self) { group in
            if runLiveStores {
                group.addTask { @MainActor in
                    await restoreAccountsAndFinder()
                }
                group.addTask { @MainActor in
                    await reloadBackups()
                }
            }
            group.addTask { @MainActor in
                await restoreRecentRepositories()
            }
            await group.waitForAll()
        }
    }
}
