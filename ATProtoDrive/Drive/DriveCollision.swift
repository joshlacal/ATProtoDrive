import Foundation
import UniformTypeIdentifiers

/// Thread-safe, idempotent holder for security-scoped Finder URL access across
/// preflight inspection, collision sheet confirmation, and file import.
final class DriveScopedURLAccess: @unchecked Sendable {
    private let lock = NSLock()
    private var activeURLs: [URL]

    init(urls: [URL]) {
        activeURLs = urls.filter { $0.startAccessingSecurityScopedResource() }
    }

    func release() {
        let urlsToRelease: [URL] = lock.withLock {
            let current = activeURLs
            activeURLs = []
            return current
        }
        for url in urlsToRelease {
            url.stopAccessingSecurityScopedResource()
        }
    }

    deinit {
        release()
    }
}

/// User-selected resolution for a single file or folder name collision.
enum DriveCollisionResolution: String, CaseIterable, Equatable, Hashable, Sendable {
    case replaceAsNewVersion
    case mergeFolders
    case keepBoth
    case skip

    var label: String {
        switch self {
        case .replaceAsNewVersion: "Replace as New Version"
        case .mergeFolders: "Merge Folders"
        case .keepBoth: "Keep Both"
        case .skip: "Skip"
        }
    }
}

/// Structural classification of a name collision between an incoming item and an existing sibling.
enum DriveCollisionKind: Equatable, Hashable, Sendable {
    case fileToFile
    case folderToFolder
    case fileOverFolder
    case folderOverFile

    var isTypeMismatch: Bool {
        self == .fileOverFolder || self == .folderOverFile
    }

    var allowedResolutions: [DriveCollisionResolution] {
        switch self {
        case .fileToFile:
            [.replaceAsNewVersion, .keepBoth, .skip]
        case .folderToFolder:
            [.mergeFolders, .keepBoth, .skip]
        case .fileOverFolder, .folderOverFile:
            [.keepBoth, .skip]
        }
    }

    var primaryActionTitle: String {
        switch self {
        case .fileToFile, .fileOverFolder:
            "Replace as New Version"
        case .folderToFolder, .folderOverFile:
            "Merge Folders"
        }
    }

    var primaryResolution: DriveCollisionResolution? {
        switch self {
        case .fileToFile:
            .replaceAsNewVersion
        case .folderToFolder:
            .mergeFolders
        case .fileOverFolder, .folderOverFile:
            nil
        }
    }

    var mismatchExplanation: String? {
        switch self {
        case .fileToFile, .folderToFolder:
            nil
        case .fileOverFolder:
            "A folder with this name already exists here, so it cannot be replaced as a new version."
        case .folderOverFile:
            "A file with this name already exists here, so it cannot be merged as a folder."
        }
    }
}

/// Display metadata for one side (incoming or existing) of a collision comparison.
struct DriveCollisionSide: Equatable, Sendable {
    let name: String
    let isFolder: Bool
    let isSharedFolder: Bool
    let fileExtension: String
    let size: Int64?
    let modified: Date
    let versionCount: Int?
    let childCount: Int?
    let sourcePath: String?
    let catalogItem: DriveItem?

    var contentType: UTType {
        if let catalogItem { return catalogItem.contentType }
        return isFolder ? .folder : (UTType(filenameExtension: fileExtension) ?? .data)
    }

    var typeLabel: String {
        if let catalogItem { return catalogItem.typeLabel }
        if isFolder { return "Folder" }
        if contentType == .data || contentType.isDynamic {
            return fileExtension.isEmpty ? "File" : "\(fileExtension.uppercased()) file"
        }
        return contentType.localizedDescription ?? "File"
    }

