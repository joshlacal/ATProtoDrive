import Foundation
import Observation

/// Provenance metadata for a single unlocked Drive workspace indexed in memory.
struct DriveSearchWorkspace: Hashable, Identifiable, Sendable {
    enum Kind: Hashable, Sendable {
        case local
        case personalDrive(accountDID: String)
        case teamDrive(accountDID: String, spaceURI: String)
        case sharedDrive(accountDID: String, shareURI: String)
    }

    let id: String
    let kind: Kind
    let title: String
    let accountLabel: String?
    let isEncrypted: Bool

    var browserSource: BrowserSource {
        switch kind {
        case .local:
            .global(.localDrive)
        case .personalDrive(let did):
            .account(did: did, destination: .drive)
        case .teamDrive(let did, _):
            .account(did: did, destination: .teamDrives)
        case .sharedDrive(let did, _):
            .account(did: did, destination: .sharedDrive)
        }
    }

    func browserPath(folderID: UUID?, itemID: UUID?) -> BrowserPath {
        var path = BrowserPath(source: browserSource)
        path.driveFolder = folderID
        path.driveSelection = itemID
        path.driveSection = DriveSection.files.rawValue
        switch kind {
        case .teamDrive(_, let spaceURI):
            path.driveTeamSpaceURI = spaceURI
        case .sharedDrive(_, let shareURI):
            path.driveShareURI = shareURI
        case .local, .personalDrive:
            break
        }
        return path
    }

    static func local(rootPath: String, isSample: Bool = false) -> DriveSearchWorkspace {
        DriveSearchWorkspace(
            id: "local:\(rootPath)",
            kind: .local,
            title: isSample ? "On My Mac · Sample" : "On My Mac",
            accountLabel: nil,
            isEncrypted: false
        )
    }

    static func personalDrive(
        accountDID: String,
        handle: String?,
        isEncrypted: Bool
    ) -> DriveSearchWorkspace {
        DriveSearchWorkspace(
            id: "drive:\(accountDID)",
            kind: .personalDrive(accountDID: accountDID),
            title: "My Drive",
            accountLabel: handle?.isEmpty == false ? handle : nil,
            isEncrypted: isEncrypted
        )
    }

    static func teamDrive(
        accountDID: String,
        spaceURI: String,
        title: String,
        handle: String?
    ) -> DriveSearchWorkspace {
        DriveSearchWorkspace(
            id: "team:\(accountDID):\(spaceURI)",
            kind: .teamDrive(accountDID: accountDID, spaceURI: spaceURI),
            title: "Team Drive · \(title)",
            accountLabel: handle?.isEmpty == false ? handle : nil,
            isEncrypted: true
        )
    }

    static func sharedDrive(
        accountDID: String,
        shareURI: String,
        title: String,
        handle: String?
    ) -> DriveSearchWorkspace {
        DriveSearchWorkspace(
            id: "share:\(accountDID):\(shareURI)",
            kind: .sharedDrive(accountDID: accountDID, shareURI: shareURI),
            title: title.isEmpty ? "Shared with Me" : title,
            accountLabel: handle?.isEmpty == false ? handle : nil,
            isEncrypted: false
        )
    }
}

/// A cross-workspace Drive search match with workspace provenance and match kind.
struct DriveWorkspaceSearchResult: Identifiable, Hashable, Sendable {
    enum MatchKind: Hashable, Sendable {
        case name
        case content
    }

    let workspace: DriveSearchWorkspace
    let item: DriveItem
    let folderPath: String
    let matchKind: MatchKind

    var id: String { "\(workspace.id)::\(item.id.uuidString)" }
    var matchedByContent: Bool { matchKind == .content }

    var provenanceSubtitle: String {
        if folderPath.isEmpty {
            return workspace.title
        }
        return "\(workspace.title) · \(folderPath)"
    }

    var targetPath: BrowserPath {
        workspace.browserPath(folderID: item.parent, itemID: item.id)
    }

