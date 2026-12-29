//
//  BackupStore.swift
//  ATProtoDrive
//

import AppKit
import Foundation
import Observation
import OSLog
import Petrel
import UniformTypeIdentifiers

private let backupStoreLogger = Logger(subsystem: "blue.catbird.atprotodrive", category: "Backups")

@MainActor
@Observable
public final class BackupStore {
    public let rootDirectory: URL
    public let service: BackupService

    public private(set) var packages: [BackupPackageSummary] = []
    public private(set) var isLoading: Bool = false
    public private(set) var isCreatingBackup: Bool = false
    public private(set) var error: String?
    public private(set) var verificationReports: [UUID: BackupVerificationReport] = [:]
    public private(set) var verifyingPackageIDs: Set<UUID> = []

    @ObservationIgnored private var reloadGeneration: UInt64 = 0
    @ObservationIgnored private let listPackagesOperation: @Sendable (BackupService, URL) async throws -> [BackupPackageSummary]

    nonisolated private static func runOffMainActor<T: Sendable>(
        priority: TaskPriority = .userInitiated,
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let task = Task.detached(priority: priority) {
            try Task.checkCancellation()
            return try operation()
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    public static func defaultRootDirectory() -> URL {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )) ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("ATProtoDrive", isDirectory: true)
            .appendingPathComponent("Backups", isDirectory: true)
    }

    public init(
        rootDirectory: URL = BackupStore.defaultRootDirectory(),
        service: BackupService = BackupService()
    ) {
        self.rootDirectory = rootDirectory
        self.service = service
        self.listPackagesOperation = { service, rootDirectory in
            try await BackupStore.runOffMainActor {
                try service.listPackages(in: rootDirectory)
            }
        }
    }

    init(
        rootDirectory: URL = BackupStore.defaultRootDirectory(),
        service: BackupService = BackupService(),
        listPackagesOperation: @escaping @Sendable (BackupService, URL) async throws -> [BackupPackageSummary]
    ) {
        self.rootDirectory = rootDirectory
        self.service = service
        self.listPackagesOperation = listPackagesOperation
    }

    // MARK: - Reload & Filtering

    public func reload() async {
        reloadGeneration &+= 1
        let generation = reloadGeneration
        isLoading = true

        let service = self.service
        let rootDirectory = self.rootDirectory
        let listPackagesOperation = self.listPackagesOperation

        do {
            let loaded = try await listPackagesOperation(service, rootDirectory)
            guard generation == reloadGeneration else { return }
            packages = loaded
            error = nil

            let validIDs = Set(loaded.map(\.id))
            verificationReports = verificationReports.filter { validIDs.contains($0.key) }
            isLoading = false
        } catch is CancellationError {
            if generation == reloadGeneration {
                isLoading = false
            }
        } catch {
            guard generation == reloadGeneration else { return }
            self.error = error.localizedDescription
            isLoading = false
            let errorSummary = error.redactedLogSummary
            backupStoreLogger.error("Failed to reload backups: \(errorSummary, privacy: .public)")
        }
    }

    public func packages(forAccountDID did: String) -> [BackupPackageSummary] {
        packages.filter { Self.package($0, matchesAccountDID: did) }
    }

    public func otherPackages(excludingAccountDID did: String) -> [BackupPackageSummary] {
        packages.filter { !Self.package($0, matchesAccountDID: did) }
    }

    nonisolated public static func package(_ package: BackupPackageSummary, matchesAccountDID did: String) -> Bool {
        if package.manifest.did == did {
            return true
        }
        switch package.manifest.accessClassification.unwrappedOriginal {
        case .publicRepository(let repoDID):
            return repoDID == did
        case .permissionedSpace(let spaceURI, let writerDID):
            let ref = try? SpaceRef(uriString: LegacySpaceURI.normalized(spaceURI))
            return writerDID == did || ref?.spaceDID == did
        case .privateAppState(_, let accountDID):
            return accountDID == did
        case .localBackup:
            return false
        }
    }

    // MARK: - Backup Creation

    @discardableResult
    public func createPublicBackup(
        did: String,
        handle: String? = nil,
        pdsURL: URL,
        progressHandler: BackupService.Operations.ProgressHandler? = nil
    ) async throws -> BackupPackageSummary {
        isCreatingBackup = true
        error = nil
        defer { isCreatingBackup = false }

        do {
            let summary = try await service.createPublicBackup(
                did: did,
                handle: handle,
                pdsURL: pdsURL,
                rootDirectory: rootDirectory,
                progressHandler: progressHandler
            )
            await reload()
            verificationReports[summary.id] = BackupVerificationReport(
                isValid: true,
                tier: summary.manifest.verificationTier ?? .cryptographicallyVerified,
                carSHA256Matches: true,
                manifestValid: true,
                recordCount: summary.manifest.recordCount,
                commitRev: summary.manifest.commitRev,
                verifiedSigningKeyMultibase: summary.manifest.verifiedSigningKeyMultibase,
                issues: []
            )
            backupStoreLogger.info(
                "Created public backup \(summary.packageURL.lastPathComponent, privacy: .private(mask: .hash)) (\(summary.manifest.recordCount, privacy: .public) records)"
            )
            return summary
        } catch {
            self.error = error.localizedDescription
            let errorSummary = error.redactedLogSummary
            backupStoreLogger.error("Public backup failed: \(errorSummary, privacy: .public)")
            throw error
        }
    }

