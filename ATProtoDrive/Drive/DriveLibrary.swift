import DriveCore
import Foundation
import Observation
import Petrel

/// The library owns storage and publishes invalidations. Navigation and selection
/// stay in their own window. Sign-in is never required to recover to this Mac.
@MainActor @Observable
final class DriveLibrary {
    let disk: DiskDriveStorage
    let backups: DriveBackupShelf
    private(set) var backupGeneration = 0
    private let offlineRoot: URL
    private struct TeamDriveCacheKey: Hashable {
        let accountID: String
        let spaceURI: String
    }

    @ObservationIgnored private var replicas: [String: DriveReplica] = [:]
    @ObservationIgnored private var cloudDrives: [String: (client: ObjectIdentifier, drive: any DriveCloudStorage)] = [:]
    @ObservationIgnored private var teamDrives: [TeamDriveCacheKey: (client: ObjectIdentifier, storage: TeamDriveStorage)] = [:]
    private(set) var changes: [String: Int] = [:]
    /// Counts how often each account's drive was deleted here, so that no window keeps showing the old one.
    private var restartCounts: [String: Int] = [:]
    /// When each account's server takes requests again, while something waits for it.
    private var waiting: [String: Date] = [:]
    let isSample: Bool

    #if DEBUG
    // Consumed once per temporary library. Opening a new window or refreshing
    // a sample must not bring back a sheet the reviewer dismissed.
    enum SampleDocument: String { case editor, inspector, comparison, move }
    @ObservationIgnored var sampleDocument: SampleDocument?
    #endif

    init(root: URL = DiskDriveStorage.liveRoot(), isSample: Bool = false) {
        disk = DiskDriveStorage(root: root)
        backups = DriveBackupShelf(root: root.appending(path: "Encrypted Backups", directoryHint: .isDirectory))
        offlineRoot = root.appending(path: "Offline", directoryHint: .isDirectory)
        self.isSample = isSample
    }

    func replica(for accountID: String) -> DriveReplica {
        if let current = replicas[accountID] { return current }
        let replica = DriveReplica(root: offlineRoot, account: accountID)
        replicas[accountID] = replica
        return replica
    }

    func hasOfflineReplica(for accountID: String) -> Bool {
        DriveReplica.hasLocalSnapshot(root: offlineRoot, account: accountID)
    }

    func replica(forTeamSpaceURI spaceURI: String) -> DriveReplica {
        replica(for: TeamDriveMetadata.replicaKey(for: spaceURI))
    }

    /// The account's drive, if it has been opened since the account last connected.
    func openDrive(for account: AccountStore.Account) -> (any DriveCloudStorage)? {
        guard let open = cloudDrives[account.id], open.client == ObjectIdentifier(account.client) else { return nil }
        return open.drive
    }

    /// Finds the account's drive and keeps it, so that every window shares what it has read. An account without
    /// one gets a storage v3 drive that still has to be created. Its requests wait when the server's limit is reached.
    func cloudDrive(for account: AccountStore.Account) async throws -> any DriveCloudStorage {
        if let open = openDrive(for: account) { return open }
        let id = account.id, restart = restarts(id)
        let (location, drive) = try await findDrive(for: account, policy: .wait { [weak self] until in
            await self?.setWaiting(until, for: id)
        })
        // Another window may have found it first.
        if let open = openDrive(for: account) { return open }
        // It may have been deleted during the search.
        guard restart == restarts(id) else { return try await cloudDrive(for: account) }
        if location != .none { keep(drive, for: account) }
        return drive
    }

    /// For Finder sync, which holds a lock that must not be kept while waiting for a server.
    func finderDrive(for account: AccountStore.Account) async throws -> any DriveCloudStorage {
        try await findDrive(for: account, policy: .stop).drive
    }

    func keep(_ drive: any DriveCloudStorage, for account: AccountStore.Account) {
        cloudDrives[account.id] = (ObjectIdentifier(account.client), drive)
    }

    /// Returns a cached `TeamDriveStorage` for `spaceURI` if opened for this account and active client.
    func openTeamDrive(for spaceURI: String, account: AccountStore.Account) -> TeamDriveStorage? {
        let canonical = TeamDriveLocalStore.normalizedSpaceURI(spaceURI)
        let key = TeamDriveCacheKey(accountID: account.id, spaceURI: canonical)
        guard let open = teamDrives[key], open.client == ObjectIdentifier(account.client) else { return nil }
        return open.storage
    }