    func toOmniMatch() -> OmniDriveFileMatch {
        OmniDriveFileMatch(
            id: id,
            itemID: item.id,
            parentFolderID: item.parent,
            name: item.name,
            isFolder: item.isFolder,
            fileExtension: item.fileExtension,
            typeLabel: item.typeLabel,
            workspaceID: workspace.id,
            workspaceTitle: workspace.title,
            folderPath: folderPath,
            matchedByContent: matchedByContent,
            targetPath: targetPath
        )
    }
}

struct DriveWorkspaceSearchResponse: Equatable, Sendable {
    let results: [DriveWorkspaceSearchResult]
    let omittedLockedCount: Int

    static let empty = DriveWorkspaceSearchResponse(results: [], omittedLockedCount: 0)
}

/// Bounded local-only plain-text and Markdown content scanner.
/// Reads exclusively from `DiskDriveStorage` or `DriveReplica` blocks already on disk
/// and never writes decrypted plaintext to disk or triggers remote network downloads.
enum DriveLocalTextContentMatcher {
    static let maxFileBytes: Int64 = 512 * 1024
    static let maxFilesPerPass = 200
    static let supportedExtensions: Set<String> = [
        "txt", "md", "markdown", "csv", "json", "log",
        "yaml", "yml", "toml", "xml", "swift", "py", "js", "ts", "html", "css"
    ]

    static func isEligible(_ item: DriveItem) -> Bool {
        guard !item.isFolder,
              supportedExtensions.contains(item.fileExtension),
              let version = item.current,
              version.size > 0,
              version.size <= maxFileBytes else {
            return false
        }
        return true
    }

    static func matches(
        item: DriveItem,
        term: String,
        reader: any DriveBlockStorage
    ) async -> Bool {
        guard !Task.isCancelled,
              !term.isEmpty,
              isEligible(item),
              let version = item.current else {
            return false
        }
        guard let parts = try? await reader.parts(of: version), !parts.isEmpty else {
            return false
        }
        var buffer = Data()
        buffer.reserveCapacity(Int(min(version.size, maxFileBytes)))
        for part in parts {
            guard !Task.isCancelled else { return false }
            guard await reader.holds(part.key) else { return false }
            guard let bytes = try? await reader.verified(part) else { return false }
            if Int64(buffer.count + bytes.count) > maxFileBytes {
                return false
            }
            buffer.append(bytes)
        }
        guard let text = String(data: buffer, encoding: .utf8) else { return false }
        return text.localizedStandardContains(term)
    }

    static func matchingItemIDs(
        in catalog: DriveCatalog,
        index: DriveCatalogIndex,
        query: DriveQuery,
        reader: any DriveBlockStorage,
        excludingIDs: Set<UUID> = [],
        now: Date = Date(),
        calendar: Calendar = .current
    ) async -> Set<UUID> {
        let term = query.term
        guard !term.isEmpty else { return [] }
        let candidates: [DriveItem]
        switch query.section {
        case .trash:
            candidates = index.topLevelTrashed
        case .files:
            if let scope = query.scopedFolder {
                candidates = index.activeDescendants(of: scope)
            } else {
                candidates = index.activeItems
            }
        case .recent:
            candidates = index.activeFiles
        case .starred:
            candidates = index.activeStarred
        }

        var matched = Set<UUID>()
        var scanned = 0
        for item in candidates {
            guard !Task.isCancelled, scanned < maxFilesPerPass else { break }
            guard !excludingIDs.contains(item.id),
                  isEligible(item),
                  query.criterion.matches(item),
                  query.dateRange.matches(item, now: now, calendar: calendar),
                  index.matches(query.filter, item: item) else {
                continue
            }
            scanned += 1
            if await matches(item: item, term: term, reader: reader) {
                matched.insert(item.id)
            }
        }
        return matched
    }
}