    @discardableResult
    public func createSpaceBackup(
        space: SpaceItem,
        repo: RepoEntry,
        account: AccountStore.Account,
        progressHandler: BackupService.Operations.ProgressHandler? = nil
    ) async throws -> BackupPackageSummary {
        isCreatingBackup = true
        error = nil
        defer { isCreatingBackup = false }

        do {
            let summary = try await service.createSpaceBackup(
                space: space,
                repo: repo,
                account: account,
                rootDirectory: rootDirectory,
                progressHandler: progressHandler
            )
            await reload()
            verificationReports[summary.id] = BackupVerificationReport(
                isValid: true,
                tier: .cryptographicallyVerified,
                carSHA256Matches: true,
                manifestValid: true,
                recordCount: summary.manifest.recordCount,
                commitRev: summary.manifest.commitRev,
                issues: []
            )
            backupStoreLogger.info(
                "Created space backup \(summary.packageURL.lastPathComponent, privacy: .private(mask: .hash)) (\(summary.manifest.recordCount, privacy: .public) records)"
            )
            return summary
        } catch {
            self.error = error.localizedDescription
            let errorSummary = error.redactedLogSummary
            backupStoreLogger.error("Space backup failed: \(errorSummary, privacy: .public)")
            throw error
        }
    }

    /// Injectable Space backup entry point for offline unit tests.
    @discardableResult
    public func createSpaceBackup(
        space: SpaceItem,
        repo: RepoEntry,
        accountDID: String,
        fallbackOwnPDSURL: URL? = nil,
        clientGetRepo: @escaping @Sendable (_ space: SpaceRef, _ repoDID: DID) async throws -> (responseCode: Int, data: Data?),
        resolveDIDToPDS: @escaping @Sendable (_ did: String) async throws -> URL,
        credentialGet: @escaping @Sendable (_ url: URL, _ space: SpaceRef) async throws -> (responseCode: Int, data: Data),
        progressHandler: BackupService.Operations.ProgressHandler? = nil
    ) async throws -> BackupPackageSummary {
        isCreatingBackup = true
        error = nil
        defer { isCreatingBackup = false }

        do {
            let summary = try await service.createSpaceBackup(
                space: space,
                repo: repo,
                accountDID: accountDID,
                fallbackOwnPDSURL: fallbackOwnPDSURL,
                rootDirectory: rootDirectory,
                clientGetRepo: clientGetRepo,
                resolveDIDToPDS: resolveDIDToPDS,
                credentialGet: credentialGet,
                progressHandler: progressHandler
            )
            await reload()
            verificationReports[summary.id] = BackupVerificationReport(
                isValid: true,
                tier: .cryptographicallyVerified,
                carSHA256Matches: true,
                manifestValid: true,
                recordCount: summary.manifest.recordCount,
                commitRev: summary.manifest.commitRev,
                issues: []
            )
            return summary
        } catch {
            self.error = error.localizedDescription
            throw error
        }
    }

    // MARK: - Verification, Offline Reading, Trash, Reveal & Export

    @discardableResult
    public func verify(
        package: BackupPackageSummary,
        policy: BackupVerificationPolicy = .onlineCryptographic
    ) async throws -> BackupVerificationReport {
        verifyingPackageIDs.insert(package.id)
        defer { verifyingPackageIDs.remove(package.id) }

        do {
            let report = try await service.verifyPackage(at: package.packageURL, policy: policy)
            verificationReports[package.id] = report
            return report
        } catch {
            self.error = error.localizedDescription
            throw error
        }
    }

    public func loadRecords(for package: BackupPackageSummary) async throws -> [BackupRecordEntry] {
        let service = self.service
        let packageURL = package.packageURL
        return try await Self.runOffMainActor {
            try service.loadRecords(at: packageURL)
        }
    }

    public func trash(package: BackupPackageSummary) async throws {
        let service = self.service
        let packageURL = package.packageURL
        do {
            try await Self.runOffMainActor {
                try service.moveToTrash(packageURL: packageURL)
            }
            reloadGeneration &+= 1
            isLoading = false
            packages.removeAll { $0.id == package.id }
            verificationReports.removeValue(forKey: package.id)
            error = nil
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            self.error = error.localizedDescription
            throw error
        }
    }

    public func revealInFinder(package: BackupPackageSummary) {
        NSWorkspace.shared.activateFileViewerSelecting([package.packageURL])
    }

    @discardableResult
    public func export(package: BackupPackageSummary, to destinationURL: URL) async throws -> URL {
        let service = self.service
        let packageURL = package.packageURL
        return try await Self.runOffMainActor {
            try service.copyPackage(from: packageURL, to: destinationURL)
        }
    }