    /// Returns a cached `TeamDriveStorage` wired to its isolated team replica (`DriveV3StateFile` and
    /// `DriveV3Journal`), creating and caching one if none is open for the current client identity.
    func teamDrive(for drive: TeamDriveMetadata, account: AccountStore.Account) throws -> TeamDriveStorage {
        try teamDrive(for: drive.spaceURI, groupDID: drive.groupDID, account: account)
    }

    func teamDrive(
        for spaceURI: String,
        groupDID: String,
        account: AccountStore.Account
    ) throws -> TeamDriveStorage {
        let canonical = TeamDriveLocalStore.normalizedSpaceURI(spaceURI)
        if let open = openTeamDrive(for: canonical, account: account) {
            return open
        }
        let ref = try SpaceRef(uriString: canonical)
        let canonicalURI = ref.uriString()
        if let open = openTeamDrive(for: canonicalURI, account: account) {
            return open
        }
        let replica = replica(forTeamSpaceURI: canonicalURI)
        let calls = DriveV3ClientCalls(client: account.client, did: account.id)
        let storage = try TeamDriveStorage(
            space: ref,
            groupDID: groupDID,
            calls: calls,
            replica: replica
        )
        keepTeamDrive(storage, for: account)
        return storage
    }

    func keepTeamDrive(_ storage: TeamDriveStorage, for account: AccountStore.Account) {
        let key = TeamDriveCacheKey(accountID: account.id, spaceURI: storage.spaceURI)
        teamDrives[key] = (ObjectIdentifier(account.client), storage)
    }

    private func findDrive(
        for account: AccountStore.Account, policy: DriveV3PacedHost.Policy
    ) async throws -> (location: DriveLocation, drive: any DriveCloudStorage) {
        let replica = replica(for: account.id)
        // An offline copy still opens when the server cannot answer.
        try? await DriveStartOver.live(account: account).finishIfInterrupted()
        let location = try await DriveLocator.live(client: account.client, did: account.id)
            .locate(hasCurrentCopy: replica.copiesCurrentDrive())
        if location == .current { return try (location, DriveSpaces(account: account).personal()) }
        return try (location, DriveV3Storage.personal(client: account.client, did: account.id, replica: replica, policy: policy))
    }

    func restarts(_ accountID: String) -> Int { restartCounts[accountID] ?? 0 }

    /// Every window looks for the account's drive again.
    func startedOver(_ accountID: String) {
        cloudDrives[accountID] = nil
        restartCounts[accountID, default: 0] += 1
        changed(accountID)
    }

    func setWaiting(_ until: Date?, for accountID: String?) { waiting[accountID ?? "local"] = until }

    func waits(_ accountID: String?) -> Date? { waiting[accountID ?? "local"] }
    func changed(_ accountID: String? = nil) {
        changes[accountID ?? "local", default: 0] += 1
    }

    func backupsChanged() { backupGeneration += 1 }

    func token(_ accountID: String?) -> Int { changes[accountID ?? "local"] ?? 0 }
}

extension DriveStartOver {
    static func live(account: AccountStore.Account) throws -> DriveStartOver {
        let client = account.client, did = account.id, flag = "drive.startingOver.\(did)"
        let calls = DriveV3ClientCalls(client: client, did: did)
        return try DriveStartOver(
            owner: did, spaces: [DriveLocator.currentSpace(did), DriveLocator.v3Space(did)],
            vaultStore: KeychainDriveVaultKeyStore(), marks: KeychainDriveV3MarkStore(),
            exists: { space in
                do {
                    _ = try await calls.getSpace(.init(space: space))
                    return true
                } catch let error as any DriveV3ServerError where error.name == "SpaceNotFound" {
                    return false
                }
            },
            delete: { try await DriveSpaces(account: account).deletePersonal($0) },
            isPending: { UserDefaults.standard.bool(forKey: flag) },
            setPending: { UserDefaults.standard.set($0, forKey: flag) }
        )
    }
}

private actor DriveOutcome<Value: Sendable> {
    private var result: Result<Value, any Error>?

    func set(_ outcome: Result<Value, any Error>) { result = outcome }

    func value() throws -> Value {
        guard let result else { throw CancellationError() }
        return try result.get()
    }
}

