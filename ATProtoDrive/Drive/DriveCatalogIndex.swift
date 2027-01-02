import DriveCore
import Foundation
import UniformTypeIdentifiers

/// Immutable, read-only derived index computed once per `DriveCatalog` snapshot.
/// Keeps `DriveCatalog`'s on-disk JSON schema and `Codable` format untouched while
/// enabling O(1) folder child counts, ancestor paths, trashed checks, and cached
/// `UTType` / `DriveFilter` classification across Drive views and queries.
struct DriveCatalogIndex: Sendable {
    struct FolderCounts: Equatable, Sendable {
        let files: Int
        let folders: Int

        var total: Int { files + folders }

        static let zero = FolderCounts(files: 0, folders: 0)
    }

    struct ExtensionInfo: Equatable, Sendable {
        private static let documentExtensions: Set<String> = [
            "md", "csv", "docx", "xlsx", "pptx", "pages", "numbers", "key", "odt"
        ]

        let contentType: UTType
        let typeLabel: String
        let isImage: Bool
        let isDocument: Bool
        let isMedia: Bool
        let isArchive: Bool

        init(fileExtension ext: String) {
            let type = UTType(filenameExtension: ext) ?? .data
            self.contentType = type
            if type == .data || type.isDynamic {
                self.typeLabel = ext.isEmpty ? "File" : "\(ext.uppercased()) file"
            } else {
                self.typeLabel = type.localizedDescription ?? "File"
            }
            self.isImage = type.conforms(to: .image)
            self.isDocument = type.conforms(to: .text) || type.conforms(to: .pdf)
                || Self.documentExtensions.contains(ext)
            self.isMedia = type.conforms(to: .audiovisualContent)
            self.isArchive = type.conforms(to: .archive) || ext == DriveArchive.fileExtension
        }

        func matches(_ filter: DriveFilter) -> Bool {
            switch filter {
            case .all: return true
            case .folders: return false
            case .images: return isImage
            case .documents: return isDocument
            case .media: return isMedia
            case .archives: return isArchive
            }
        }
    }

    static let empty = DriveCatalogIndex(catalog: DriveCatalog())

    let revision: Int
    /// Direct non-trashed (`trashedAt == nil`) children grouped by parent folder (`nil` = drive root).
    let childrenByParent: [UUID?: [DriveItem]]
    /// Direct non-trashed (`trashedAt == nil`) child folders grouped by parent folder (`nil` = drive root).
    let folderChildrenByParent: [UUID?: [DriveItem]]
    /// Direct non-trashed (`trashedAt == nil`) file and folder counts keyed by parent folder ID.
    let folderCounts: [UUID: FolderCounts]
    /// All effectively trashed item IDs (directly trashed or descending from a trashed folder).
    let trashedIDs: Set<UUID>
    /// Top-level trashed items (`trashedAt != nil` with no trashed ancestor).
    let topLevelTrashed: [DriveItem]
    /// All active (effectively non-trashed) items.
    let activeItems: [DriveItem]
    /// All active (effectively non-trashed) files.
    let activeFiles: [DriveItem]
    /// All active (effectively non-trashed) starred items.
    let activeStarred: [DriveItem]
    /// Root-to-folder chain for each folder ID (including the folder itself as the last element).
    /// An item's `ancestors(of:)` is `item.parent.flatMap { ancestorsByFolder[$0] } ?? []`.
    let ancestorsByFolder: [UUID: [DriveItem]]
    /// Pre-joined ancestor path (`"  ›  "` separator) keyed by folder ID (`item.parent`).
    let locationPathByFolder: [UUID: String]
    /// Pre-joined ancestor path (`" › "` separator) keyed by folder ID (`item.parent`).
    let compactLocationPathByFolder: [UUID: String]
    /// Per-lowercased-extension cache for `UTType`, `typeLabel`, and `DriveFilter` classification.
    let extensionCache: [String: ExtensionInfo]
    /// True when the catalog contained a folder cycle or exceeded maximum nesting depth.
    let hasMalformedHierarchy: Bool