/// In-memory search index aggregating active catalogs across On My Mac and all
/// currently unlocked account and Team Drive workspaces. Never persists plaintext
/// filenames or contents to disk and never unlocks locked vaults.
@MainActor
@Observable
final class DriveWorkspaceSearchIndex: OmniDriveFileSearching {
    struct SnapshotEntry: Sendable {
        let workspace: DriveSearchWorkspace
        let catalog: DriveCatalog
        let index: DriveCatalogIndex
        let localReader: (any DriveBlockStorage)?
    }

    @ObservationIgnored private var entries: [String: SnapshotEntry] = [:]
    private(set) var lockedWorkspaces: [String: String] = [:]
    private(set) var version: UInt64 = 0

    var omittedLockedCount: Int { lockedWorkspaces.count }
    var indexedWorkspaceCount: Int { entries.count }

    func register(
        workspace: DriveSearchWorkspace,
        catalog: DriveCatalog,
        index: DriveCatalogIndex? = nil,
        localReader: (any DriveBlockStorage)? = nil
    ) {
        let resolvedIndex = index ?? (catalog.items.isEmpty ? .empty : DriveCatalogIndex(catalog: catalog))
        entries[workspace.id] = SnapshotEntry(
            workspace: workspace,
            catalog: catalog,
            index: resolvedIndex,
            localReader: localReader
        )
        lockedWorkspaces.removeValue(forKey: workspace.id)
        version &+= 1
    }

    /// Immediately evicts any in-memory decrypted catalog for a locked workspace
    /// and records it so search results can quietly report excluded locked vaults.
    func markLocked(workspaceID: String, title: String) {
        entries.removeValue(forKey: workspaceID)
        lockedWorkspaces[workspaceID] = title
        version &+= 1
    }

    func unregister(workspaceID: String) {
        let removedEntry = entries.removeValue(forKey: workspaceID) != nil
        let removedLock = lockedWorkspaces.removeValue(forKey: workspaceID) != nil
        if removedEntry || removedLock {
            version &+= 1
        }
    }

    func clearAll() {
        entries.removeAll()
        lockedWorkspaces.removeAll()
        version &+= 1
    }

    /// Synchronous, sub-50 ms in-memory filename search across all unlocked workspaces.
    func searchNames(
        query rawQuery: String,
        filter: DriveFilter = .all,
        criterion: DriveCriterion = .any,
        dateRange: DriveDateRange = .anyTime,
        sort: DriveSort? = nil,
        ascending: Bool = true,
        now: Date = Date(),
        calendar: Calendar = .current,
        limit: Int? = nil
    ) -> DriveWorkspaceSearchResponse {
        let term = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else {
            return DriveWorkspaceSearchResponse(results: [], omittedLockedCount: lockedWorkspaces.count)
        }

        let lowerTerm = term.lowercased()
        var matches: [(rank: Int, result: DriveWorkspaceSearchResult)] = []

        for entry in entries.values {
            for item in entry.index.activeItems {
                guard item.name.localizedStandardContains(term),
                      criterion.matches(item),
                      dateRange.matches(item, now: now, calendar: calendar),
                      entry.index.matches(filter, item: item) else {
                    continue
                }
                let lowerName = item.name.lowercased()
                let rank: Int
                if lowerName == lowerTerm {
                    rank = 0
                } else if lowerName.hasPrefix(lowerTerm) {
                    rank = 1
                } else {
                    rank = 2
                }
                let folderPath = Self.folderPath(for: item, in: entry.index)
                let result = DriveWorkspaceSearchResult(
                    workspace: entry.workspace,
                    item: item,
                    folderPath: folderPath,
                    matchKind: .name
                )
                matches.append((rank: rank, result: result))
            }
        }

        let sorted: [DriveWorkspaceSearchResult]
        if let sort {
            let comparator = DriveOrder(field: sort, order: ascending ? .forward : .reverse)
            sorted = matches.map(\.result).sorted { lhs, rhs in
                let order = comparator.compare(lhs.item, rhs.item)
                if order != .orderedSame { return order == .orderedAscending }
                let names = lhs.item.name.localizedStandardCompare(rhs.item.name)
                if names != .orderedSame { return names == .orderedAscending }
                return lhs.id < rhs.id
            }
        } else {
            sorted = matches.sorted { lhs, rhs in
                if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
                if lhs.result.item.modified != rhs.result.item.modified {
                    return lhs.result.item.modified > rhs.result.item.modified
                }
                let names = lhs.result.item.name.localizedStandardCompare(rhs.result.item.name)
                if names != .orderedSame { return names == .orderedAscending }
                return lhs.result.id < rhs.result.id
            }.map(\.result)
        }

        let capped = limit.map { Array(sorted.prefix($0)) } ?? sorted
        return DriveWorkspaceSearchResponse(results: capped, omittedLockedCount: lockedWorkspaces.count)
    }