    static func fromCatalogItem(
        _ item: DriveItem,
        in catalog: DriveCatalog,
        includeSourcePath: Bool = false
    ) -> Self {
        let activeChildCount: Int? = if item.isFolder {
            catalog.items.values.reduce(into: 0) { total, candidate in
                if candidate.parent == item.id && candidate.trashedAt == nil {
                    total += 1
                }
            }
        } else {
            nil
        }
        let parentPath: String? = if includeSourcePath {
            catalog.ancestors(of: item).map(\.name).joined(separator: " › ")
        } else {
            nil
        }
        let nonEmptySourcePath = (parentPath?.isEmpty == false) ? parentPath : nil
        return Self(
            name: item.name,
            isFolder: item.isFolder,
            isSharedFolder: item.isSharedFolder,
            fileExtension: item.fileExtension,
            size: item.isFolder ? nil : (item.current?.size ?? 0),
            modified: item.current?.date ?? item.modified,
            versionCount: item.isFolder ? nil : item.versions.count,
            childCount: activeChildCount,
            sourcePath: nonEmptySourcePath,
            catalogItem: item
        )
    }

    static func fromFinderURL(_ url: URL) -> Self {
        let values = try? url.resourceValues(forKeys: [
            .isDirectoryKey,
            .isPackageKey,
            .fileSizeKey,
            .contentModificationDateKey
        ])
        let isDirectory = (values?.isDirectory == true) && (values?.isPackage != true)
        let name = url.lastPathComponent
        let ext = (name as NSString).pathExtension.lowercased()
        let modified = values?.contentModificationDate ?? Date()
        let size: Int64? = isDirectory ? nil : Int64(values?.fileSize ?? 0)
        let childCount: Int? = if isDirectory {
            (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent != ".DS_Store" }.count) ?? 0
        } else {
            nil
        }
        return Self(
            name: name,
            isFolder: isDirectory,
            isSharedFolder: false,
            fileExtension: ext,
            size: size,
            modified: modified,
            versionCount: nil,
            childCount: childCount,
            sourcePath: nil,
            catalogItem: nil
        )
    }
}

/// A single name collision detected during preflight inspection.
struct DriveCollisionItem: Identifiable, Equatable, Sendable {
    enum SourceKey: Equatable, Hashable, Sendable {
        case catalogItem(UUID)
        case importURL(Int)
    }

    let id: UUID
    let sourceKey: SourceKey
    let existingItemID: UUID?
    let destinationFolderID: UUID?
    let destinationFolderName: String
    let destinationBreadcrumb: String
    let kind: DriveCollisionKind
    let incoming: DriveCollisionSide
    let existing: DriveCollisionSide

    init(
        id: UUID = UUID(),
        sourceKey: SourceKey,
        existingItemID: UUID?,
        destinationFolderID: UUID?,
        destinationFolderName: String,
        destinationBreadcrumb: String,
        kind: DriveCollisionKind,
        incoming: DriveCollisionSide,
        existing: DriveCollisionSide
    ) {
        self.id = id
        self.sourceKey = sourceKey
        self.existingItemID = existingItemID
        self.destinationFolderID = destinationFolderID
        self.destinationFolderName = destinationFolderName
        self.destinationBreadcrumb = destinationBreadcrumb
        self.kind = kind
        self.incoming = incoming
        self.existing = existing
    }
}

/// Preflight collision plan shared across import, move, paste, and Trash restore.
struct DriveCollisionPlan: Identifiable, Sendable {
    enum Operation: Sendable {
        case move(ids: Set<UUID>, destination: UUID?)
        case paste(ids: Set<UUID>, destination: UUID?)
        case restore(ids: Set<UUID>)
        case importFiles(
            urls: [URL],
            destination: UUID?,
            starImported: Bool,
            scopeBox: ScopeBox
        )
    }

    /// Mutable thread-safe transfer box so ownership of `DriveScopedURLAccess` can move
    /// cleanly from the presented sheet into the import transfer task without premature release.
    final class ScopeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var scope: DriveScopedURLAccess?

        init(_ scope: DriveScopedURLAccess) {
            self.scope = scope
        }

        func take() -> DriveScopedURLAccess? {
            lock.withLock {
                let current = scope
                scope = nil
                return current
            }
        }

