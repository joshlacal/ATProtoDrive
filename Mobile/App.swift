import DriveCore
import FileProvider
import SwiftUI
import UIKit
import OSLog

@main
struct DriveMobileApp: App {
    var body: some Scene {
        WindowGroup { DriveHome() }
    }
}

private struct WindowReader: UIViewRepresentable {
    final class Reader: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            ASWebAuthenticationSessionCoordinator.shared.presentingWindow = window
        }
    }
    func makeUIView(context: Context) -> Reader { Reader() }
    func updateUIView(_ view: Reader, context: Context) {}
}

/// Files can have edits that have not reached our replica. Keep the domain
/// registered even after successful logout so a racing save is never discarded.
@MainActor
enum MobileDisconnect {
    static func run(
        registered: Bool,
        enabled: Bool,
        deliver: () async throws -> Void,
        pending: () async throws -> Bool?,
        lock: () async throws -> Void,
        signOut: () async throws -> Void
    ) async throws {
        try Task.checkCancellation()
        guard registered == enabled else { throw DriveError.notConfigured }
        if registered { try await deliver() }
        try Task.checkCancellation()
        let before = try await pending()
        guard !registered || before != nil else { throw DriveError.notConfigured }
        guard before != true else { throw DriveError.pendingChanges }
        try Task.checkCancellation()
        try await lock()
        // An in-flight writer could have committed while we were locking.
        let after = try await pending()
        guard !registered || after != nil else { throw DriveError.notConfigured }
        guard after != true else { throw DriveError.pendingChanges }
        try Task.checkCancellation()
        try await signOut()
    }
}

@MainActor @Observable
private final class MobileDrive {
    let accounts = AccountStore()
    let store = DriveSharedConfigStore()
    var available = false
    var busy = false
    var message: String?
    var mounted = Set<String>()
    var unlocked = Set<String>()
    var statuses = [String: DriveDomainSyncStatus]()
    var sizes = [String: Int64]()
    private var restored = false
    private static let retryableErrors: [NSFileProviderError.Code] = [
        .notAuthenticated, .serverUnreachable, .cannotSynchronize,
    ]