    init(catalog: DriveCatalog) {
        self.revision = catalog.revision

        if catalog.items.isEmpty {
            self.childrenByParent = [:]
            self.folderChildrenByParent = [:]
            self.folderCounts = [:]
            self.trashedIDs = []
            self.topLevelTrashed = []
            self.activeItems = []
            self.activeFiles = []
            self.activeStarred = []
            self.ancestorsByFolder = [:]
            self.locationPathByFolder = [:]
            self.compactLocationPathByFolder = [:]
            self.extensionCache = [:]
            self.hasMalformedHierarchy = false
            return
        }

        // Pass 1: Partition direct children, group all folders by parent for top-down traversal,
        // and build the per-extension UTType/typeLabel/filter cache.
        var directChildren: [UUID?: [DriveItem]] = [:]
        var directFolders: [UUID?: [DriveItem]] = [:]
        var allFoldersByParent: [UUID?: [DriveItem]] = [:]
        var allFolders: [DriveItem] = []
        var fileCountsByFolder: [UUID: Int] = [:]
        var folderCountsByFolder: [UUID: Int] = [:]
        var extensions: [String: ExtensionInfo] = [:]

        for item in catalog.items.values {
            if item.trashedAt == nil {
                directChildren[item.parent, default: []].append(item)
                if item.isFolder {
                    directFolders[item.parent, default: []].append(item)
                    if let parentID = item.parent {
                        folderCountsByFolder[parentID, default: 0] += 1
                    }
                } else if let parentID = item.parent {
                    fileCountsByFolder[parentID, default: 0] += 1
                }
            }
            if item.isFolder {
                allFolders.append(item)
                let effectiveParent: UUID? = item.parent.flatMap { catalog.items[$0]?.isFolder == true ? $0 : nil }
                allFoldersByParent[effectiveParent, default: []].append(item)
            } else {
                let ext = item.fileExtension
                if extensions[ext] == nil {
                    extensions[ext] = ExtensionInfo(fileExtension: ext)
                }
            }
        }

        // Pass 2: Top-down traversal over folders from root (`nil`) to precompute
        // ancestor chains, pre-joined location strings, and effective folder trashed status in O(F).
        var ancestorsMap: [UUID: [DriveItem]] = [:]
        var locationMap: [UUID: String] = [:]
        var compactLocationMap: [UUID: String] = [:]
        var trashedFolders = Set<UUID>()
        var visitedFolders = Set<UUID>()
        var malformedHierarchy = false

        struct FolderFrame {
            let folder: DriveItem
            let ancestors: [DriveItem]
            let location: String
            let compactLocation: String
            let parentTrashed: Bool
        }

        var stack: [FolderFrame] = []
        if let rootFolders = allFoldersByParent[nil] {
            stack.reserveCapacity(rootFolders.count)
            for folder in rootFolders {
                stack.append(FolderFrame(
                    folder: folder,
                    ancestors: [],
                    location: "",
                    compactLocation: "",
                    parentTrashed: false
                ))
            }
        }

        while let frame = stack.popLast() {
            let folder = frame.folder
            guard visitedFolders.insert(folder.id).inserted else { continue }
            guard frame.ancestors.count < DriveFormat.maximumDepth else {
                malformedHierarchy = true
                continue
            }

            var chain = frame.ancestors
            chain.append(folder)
            let location = frame.location.isEmpty ? folder.name : "\(frame.location)  ›  \(folder.name)"
            let compactLocation = frame.compactLocation.isEmpty ? folder.name : "\(frame.compactLocation) › \(folder.name)"
            let effectiveTrashed = frame.parentTrashed || folder.trashedAt != nil

            ancestorsMap[folder.id] = chain
            locationMap[folder.id] = location
            compactLocationMap[folder.id] = compactLocation
            if effectiveTrashed {
                trashedFolders.insert(folder.id)
            }

            if let childFolders = allFoldersByParent[folder.id] {
                for child in childFolders {
                    stack.append(FolderFrame(
                        folder: child,
                        ancestors: chain,
                        location: location,
                        compactLocation: compactLocation,
                        parentTrashed: effectiveTrashed
                    ))
                }
            }
        }

        // Defensive fallback for malformed catalogs containing folder parent cycles
        // (unreachable from `nil` root). Propagates trashed status without infinite recursion.
        var cyclicFolderIDs = Set<UUID>()
        if visitedFolders.count < allFolders.count {
            malformedHierarchy = true
            for folder in allFolders where !visitedFolders.contains(folder.id) {
                cyclicFolderIDs.insert(folder.id)
                var chain: [DriveItem] = []
                var seen = Set<UUID>()
                var cursor: DriveItem? = folder
                var anyTrashed = false
                while let current = cursor,
                      seen.insert(current.id).inserted,
                      chain.count < DriveFormat.maximumDepth {
                    chain.append(current)
                    if current.trashedAt != nil || trashedFolders.contains(current.id) {
                        anyTrashed = true
                    }
                    if let parentID = current.parent,
                       let parent = catalog.items[parentID],
                       parent.isFolder {
                        cursor = parent
                    } else {
                        cursor = nil
                    }
                }
                let orderedChain = Array(chain.reversed())
                ancestorsMap[folder.id] = orderedChain
                locationMap[folder.id] = orderedChain.map(\.name).joined(separator: "  ›  ")
                compactLocationMap[folder.id] = orderedChain.map(\.name).joined(separator: " › ")
                if anyTrashed {
                    trashedFolders.insert(folder.id)
                }
                visitedFolders.insert(folder.id)
            }
        }

        // Pass 3: Classify items into trashed, top-level trashed, active, activeFiles, activeStarred,
        // and finalize folder counts.
        var trashed = trashedFolders
        var topTrashed: [DriveItem] = []
        var active: [DriveItem] = []
        var files: [DriveItem] = []
        var starred: [DriveItem] = []
        active.reserveCapacity(catalog.items.count)

        for item in catalog.items.values {
            let parentTrashed = item.parent.map { trashedFolders.contains($0) } ?? false
            let effectivelyTrashed = item.trashedAt != nil || parentTrashed
            if effectivelyTrashed {
                trashed.insert(item.id)
                if item.trashedAt != nil && (!parentTrashed || cyclicFolderIDs.contains(item.id)) {
                    topTrashed.append(item)
                }
            } else {
                active.append(item)
                if !item.isFolder {
                    files.append(item)
                }
                if item.starred {
                    starred.append(item)
                }
            }
        }

        var counts: [UUID: FolderCounts] = [:]
        var allParentFolderIDs = Set(fileCountsByFolder.keys)
        allParentFolderIDs.formUnion(folderCountsByFolder.keys)
        counts.reserveCapacity(allParentFolderIDs.count)
        for folderID in allParentFolderIDs {
            counts[folderID] = FolderCounts(
                files: fileCountsByFolder[folderID, default: 0],
                folders: folderCountsByFolder[folderID, default: 0]
            )
        }

        self.childrenByParent = directChildren
        self.folderChildrenByParent = directFolders
        self.folderCounts = counts
        self.trashedIDs = trashed
        self.topLevelTrashed = topTrashed
        self.activeItems = active
        self.activeFiles = files
        self.activeStarred = starred
        self.ancestorsByFolder = ancestorsMap
        self.locationPathByFolder = locationMap
        self.compactLocationPathByFolder = compactLocationMap
        self.extensionCache = extensions
        self.hasMalformedHierarchy = malformedHierarchy
    }