        func releaseIfHeld() {
            let held = take()
            held?.release()
        }
    }

    let id: UUID
    let baseRevision: Int
    let operation: Operation
    let collisions: [DriveCollisionItem]

    var hasCollisions: Bool { !collisions.isEmpty }

    init(
        id: UUID = UUID(),
        baseRevision: Int,
        operation: Operation,
        collisions: [DriveCollisionItem]
    ) {
        self.id = id
        self.baseRevision = baseRevision
        self.operation = operation
        self.collisions = collisions
    }

    func releaseSecurityScopes() {
        if case .importFiles(_, _, _, let scopeBox) = operation {
            scopeBox.releaseIfHeld()
        }
    }

    func takeSecurityScope() -> DriveScopedURLAccess? {
        if case .importFiles(_, _, _, let scopeBox) = operation {
            return scopeBox.take()
        }
        return nil
    }

    // MARK: - Resolution Mapping

    func catalogResolutions(from decisions: [UUID: DriveCollisionResolution]) -> [UUID: DriveCollisionResolution] {
        var mapped: [UUID: DriveCollisionResolution] = [:]
        for collision in collisions {
            guard case .catalogItem(let itemID) = collision.sourceKey,
                  let resolution = decisions[collision.id] else { continue }
            mapped[itemID] = resolution
        }
        return mapped
    }

    func importResolutions(from decisions: [UUID: DriveCollisionResolution]) -> [Int: DriveCollisionResolution] {
        var mapped: [Int: DriveCollisionResolution] = [:]
        for collision in collisions {
            guard case .importURL(let index) = collision.sourceKey,
                  let resolution = decisions[collision.id] else { continue }
            mapped[index] = resolution
        }
        return mapped
    }

    // MARK: - Preflight Builders

    static func forMove(
        ids: Set<UUID>,
        into destination: UUID?,
        in catalog: DriveCatalog,
        rootName: String
    ) -> Self {
        guard let sources = try? catalog.roots(of: ids),
              !sources.contains(where: catalog.isTrashed) else {
            return Self(baseRevision: catalog.revision, operation: .move(ids: ids, destination: destination), collisions: [])
        }
        let ordered = sortItemsForCollisionOrder(sources)
        let (folderName, breadcrumb) = destinationLabels(for: destination, in: catalog, rootName: rootName)
        var occupied = activeSiblingMap(in: destination, catalog: catalog)
        var conflicts: [DriveCollisionItem] = []

        for source in ordered {
            // An item already sitting directly inside the destination folder stays in place.
            if source.parent == destination {
                continue
            }
            let key = DriveFormat.nameKey(source.name)
            let incomingSide = DriveCollisionSide.fromCatalogItem(source, in: catalog, includeSourcePath: true)
            if let existing = occupied[key] {
                let kind = collisionKind(incomingIsFolder: source.isFolder, existingIsFolder: existing.isFolder)
                conflicts.append(
                    DriveCollisionItem(
                        sourceKey: .catalogItem(source.id),
                        existingItemID: existing.catalogItem?.id,
                        destinationFolderID: destination,
                        destinationFolderName: folderName,
                        destinationBreadcrumb: breadcrumb,
                        kind: kind,
                        incoming: incomingSide,
                        existing: existing
                    )
                )
            } else {
                occupied[key] = incomingSide
            }
        }
        return Self(baseRevision: catalog.revision, operation: .move(ids: ids, destination: destination), collisions: conflicts)
    }

    static func forPaste(
        ids: Set<UUID>,
        into destination: UUID?,
        in catalog: DriveCatalog,
        rootName: String
    ) -> Self {
        guard let sources = try? catalog.roots(of: ids),
              !sources.contains(where: catalog.isTrashed) else {
            return Self(baseRevision: catalog.revision, operation: .paste(ids: ids, destination: destination), collisions: [])
        }
        let ordered = sortItemsForCollisionOrder(sources)
        let (folderName, breadcrumb) = destinationLabels(for: destination, in: catalog, rootName: rootName)
        var occupied = activeSiblingMap(in: destination, catalog: catalog)
        var conflicts: [DriveCollisionItem] = []

        for source in ordered {
            let key = DriveFormat.nameKey(source.name)
            let incomingSide = DriveCollisionSide.fromCatalogItem(source, in: catalog, includeSourcePath: true)
            if let existing = occupied[key] {
                let kind = collisionKind(incomingIsFolder: source.isFolder, existingIsFolder: existing.isFolder)
                conflicts.append(
                    DriveCollisionItem(
                        sourceKey: .catalogItem(source.id),
                        existingItemID: existing.catalogItem?.id,
                        destinationFolderID: destination,
                        destinationFolderName: folderName,
                        destinationBreadcrumb: breadcrumb,
                        kind: kind,
                        incoming: incomingSide,
                        existing: existing
                    )
                )
            } else {
                occupied[key] = incomingSide
            }
        }
        return Self(baseRevision: catalog.revision, operation: .paste(ids: ids, destination: destination), collisions: conflicts)
    }

    static func forRestore(
        ids: Set<UUID>,
        in catalog: DriveCatalog,
        rootName: String
    ) -> Self {
        guard let sources = try? catalog.roots(of: ids) else {
            return Self(baseRevision: catalog.revision, operation: .restore(ids: ids), collisions: [])
        }
        let ordered = sortItemsForCollisionOrder(sources.filter { $0.trashedAt != nil })
        var occupiedByParent: [UUID?: [String: DriveCollisionSide]] = [:]
        var conflicts: [DriveCollisionItem] = []

        for source in ordered {
            let destination = effectiveRestoreParent(for: source, in: catalog)
            if occupiedByParent[destination] == nil {
                occupiedByParent[destination] = activeSiblingMap(in: destination, catalog: catalog)
            }
            let key = DriveFormat.nameKey(source.name)
            let incomingSide = DriveCollisionSide.fromCatalogItem(source, in: catalog)
            if let existing = occupiedByParent[destination]?[key] {
                let (folderName, breadcrumb) = destinationLabels(for: destination, in: catalog, rootName: rootName)
                let kind = collisionKind(incomingIsFolder: source.isFolder, existingIsFolder: existing.isFolder)
                conflicts.append(
                    DriveCollisionItem(
                        sourceKey: .catalogItem(source.id),
                        existingItemID: existing.catalogItem?.id,
                        destinationFolderID: destination,
                        destinationFolderName: folderName,
                        destinationBreadcrumb: breadcrumb,
                        kind: kind,
                        incoming: incomingSide,
                        existing: existing
                    )
                )
            } else {
                occupiedByParent[destination, default: [:]][key] = incomingSide
            }
        }
        return Self(baseRevision: catalog.revision, operation: .restore(ids: ids), collisions: conflicts)
    }

    static func forImport(
        urls: [URL],
        into destination: UUID?,
        starImported: Bool,
        scope: DriveScopedURLAccess,
        in catalog: DriveCatalog,
        rootName: String
    ) -> Self {
        let (folderName, breadcrumb) = destinationLabels(for: destination, in: catalog, rootName: rootName)
        var occupied = activeSiblingMap(in: destination, catalog: catalog)
        var conflicts: [DriveCollisionItem] = []

        for (index, url) in urls.enumerated() {
            let incomingSide = DriveCollisionSide.fromFinderURL(url)
            let key = DriveFormat.nameKey(incomingSide.name)
            if let existing = occupied[key] {
                let kind = collisionKind(incomingIsFolder: incomingSide.isFolder, existingIsFolder: existing.isFolder)
                conflicts.append(
                    DriveCollisionItem(
                        sourceKey: .importURL(index),
                        existingItemID: existing.catalogItem?.id,
                        destinationFolderID: destination,
                        destinationFolderName: folderName,
                        destinationBreadcrumb: breadcrumb,
                        kind: kind,
                        incoming: incomingSide,
                        existing: existing
                    )
                )
            } else {
                occupied[key] = incomingSide
            }
        }
        return Self(
            baseRevision: catalog.revision,
            operation: .importFiles(
                urls: urls,
                destination: destination,
                starImported: starImported,
                scopeBox: ScopeBox(scope)
            ),
            collisions: conflicts
        )
    }

    // MARK: - Private Helpers

    static func effectiveRestoreParent(for item: DriveItem, in catalog: DriveCatalog) -> UUID? {
        if catalog.ancestors(of: item).contains(where: { $0.trashedAt != nil }) {
            return nil
        }
        if let parent = item.parent {
            guard let parentItem = catalog.items[parent], parentItem.isFolder, parentItem.trashedAt == nil else {
                return nil
            }
        }
        return item.parent
    }

    static func sortItemsForCollisionOrder(_ items: [DriveItem]) -> [DriveItem] {
        items.sorted { lhs, rhs in
            let order = lhs.name.localizedStandardCompare(rhs.name)
            return order == .orderedSame ? lhs.id.uuidString < rhs.id.uuidString : order == .orderedAscending
        }
    }

    static func collisionKind(incomingIsFolder: Bool, existingIsFolder: Bool) -> DriveCollisionKind {
        switch (incomingIsFolder, existingIsFolder) {
        case (false, false): .fileToFile
        case (true, true): .folderToFolder
        case (false, true): .fileOverFolder
        case (true, false): .folderOverFile
        }
    }

    private static func activeSiblingMap(in parent: UUID?, catalog: DriveCatalog) -> [String: DriveCollisionSide] {
        var map: [String: DriveCollisionSide] = [:]
        for item in catalog.items.values where item.parent == parent && item.trashedAt == nil {
            map[DriveFormat.nameKey(item.name)] = DriveCollisionSide.fromCatalogItem(item, in: catalog)
        }
        return map
    }

    private static func destinationLabels(
        for folderID: UUID?,
        in catalog: DriveCatalog,
        rootName: String
    ) -> (folderName: String, breadcrumb: String) {
        guard let folderID, let folder = catalog.items[folderID] else {
            return (rootName, rootName)
        }
        let segments = [rootName] + catalog.ancestors(of: folder).map(\.name) + [folder.name]
        return (folder.name, segments.joined(separator: " › "))
    }
}