    func perform(_ action: @escaping @MainActor () async throws -> Void) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            available = UIApplication.shared.isProtectedDataAvailable && DriveSharedContainer.mobileRoot != nil
            guard available else { return }
            try await action()
        } catch DriveError.vaultLocked {
            message = "Enter the recovery code from your Mac to unlock this drive."
        } catch DriveError.vaultMissing {
            message = "Set up an encrypted personal drive on your Mac first."
        } catch DriveError.invalidCode {
            message = "The recovery code didn’t match this drive."
        } catch is CancellationError {
        } catch DriveOAuthError.userCancelled {
        } catch {
            message = "Couldn’t finish. Check your connection, sign-in and recovery code, then try again. Pending changes stay on this device."
        }
        await reload()
    }

    func refresh() async {
        await perform {
            if !self.restored {
                await self.accounts.restore()
                self.restored = true
            }
            await self.reload()
            for account in self.accounts.accounts where self.unlocked.contains(account.id) && self.mounted.contains(account.id) {
                if Task.isCancelled { break }
                try? await self.sync(account)
            }
        }
    }

    func reload() async {
        unlocked = []
        statuses = [:]
        sizes = [:]
        mounted = []
        guard available, !accounts.accounts.isEmpty else { return }
        let domains = try? await NSFileProviderManager.domains()
        for account in accounts.accounts {
            let did = account.id
            let id = DriveDomainDescriptor.domainRawID(forAccountDID: did)
            if domains?.contains(where: { $0.identifier.rawValue == id }) == true,
               store.personalAccount(for: id) == did {
                mounted.insert(did)
            }
            guard (try? DriveDomainDescriptor.unlockedSpace(for: did, vault: KeychainDriveVaultKeyStore())) != nil else { continue }
            unlocked.insert(did)
            statuses[did] = store.loadStatus(for: id)
            sizes[did] = try? await replica(did).snapshot()?.catalog.byteCount
        }
    }

    private func replica(_ did: String) -> DriveReplica {
        DriveReplica(root: DriveSharedContainer.offlineRootURL(), account: did)
    }

    func unlock(_ account: AccountStore.Account, code: String) async throws {
        let storage = try await DriveSharedAuthClient.makePersonalStorage(for: account.id, replica: replica(account.id))
        guard try await storage.isEncrypted() else { throw DriveError.vaultMissing }
        try await storage.unlock(with: code)
        _ = try DriveDomainDescriptor.unlockedSpace(for: account.id, vault: KeychainDriveVaultKeyStore())
        if mounted.contains(account.id) {
            let id = DriveDomainDescriptor.domainRawID(forAccountDID: account.id)
            let domain = DriveDomainDescriptor.makeAccountDomain(did: account.id, handle: account.handle)
            try await NSFileProviderManager(for: domain)?.signalErrorResolved(NSFileProviderError(.notAuthenticated))
            DriveSignalLedger(root: store.root).record(.authResolved, scope: .domain(id))
            try await sync(account)
        }
    }

    func mount(_ account: AccountStore.Account) async throws {
        let did = account.id
        _ = try DriveDomainDescriptor.unlockedSpace(for: did, vault: KeychainDriveVaultKeyStore())
        let domain = DriveDomainDescriptor.makeAccountDomain(did: did, handle: account.handle)
        let id = domain.identifier.rawValue
        guard store.loadAccounts().contains(where: { $0.id == did }) else { throw DriveSyncAuthError.accountNotFound }
        let existing = try await NSFileProviderManager.domains().contains { $0.identifier == domain.identifier }
        _ = try await store.updateConfig { $0.enabledAccountDIDs.insert(did) }
        do {
            guard store.personalAccount(for: id) == did else { throw DriveSyncAuthError.accountNotFound }
            if !existing {
                try await NSFileProviderManager.add(domain)
            } else {
                guard let manager = NSFileProviderManager(for: domain) else { throw DriveError.notConfigured }
                try await manager.signalErrorResolved(NSFileProviderError(.notAuthenticated))
            }
        } catch {
            if !existing { _ = try await store.updateConfig { $0.enabledAccountDIDs.remove(did) } }
            throw error
        }
        try await sync(account)
    }

    func sync(_ account: AccountStore.Account) async throws {
        let did = account.id
        let domain = DriveDomainDescriptor.makeAccountDomain(did: did, handle: account.handle)
        let id = domain.identifier.rawValue
        let copy = replica(did)
        let config = store
        let engine = DriveFileProviderEngine(
            domainID: id, displayName: domain.displayName,
            backend: .cloud(accountDID: did, replica: copy, remoteProvider: {
                try await DriveSharedAuthClient.makePersonalStorage(for: did, replica: copy, configStore: config, acquireAuthLock: false)
            }, remoteLockURL: DriveCrossProcessLock.authLockURL(forAccountDID: did)),
            stateStore: DriveDomainStateStore(domainID: id, root: config.root), configStore: config)
        try await engine.ensureInitialized()
        _ = try await engine.syncWithRemote()
        guard let manager = NSFileProviderManager(for: domain) else { return }
        // Files holds a failed save until its error is cleared. A completed sync proves that the
        // vault, sign-in and server all work, so release saves stopped by any of them.
        for code in Self.retryableErrors {
            try? await manager.signalErrorResolved(NSFileProviderError(code))
        }
        try await manager.signalEnumerator(for: .workingSet)
    }

    func lock(_ did: String) async throws {
        let vault = KeychainDriveVaultKeyStore()
        for uri in try [DriveLocator.currentSpace(did).uriString(), DriveLocator.v3Space(did).uriString()] {
            try vault.removeRecoveryCode(for: uri)
            SpaceVaultLockRegistry.shared.lockSpace(uri)
        }
        await DriveSharedAuthClient.invalidateCachedStorage(for: did)
        try DriveV3StateFile(url: replica(did).stateFile, space: DriveLocator.v3Space(did).uriString()).remove()
        DriveSignalLedger(root: store.root).record(.configDidChange, scope: .domain(DriveDomainDescriptor.domainRawID(forAccountDID: did)))
    }

    func disconnect(_ did: String) async throws {
        let id = DriveDomainDescriptor.domainRawID(forAccountDID: did)
        do {
            let domain = try await NSFileProviderManager.domains().first { $0.identifier.rawValue == id }
            try await MobileDisconnect.run(
                registered: domain != nil,
                enabled: store.loadConfig().enabledAccountDIDs.contains(did),
                deliver: {
                    guard let domain, let manager = NSFileProviderManager(for: domain),
                          store.personalAccount(for: id) == did else { throw DriveError.notConfigured }
                    try await manager.waitForChanges(below: .rootContainer)
                },
                pending: { try await replica(did).snapshot()?.status.pending },
                lock: { try await lock(did) },
                signOut: {
                    _ = try await store.updateConfig { $0.enabledAccountDIDs.remove(did) }
                    await accounts.remove(did)
                }
            )
        } catch DriveError.pendingChanges {
            message = "Still connected. Unlock and sync pending changes before disconnecting."
        } catch {
            message = "Still connected. Close open documents, unlock the drive and sync in Files, then try again."
        }
    }
}