    func children(of parent: UUID?) -> [DriveItem] {
        childrenByParent[parent] ?? []
    }

    func folderChildren(of parent: UUID?) -> [DriveItem] {
        folderChildrenByParent[parent] ?? []
    }

    func counts(in folderID: UUID) -> FolderCounts {
        folderCounts[folderID] ?? .zero
    }

    func isTrashed(_ item: DriveItem) -> Bool {
        trashedIDs.contains(item.id)
    }

    func isTrashed(id: UUID) -> Bool {
        trashedIDs.contains(id)
    }

    func ancestors(of item: DriveItem) -> [DriveItem] {
        guard let parentID = item.parent else { return [] }
        return ancestorsByFolder[parentID] ?? []
    }

    /// Pre-joined ancestor path for `item`'s parent folder, or `""` if `item` is at the drive root.
    func parentLocationPath(for item: DriveItem, compact: Bool = false) -> String {
        guard let parentID = item.parent else { return "" }
        return (compact ? compactLocationPathByFolder[parentID] : locationPathByFolder[parentID]) ?? ""
    }

    /// Display location path for `item`, falling back to `root` when `item` is at the drive root.
    func locationPath(for item: DriveItem, root: String, compact: Bool = false) -> String {
        let parent = parentLocationPath(for: item, compact: compact)
        return parent.isEmpty ? root : parent
    }

    /// Collects all active (non-trashed) descendants inside `folderID` using `childrenByParent`.
    func activeDescendants(of folderID: UUID) -> [DriveItem] {
        guard !trashedIDs.contains(folderID), ancestorsByFolder[folderID] != nil else { return [] }
        var result: [DriveItem] = []
        var stack: [UUID] = [folderID]
        var visited = Set<UUID>([folderID])
        while let current = stack.popLast() {
            guard let children = childrenByParent[current] else { continue }
            for child in children {
                result.append(child)
                if child.isFolder && visited.insert(child.id).inserted {
                    stack.append(child.id)
                }
            }
        }
        return result
    }

    /// Total logical bytes across the current versions of all active files.
    var totalActiveBytes: Int64 {
        activeFiles.reduce(into: Int64(0)) { total, file in
            total += max(0, file.current?.size ?? 0)
        }
    }

    /// Counts all active (non-trashed) descendant files and folders inside `folderID`.
    func subtreeCounts(of folderID: UUID) -> FolderCounts {
        let descendants = activeDescendants(of: folderID)
        var files = 0
        var folders = 0
        for item in descendants {
            if item.isFolder {
                folders += 1
            } else {
                files += 1
            }
        }
        return FolderCounts(files: files, folders: folders)
    }

    func contentType(for item: DriveItem) -> UTType {
        if item.isFolder { return .folder }
        let ext = item.fileExtension
        if let info = extensionCache[ext] { return info.contentType }
        return UTType(filenameExtension: ext) ?? .data
    }

    func typeLabel(for item: DriveItem) -> String {
        if item.isFolder { return "Folder" }
        let ext = item.fileExtension
        if let info = extensionCache[ext] { return info.typeLabel }
        return ExtensionInfo(fileExtension: ext).typeLabel
    }

    func matches(_ filter: DriveFilter, item: DriveItem) -> Bool {
        if item.isFolder { return filter == .all || filter == .folders }
        if filter == .all { return true }
        if filter == .folders { return false }
        let ext = item.fileExtension
        if let info = extensionCache[ext] {
            return info.matches(filter)
        }
        return ExtensionInfo(fileExtension: ext).matches(filter)
    }
}