// MARK: - Resolution-Aware DriveCatalog Mutations

extension DriveCatalog {
    /// Move active items into `destination`, applying per-root collision resolutions atomically.
    mutating func move(
        _ selection: Set<UUID>,
        into destination: UUID?,
        resolutions: [UUID: DriveCollisionResolution]
    ) throws -> Set<UUID> {
        let parentFolder = try folder(destination)
        let targets = DriveCollisionPlan.sortItemsForCollisionOrder(try roots(of: selection))
        if let parentFolder,
           selection.contains(parentFolder.id) || ancestors(of: parentFolder).contains(where: { selection.contains($0.id) }) {
            throw DriveError.invalidLocation
        }
        var result = self
        var resultingSelection = Set<UUID>()

        for source in targets {
            guard !isTrashed(source) else { throw DriveError.invalidLocation }
            if source.parent == destination {
                resultingSelection.insert(source.id)
                continue
            }
            if let existing = result.activeSibling(named: source.name, in: destination, ignoring: source.id) {
                let resolution = resolutions[source.id] ?? .keepBoth
                switch resolution {
                case .skip:
                    continue
                case .keepBoth:
                    let unique = try result.uniqueName(source.name, in: destination, ignoring: source.id)
                    var moved = source
                    moved.parent = destination
                    moved.name = unique
                    moved.modified = Date()
                    result.items[moved.id] = moved
                    resultingSelection.insert(moved.id)
                case .replaceAsNewVersion:
                    guard !source.isFolder, !existing.isFolder else { throw DriveError.duplicateName }
                    try result.appendVersion(from: source, to: existing.id)
                    result.items.removeValue(forKey: source.id)
                    resultingSelection.insert(existing.id)
                case .mergeFolders:
                    guard source.isFolder, existing.isFolder else { throw DriveError.duplicateName }
                    try result.mergeMovingFolder(source.id, into: existing.id)
                    resultingSelection.insert(existing.id)
                }
            } else {
                var moved = source
                moved.parent = destination
                moved.modified = Date()
                result.items[moved.id] = moved
                resultingSelection.insert(moved.id)
            }
        }
        try result.validate()
        self = result
        return resultingSelection
    }