extension TransferQueue {
    /// Use the existing account-parking fence, cancellation and Activity view for
    /// file operations. Safe non-secret operations pass `allowRetry: true` and a
    /// `TransferRetryDescriptor` so transient failures retry automatically and
    /// interrupted jobs remain retryable after app relaunch. Secret-bearing backup
    /// and recovery flows keep `allowRetry: false` and never persist descriptors.
    @MainActor
    func driveOperation<Value: Sendable>(
        _ title: String, accounts: Set<String> = [], kind: TransferKind = .custom,
        recordDestination: Bool = false,
        allowRetry: Bool = false,
        retryDescriptor: TransferRetryDescriptor? = nil,
        onStart: (UUID) -> Void = { _ in },
        perform: @escaping @Sendable (@escaping DriveProgress) async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        let result = DriveOutcome<Value>()
        let id = enqueueAndRun(
            kind: kind,
            title: title,
            requiredAccountDIDs: accounts,
            allowRetry: allowRetry,
            retryDescriptor: allowRetry ? retryDescriptor : nil
        ) { report in
            do {
                report(.running, 0, nil)
                let value = try await perform { count, total in report(.running, count, total) }
                try Task.checkCancellation()
                await result.set(.success(value))
                // Temporary inputs (for example a downloaded archive) are never destinations.
                return recordDestination ? value as? URL : nil
            } catch {
                await result.set(.failure(error))
                throw error
            }
        }
        onStart(id)
        let finishedJob = await withTaskCancellationHandler {
            await waitForJob(id: id)
        } onCancel: {
            Task { @MainActor in self.cancel(jobID: id) }
        }
        try Task.checkCancellation()
        if let state = finishedJob?.state, state == .cancelled || state == .interrupted { throw CancellationError() }
        return try await result.value()
    }

    /// Registers a persistent Drive descriptor replayer backed by `DriveLibrary` and `AccountStore`.
    @MainActor
    func registerDriveDescriptorReplayer(library: DriveLibrary, accountStore: AccountStore) {
        registerDescriptorReplayer { [weak library, weak accountStore] record in
            guard let library, let accountStore, let descriptor = record.retryDescriptor else { return nil }
            return DriveTransferReplayer.operation(
                for: descriptor,
                library: library,
                accountStore: accountStore
            )
        }
    }
}

/// Reconstructs non-secret Drive `TransferOperation` closures from persisted
/// `TransferRetryDescriptor` values after app relaunch.
@MainActor
enum DriveTransferReplayer {
    nonisolated static func exportCatalog(
        from catalog: DriveCatalog,
        itemIDs: [UUID],
        versionID: UUID?
    ) throws -> DriveCatalog {
        if let versionID {
            guard itemIDs.count == 1,
                  let itemID = itemIDs.first,
                  let item = catalog.items[itemID],
                  !item.isFolder,
                  let version = item.versions.first(where: { $0.id == versionID }) else {
                throw DriveError.missing
            }
            var single = DriveCatalog()
            try single.insert(
                DriveItem(
                    parent: nil,
                    name: item.name,
                    kind: .file,
                    date: version.date,
                    versions: [version]
                )
            )
            return single
        }
        return try catalog.projection(of: Set(itemIDs))
    }