    @discardableResult
    public func exportToFolder(package: BackupPackageSummary) async throws -> URL? {
        let savePanel = NSSavePanel()
        savePanel.title = "Export Backup Package"
        savePanel.message = "Choose a destination to copy this verified .atprotodrivebackup package."
        savePanel.nameFieldStringValue = package.packageURL.lastPathComponent
        savePanel.canCreateDirectories = true
        savePanel.isExtensionHidden = false

        guard savePanel.runModal() == .OK, let targetURL = savePanel.url else {
            return nil
        }
        return try await export(package: package, to: targetURL)
    }

    // MARK: - Snapshot Timeline, Diffing & Selective Export

    /// Returns all local snapshots for the same account or Space ordered chronologically (`createdAt` ascending).
    public func timelinePackages(matching package: BackupPackageSummary) -> [BackupPackageSummary] {
        let matching = packages.filter { candidate in
            if package.manifest.isSpaceBackup {
                guard candidate.manifest.isSpaceBackup else { return false }
                let lhsSpace = package.manifest.spaceURI.map(LegacySpaceURI.normalized)
                let rhsSpace = candidate.manifest.spaceURI.map(LegacySpaceURI.normalized)
                return lhsSpace == rhsSpace && candidate.manifest.did == package.manifest.did
            } else {
                return !candidate.manifest.isSpaceBackup && candidate.manifest.did == package.manifest.did
            }
        }
        var combined = matching
        if !combined.contains(where: { $0.id == package.id }) {
            combined.append(package)
        }
        return combined.sorted { lhs, rhs in
            if lhs.manifest.createdAt != rhs.manifest.createdAt {
                return lhs.manifest.createdAt < rhs.manifest.createdAt
            }
            return lhs.packageURL.lastPathComponent < rhs.packageURL.lastPathComponent
        }
    }

    /// Computes a 100% offline diff between two local snapshots.
    public func computeDiff(
        baseline: BackupPackageSummary,
        target: BackupPackageSummary
    ) throws -> BackupSnapshotDiff {
        try service.diffSnapshots(
            baselinePackageURL: baseline.packageURL,
            targetPackageURL: target.packageURL
        )
    }

    /// Fetches live records for the target repository or Space for live comparison.
    public func fetchLiveRecords(
        for package: BackupPackageSummary,
        account: AccountStore.Account?
    ) async throws -> [BackupRecordEntry] {
        try await service.fetchLiveRecords(for: package.manifest, account: account)
    }

    /// Exports only the selected records (and referenced blob metadata) to `destinationURL`.
    @discardableResult
    public func exportSelectedRecords(
        _ records: [BackupRecordEntry],
        from package: BackupPackageSummary,
        to destinationURL: URL,
        precomputedBlobsByCID: [String: [BackupReferencedBlob]] = [:]
    ) async throws -> BackupSelectiveExportSummary {
        let service = self.service
        let packageURL = package.packageURL
        return try await Self.runOffMainActor {
            try service.exportSelectedRecords(
                records,
                from: packageURL,
                to: destinationURL,
                precomputedBlobsByCID: precomputedBlobsByCID
            )
        }
    }

    /// Prompts via `NSSavePanel` and writes only the selected records to a chosen folder.
    @discardableResult
    public func exportSelectedRecordsToFolder(
        _ records: [BackupRecordEntry],
        from package: BackupPackageSummary,
        precomputedBlobsByCID: [String: [BackupReferencedBlob]] = [:]
    ) async throws -> BackupSelectiveExportSummary? {
        guard !records.isEmpty else {
            throw BackupError.exportFailed("Select at least one record to export.")
        }
        let savePanel = NSSavePanel()
        savePanel.title = "Export Selected Records"
        savePanel.message = "Choose a destination folder for the \(records.count) selected \(records.count == 1 ? "record" : "records"). The original .atprotodrivebackup package remains untouched."
        let baseTarget = BackupService.sanitizeFilenameComponent(package.manifest.displayTarget)
        savePanel.nameFieldStringValue = "\(baseTarget)-selected-\(records.count)"
        savePanel.canCreateDirectories = true
        savePanel.isExtensionHidden = false

        guard savePanel.runModal() == .OK, let targetURL = savePanel.url else {
            return nil
        }
        return try await exportSelectedRecords(
            records,
            from: package,
            to: targetURL,
            precomputedBlobsByCID: precomputedBlobsByCID
        )
    }

    /// Creates an AppKit `NSFilePromiseProvider` for Finder drag-out of selected records.
    public func makeFilePromiseProvider(
        for records: [BackupRecordEntry],
        suggestedName: String? = nil
    ) -> NSFilePromiseProvider {
        let delegate = BackupExportFilePromiseDelegate(records: records, suggestedName: suggestedName)
        let fileType = records.count == 1 ? UTType.json.identifier : UTType.folder.identifier
        let provider = NSFilePromiseProvider(fileType: fileType, delegate: delegate)
        provider.userInfo = delegate
        return provider
    }

    public func clearError() {
        error = nil
    }
}