    /// Paste copies of active items into `destination`, applying per-root collision resolutions atomically.
    mutating func pasteCopies(
        of selection: Set<UUID>,
        into destination: UUID?,
        resolutions: [UUID: DriveCollisionResolution]
    ) throws -> Set<UUID> {
        let parentFolder = try folder(destination)
        let sources = DriveCollisionPlan.sortItemsForCollisionOrder(try roots(of: selection))
        guard !sources.contains(where: isTrashed) else { throw DriveError.missing }
        if let parentFolder,
           selection.contains(parentFolder.id) || ancestors(of: parentFolder).contains(where: { selection.contains($0.id) }) {
            throw DriveError.invalidLocation
        }

        // Snapshot active children before inserting any copies so pasting a folder into itself
        // or its sibling never recurses over newly created items.
        let snapshotChildren = Dictionary(
            grouping: items.values.filter { $0.trashedAt == nil },
            by: \.parent
        )
        var result = self
        var resultingSelection = Set<UUID>()

        for source in sources {
            if let existing = result.activeSibling(named: source.name, in: destination) {
                let resolution = resolutions[source.id] ?? .keepBoth
                switch resolution {
                case .skip:
                    continue
                case .keepBoth:
                    let unique = try result.uniqueName(source.name, in: destination)
                    let copyID = try result.insertSubtreeCopy(
                        of: source,
                        named: unique,
                        into: destination,
                        snapshotChildren: snapshotChildren
                    )
                    resultingSelection.insert(copyID)
                case .replaceAsNewVersion:
                    guard !source.isFolder, !existing.isFolder else { throw DriveError.duplicateName }
                    try result.appendVersion(from: source, to: existing.id)
                    resultingSelection.insert(existing.id)
                case .mergeFolders:
                    guard source.isFolder, existing.isFolder else { throw DriveError.duplicateName }
                    try result.mergeCopiedFolder(
                        source.id,
                        into: existing.id,
                        snapshotChildren: snapshotChildren
                    )
                    resultingSelection.insert(existing.id)
                }
            } else {
                let copyID = try result.insertSubtreeCopy(
                    of: source,
                    named: source.name,
                    into: destination,
                    snapshotChildren: snapshotChildren
                )
                resultingSelection.insert(copyID)
            }
        }
        try result.validate()
        self = result
        return resultingSelection
    }