private struct DriveHome: View {
    @Environment(\.scenePhase) private var phase
    @State private var drive = MobileDrive()
    @State private var handle = ""
    @State private var removal: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Image(systemName: "externaldrive.badge.icloud")
                            .font(.largeTitle).foregroundStyle(.tint).accessibilityHidden(true)
                        Text("Your drive in Files").font(.title2.bold())
                        Text("Open and edit files from your encrypted personal drive. Changes sync with your Mac when you’re connected.")
                            .foregroundStyle(.secondary)
                    }.padding(.vertical, 8)
                }
                if !drive.available {
                    Section("Shared storage unavailable") {
                        Text("Unlock this device and retry. If this continues, the app and Files extension need matching App Group and Keychain access.")
                        Button("Check again") { Task { await drive.refresh() } }
                    }
                } else {
                    ForEach(drive.accounts.accounts) { account in
                        AccountSection(drive: drive, account: account) { removal = account.id }
                    }
                    ForEach(drive.accounts.reconnectRequiredAccounts) { account in
                        Section(account.handle) {
                            Button("Reconnect") {
                                Task {
                                    await drive.perform { try await drive.accounts.reconnect(did: account.id) }
                                    await drive.refresh()
                                }
                            }
                            Button("Disconnect", role: .destructive) { removal = account.id }
                        }
                    }
                    Section("Connect an account") {
                        TextField("Your handle, e.g. name.bsky.social", text: $handle)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button("Sign in with AT Protocol") {
                            Task {
                                await drive.perform {
                                    try await drive.accounts.signIn(handle: handle.trimmingCharacters(in: .whitespacesAndNewlines))
                                    handle = ""
                                }
                            }
                        }.disabled(handle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                Section("Set up Files") {
                    Label("Sign in with the same account you use on your Mac.", systemImage: "1.circle")
                    Label("Unlock with your recovery code and choose Add to Files.", systemImage: "2.circle")
                    Label("In Files, open Browse, tap the More button, then Edit. Turn on ATProtoDrive under Locations.", systemImage: "3.circle")
                }.foregroundStyle(.secondary)
            }
            .navigationTitle("ATProtoDrive")
            .toolbar { if drive.busy { ProgressView().accessibilityLabel("Working") } }
            .disabled(drive.busy)
            .refreshable { await drive.refresh() }
            .background(WindowReader())
            .task {
                Logger(subsystem: "blue.catbird.atprotodrive.mobile", category: "Lifecycle").info("Opening personal drive setup")
                await drive.refresh()
            }
            .onChange(of: phase) { _, value in
                if value == .active { Task { await drive.refresh() } }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
                drive.available = false
                drive.statuses = [:]
                drive.unlocked = []
                SpaceVaultLockRegistry.shared.lockAll()
                Task { await DriveSharedAuthClient.invalidateAllCachedStorage() }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                Task { await drive.refresh() }
            }
            .privacySensitive()
            .overlay { if phase != .active { Color(uiColor: .systemBackground).ignoresSafeArea() } }
            .alert("ATProtoDrive", isPresented: Binding(get: { drive.message != nil }, set: { if !$0 { drive.message = nil } })) {
                Button("OK") { drive.message = nil }
            } message: { Text(drive.message ?? "") }
            .confirmationDialog("Disconnect this account?", isPresented: Binding(
                get: { removal != nil }, set: { if !$0 { removal = nil } }), presenting: removal) { did in
                Button("Disconnect", role: .destructive) { Task { await drive.perform { try await drive.disconnect(did) } } }
            } message: { _ in
                Text("Close open documents first. The Files location and local copies stay on this device. Sign in with the same account and recovery code to resume syncing.")
            }
        }
    }
}

private struct AccountSection: View {
    let drive: MobileDrive
    let account: AccountStore.Account
    let disconnect: () -> Void
    @State private var code = ""

    var body: some View {
        let did = account.id
        Section {
            if drive.unlocked.contains(did) {
                if drive.mounted.contains(did) {
                    Label("Added to Files", systemImage: "folder.badge.checkmark")
                    if let size = drive.sizes[did] {
                        LabeledContent("Drive contents", value: ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                    }
                    if let status = drive.statuses[did] {
                        Label(status.state.displayLabel, systemImage: status.state.systemImage)
                        LabeledContent("Pending changes", value: String(status.pendingChangesCount))
                        ForEach(status.transferItems) { item in
                            LabeledContent(item.filename, value: item.state.rawValue)
                        }
                    }
                    Button("Sync now") { Task { await drive.perform { try await drive.sync(account) } } }
                } else {
                    Button("Add to Files") { Task { await drive.perform { try await drive.mount(account) } } }
                }
                Button("Lock drive") { Task { await drive.perform { try await drive.lock(did) } } }
            } else {
                SecureField("Recovery code", text: $code)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("Unlock drive") {
                    let value = code
                    code = ""
                    Task { await drive.perform { try await drive.unlock(account, code: value) } }
                }.disabled(code.isEmpty)
            }
            Button("Disconnect", role: .destructive, action: disconnect)
        } header: { Text(account.handle) } footer: {
            Text("Locking stops new access through ATProtoDrive. Files and other apps may keep copies they already opened.")
        }
    }
}