    /// Async, cancellable bounded local text-content search across unlocked workspaces
    /// that have a local `DiskDriveStorage` or `DriveReplica` reader.
    func searchLocalContentResults(
        query rawQuery: String,
        filter: DriveFilter = .all,
        criterion: DriveCriterion = .any,
        dateRange: DriveDateRange = .anyTime,
        excludingIDs: Set<String> = [],
        now: Date = Date(),
        calendar: Calendar = .current,
        limit: Int = 20
    ) async -> [DriveWorkspaceSearchResult] {
        let term = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty, limit > 0 else { return [] }
        let snapshots = Array(entries.values)

        return await Task.detached(priority: .utility) {
            var results: [DriveWorkspaceSearchResult] = []
            var scanned = 0
            for entry in snapshots {
                guard !Task.isCancelled, scanned < DriveLocalTextContentMatcher.maxFilesPerPass else { break }
                guard let reader = entry.localReader else { continue }
                for item in entry.index.activeItems {
                    guard !Task.isCancelled,
                          results.count < limit,
                          scanned < DriveLocalTextContentMatcher.maxFilesPerPass else {
                        break
                    }
                    let resultID = "\(entry.workspace.id)::\(item.id.uuidString)"
                    guard !excludingIDs.contains(resultID),
                          DriveLocalTextContentMatcher.isEligible(item),
                          criterion.matches(item),
                          dateRange.matches(item, now: now, calendar: calendar),
                          entry.index.matches(filter, item: item) else {
                        continue
                    }
                    scanned += 1
                    if await DriveLocalTextContentMatcher.matches(item: item, term: term, reader: reader) {
                        let folderPath = Self.folderPath(for: item, in: entry.index)
                        results.append(
                            DriveWorkspaceSearchResult(
                                workspace: entry.workspace,
                                item: item,
                                folderPath: folderPath,
                                matchKind: .content
                            )
                        )
                    }
                }
            }
            return results.sorted { lhs, rhs in
                if lhs.item.modified != rhs.item.modified {
                    return lhs.item.modified > rhs.item.modified
                }
                let names = lhs.item.name.localizedStandardCompare(rhs.item.name)
                return names == .orderedSame ? lhs.id < rhs.id : names == .orderedAscending
            }
        }.value
    }

    // MARK: - OmniDriveFileSearching

    func searchFilenames(query: String, limit: Int) -> OmniDriveSearchResponse {
        let response = searchNames(query: query, limit: limit)
        return OmniDriveSearchResponse(
            matches: response.results.map { $0.toOmniMatch() },
            omittedLockedWorkspaceCount: response.omittedLockedCount
        )
    }

    func searchLocalContent(
        query: String,
        excludingIDs: Set<String>,
        limit: Int
    ) async -> [OmniDriveFileMatch] {
        let results = await searchLocalContentResults(
            query: query,
            excludingIDs: excludingIDs,
            limit: limit
        )
        return results.map { $0.toOmniMatch() }
    }

    nonisolated private static func folderPath(for item: DriveItem, in index: DriveCatalogIndex) -> String {
        guard let parentID = item.parent else { return "" }
        return index.compactLocationPathByFolder[parentID] ?? ""
    }
}