    /// Restore trashed items into their original (or root) folders, applying per-root collision resolutions atomically.
    mutating func restore(
        _ selection: Set<UUID>,
        resolutions: [UUID: DriveCollisionResolution]
    ) throws -> Set<UUID> {
        let targets = DriveCollisionPlan.sortItemsForCollisionOrder(try roots(of: selection))
        var result = self
        var resultingSelection = Set<UUID>()

        for source in targets {
            guard source.trashedAt != nil else { throw DriveError.missing }
            let destination = DriveCollisionPlan.effectiveRestoreParent(for: source, in: result)
            if let existing = result.activeSibling(named: source.name, in: destination, ignoring: source.id) {
                let resolution = resolutions[source.id] ?? .keepBoth
                switch resolution {
                case .skip:
                    continue
                case .keepBoth:
                    let unique = try result.uniqueName(source.name, in: destination, ignoring: source.id)
                    var restored = source
                    restored.parent = destination
                    restored.name = unique
                    restored.trashedAt = nil
                    result.items[restored.id] = restored
                    resultingSelection.insert(restored.id)
                case .replaceAsNewVersion:
                    guard !source.isFolder, !existing.isFolder else { throw DriveError.duplicateName }
                    try result.appendVersion(from: source, to: existing.id)
                    result.items.removeValue(forKey: source.id)
                    resultingSelection.insert(existing.id)
                case .mergeFolders:
                    guard source.isFolder, existing.isFolder else { throw DriveError.duplicateName }
                    try result.mergeMovingFolder(source.id, into: existing.id, includeTrashedChildren: false)
                    resultingSelection.insert(existing.id)
                }
            } else {
                var restored = source
                restored.parent = destination
                restored.trashedAt = nil
                result.items[restored.id] = restored
                resultingSelection.insert(restored.id)
            }
        }
        try result.validate()
        self = result
        return resultingSelection
    }

    // MARK: - Private Resolution Helpers

    private func activeSibling(named name: String, in parent: UUID?, ignoring: UUID? = nil) -> DriveItem? {
        let key = DriveFormat.nameKey(name)
        return items.values.first {
            $0.parent == parent && $0.trashedAt == nil && $0.id != ignoring && DriveFormat.nameKey($0.name) == key
        }
    }