    static func operation(
        for descriptor: TransferRetryDescriptor,
        library: DriveLibrary,
        accountStore: AccountStore
    ) -> TransferOperation? {
        switch descriptor {
        case .driveUpload(let accountDID, let teamSpaceURI, let sourcePaths, let destinationFolderID, let replacingItemID, let starImported):
            guard teamSpaceURI == nil, !sourcePaths.isEmpty else { return nil }
            let account: AccountStore.Account?
            if let accountDID {
                guard let resolved = accountStore.account(for: accountDID) else { return nil }
                account = resolved
            } else {
                account = nil
            }
            let urls = sourcePaths.map { URL(fileURLWithPath: $0) }
            let disk = library.disk
            return { report in
                report(.running, 0, nil)
                let target: any DriveStorage
                if let account {
                    target = try await library.cloudDrive(for: account)
                } else {
                    target = disk
                }
                let latest = try await target.load()
                var result = try await DriveFiles.importItems(
                    urls,
                    into: destinationFolderID,
                    catalog: latest,
                    storage: target,
                    replacing: replacingItemID
                ) { done, total in
                    report(.running, done, total)
                }
                if starImported && !result.selection.isEmpty {
                    var starred = result.catalog
                    try starred.star(result.selection, value: true)
                    let saved = try await target.save(starred, replacing: result.catalog)
                    result = DriveChange(saved, result.selection)
                }
                await MainActor.run { library.changed(accountDID) }
                return nil
            }

        case .driveExport(let accountDID, let teamSpaceURI, let itemIDs, let destinationDirectoryPath, let versionID):
            guard teamSpaceURI == nil, !itemIDs.isEmpty else { return nil }
            let account: AccountStore.Account?
            if let accountDID {
                guard let resolved = accountStore.account(for: accountDID) else { return nil }
                account = resolved
            } else {
                account = nil
            }
            let destination = URL(fileURLWithPath: destinationDirectoryPath, isDirectory: true)
            let disk = library.disk
            return { report in
                report(.running, 0, nil)
                let source: any DriveStorage
                if let account {
                    source = try await library.cloudDrive(for: account)
                } else {
                    source = disk
                }
                let catalog = try await source.load()
                let subset = try exportCatalog(from: catalog, itemIDs: itemIDs, versionID: versionID)
                return try await DriveFiles.export(
                    subset,
                    from: source,
                    to: destination,
                    progress: { done, total in
                        report(.running, done, total)
                    }
                )
            }

        case .driveOfflineSync(let accountDID, let teamSpaceURI, let enable, let preserve):
            guard teamSpaceURI == nil, let accountDID, let account = accountStore.account(for: accountDID) else {
                return nil
            }
            let replica = library.replica(for: accountDID)
            let owner = replica.ownerKey
            let disk = library.disk
            return { report in
                report(.running, 0, nil)
                let remote = try await library.cloudDrive(for: account)
                if preserve {
                    _ = try await replica.preserveAndRefresh(with: remote, owner: owner, library: disk) { done, total in
                        report(.running, done, total)
                    }
                    await MainActor.run { library.changed() }
                } else {
                    _ = try await replica.sync(with: remote, owner: owner, enable: enable) { done, total in
                        report(.running, done, total)
                    }
                }
                await MainActor.run { library.changed(accountDID) }
                return nil
            }

        case .driveVerifyOffline(let accountDID, let teamSpaceURI):
            guard teamSpaceURI == nil, let accountDID, let account = accountStore.account(for: accountDID) else {
                return nil
            }
            let replica = library.replica(for: accountDID)
            let owner = replica.ownerKey
            return { report in
                report(.running, 0, nil)
                let remote = try await library.cloudDrive(for: account)
                _ = try await replica.verifyOfflineFiles(with: remote, owner: owner) { done, total in
                    report(.running, done, total)
                }
                return nil
            }

        case .driveFinderCompare:
            // Finder comparisons produce an interactive review plan that requires an active
            // browser review surface; do not silently discard the plan on background replay.
            return nil

        case .driveCopy(let sourceAccountDID, let sourceTeamSpaceURI, let destinationAccountDID, let itemIDs):
            guard sourceTeamSpaceURI == nil, !itemIDs.isEmpty else { return nil }
            let sourceAccount: AccountStore.Account?
            if let sourceAccountDID {
                guard let resolved = accountStore.account(for: sourceAccountDID) else { return nil }
                sourceAccount = resolved
            } else {
                sourceAccount = nil
            }
            let destinationAccount: AccountStore.Account?
            if let destinationAccountDID {
                guard let resolved = accountStore.account(for: destinationAccountDID) else { return nil }
                destinationAccount = resolved
            } else {
                destinationAccount = nil
            }
            let disk = library.disk
            return { report in
                report(.running, 0, nil)
                let source: any DriveStorage
                if let sourceAccount {
                    source = try await library.cloudDrive(for: sourceAccount)
                } else {
                    source = disk
                }
                let target: any DriveStorage
                if let destinationAccount {
                    target = try await library.cloudDrive(for: destinationAccount)
                } else {
                    target = disk
                }
                let snapshot = try await source.load()
                let base = try await target.load()
                _ = try await DriveCopy.transfer(
                    snapshot.projection(of: Set(itemIDs), currentOnly: false),
                    from: source,
                    to: target,
                    catalog: base,
                    parent: nil
                ) { done, total in
                    report(.running, done, total)
                }
                await MainActor.run { library.changed(destinationAccountDID) }
                return nil
            }
        }
    }
}