    private mutating func appendVersion(from source: DriveItem, to targetID: UUID) throws {
        let resolvedSource = try source.resolvingCopySources()
        guard let current = resolvedSource.current else { throw DriveError.invalidData }
        let copyHint = current.blocks == nil ? (current.copyOf ?? current.id) : nil
        let version = DriveVersion(date: Date(), size: current.size, blocks: current.blocks, copyOf: copyHint)
        try addVersion(version, to: targetID)
    }

    private mutating func mergeMovingFolder(
        _ sourceFolderID: UUID,
        into destinationFolderID: UUID,
        includeTrashedChildren: Bool = false
    ) throws {
        let directChildren = DriveCollisionPlan.sortItemsForCollisionOrder(
            items.values.filter { child in
                child.parent == sourceFolderID && (includeTrashedChildren || child.trashedAt == nil)
            }
        )
        for child in directChildren {
            if let existing = activeSibling(named: child.name, in: destinationFolderID, ignoring: child.id) {
                if child.isFolder && existing.isFolder {
                    try mergeMovingFolder(child.id, into: existing.id, includeTrashedChildren: includeTrashedChildren)
                } else if !child.isFolder && !existing.isFolder {
                    try appendVersion(from: child, to: existing.id)
                    items.removeValue(forKey: child.id)
                } else {
                    let unique = try uniqueName(child.name, in: destinationFolderID, ignoring: child.id)
                    var moved = child
                    moved.parent = destinationFolderID
                    moved.name = unique
                    moved.trashedAt = nil
                    moved.modified = Date()
                    items[moved.id] = moved
                }
            } else {
                var moved = child
                moved.parent = destinationFolderID
                moved.trashedAt = nil
                moved.modified = Date()
                items[moved.id] = moved
            }
        }
        for child in items.values where child.parent == sourceFolderID && child.trashedAt != nil {
            var moved = child
            moved.parent = destinationFolderID
            items[moved.id] = moved
        }
        let hasRemainingChildren = items.values.contains { $0.parent == sourceFolderID }
        if !hasRemainingChildren {
            items.removeValue(forKey: sourceFolderID)
        }
    }

    private mutating func mergeCopiedFolder(
        _ sourceFolderID: UUID,
        into destinationFolderID: UUID,
        snapshotChildren: [UUID?: [DriveItem]]
    ) throws {
        let directChildren = DriveCollisionPlan.sortItemsForCollisionOrder(snapshotChildren[sourceFolderID, default: []])
        for child in directChildren {
            if let existing = activeSibling(named: child.name, in: destinationFolderID) {
                if child.isFolder && existing.isFolder {
                    try mergeCopiedFolder(child.id, into: existing.id, snapshotChildren: snapshotChildren)
                } else if !child.isFolder && !existing.isFolder {
                    try appendVersion(from: child, to: existing.id)
                } else {
                    let unique = try uniqueName(child.name, in: destinationFolderID)
                    _ = try insertSubtreeCopy(
                        of: child,
                        named: unique,
                        into: destinationFolderID,
                        snapshotChildren: snapshotChildren
                    )
                }
            } else {
                _ = try insertSubtreeCopy(
                    of: child,
                    named: child.name,
                    into: destinationFolderID,
                    snapshotChildren: snapshotChildren
                )
            }
        }
    }

    @discardableResult
    private mutating func insertSubtreeCopy(
        of root: DriveItem,
        named rootName: String,
        into destination: UUID?,
        snapshotChildren: [UUID?: [DriveItem]]
    ) throws -> UUID {
        var rootCopyID: UUID?
        var pending: [(source: DriveItem, parent: UUID?, name: String)] = [(root, destination, rootName)]
        while let (source, parent, name) = pending.popLast() {
            var copy = DriveItem(
                parent: parent,
                name: name,
                kind: source.kind,
                date: source.created,
                versions: source.versions
            )
            copy.starred = source.starred
            copy.modified = source.modified
            try insert(copy)
            if rootCopyID == nil { rootCopyID = copy.id }
            for child in snapshotChildren[source.id, default: []] {
                pending.append((child, copy.id, child.name))
            }
        }
        guard let rootCopyID else { throw DriveError.invalidData }
        return rootCopyID
    }
}
