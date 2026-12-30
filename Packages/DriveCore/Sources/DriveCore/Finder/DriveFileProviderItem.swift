import CryptoKit
import FileProvider
import Foundation
import UniformTypeIdentifiers

public enum DriveDecorationID {
    public static let pendingUpload = NSFileProviderItemDecorationIdentifier(rawValue: "blue.catbird.atprotodrive.FileProvider.pendingUpload")
    public static let conflict = NSFileProviderItemDecorationIdentifier(rawValue: "blue.catbird.atprotodrive.FileProvider.conflict")
    public static let starred = NSFileProviderItemDecorationIdentifier(rawValue: "blue.catbird.atprotodrive.FileProvider.starred")
}

public enum DriveCustomActionID {
    public static let syncNow = NSFileProviderExtensionActionIdentifier(rawValue: "blue.catbird.atprotodrive.FileProvider.syncNow")
    public static let star = NSFileProviderExtensionActionIdentifier(rawValue: "blue.catbird.atprotodrive.FileProvider.star")
    public static let unstar = NSFileProviderExtensionActionIdentifier(rawValue: "blue.catbird.atprotodrive.FileProvider.unstar")
    public static let revealInApp = NSFileProviderExtensionActionIdentifier(rawValue: "blue.catbird.atprotodrive.FileProvider.revealInApp")
    public static let resolveConflict = NSFileProviderExtensionActionIdentifier(rawValue: "blue.catbird.atprotodrive.FileProvider.resolveConflict")
    public static let copyLink = NSFileProviderExtensionActionIdentifier(rawValue: "blue.catbird.atprotodrive.FileProvider.copyLink")
    public static let keepOffline = NSFileProviderExtensionActionIdentifier(rawValue: "blue.catbird.atprotodrive.FileProvider.keepOffline")
    public static let evictLocal = NSFileProviderExtensionActionIdentifier(rawValue: "blue.catbird.atprotodrive.FileProvider.evictLocal")
}

public final class DriveRootFileProviderItem: NSObject, NSFileProviderItem, @unchecked Sendable {
    public let filename: String
    public let childItemCount: NSNumber?

    public init(displayName: String = "ATProtoDrive", childItemCount: Int? = nil) {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.filename = trimmed.isEmpty ? "ATProtoDrive" : trimmed
        self.childItemCount = childItemCount.map { NSNumber(value: $0) }
        super.init()
    }

    public var itemIdentifier: NSFileProviderItemIdentifier { .rootContainer }
    public var parentItemIdentifier: NSFileProviderItemIdentifier { .rootContainer }
    public var contentType: UTType { .folder }
    public var capabilities: NSFileProviderItemCapabilities {
        [.allowsReading, .allowsAddingSubItems, .allowsContentEnumerating]
    }
    public var itemVersion: NSFileProviderItemVersion {
        NSFileProviderItemVersion(contentVersion: Data("root".utf8), metadataVersion: Data("root".utf8))
    }

    override public init() {
        super.init()
    }
}

public final class DriveTrashFileProviderItem: NSObject, NSFileProviderItem, @unchecked Sendable {
    public let childItemCount: NSNumber?

    public init(childItemCount: Int? = nil) {
        self.childItemCount = childItemCount.map { NSNumber(value: $0) }
        super.init()
    }

    public var itemIdentifier: NSFileProviderItemIdentifier { .trashContainer }
    public var parentItemIdentifier: NSFileProviderItemIdentifier { .trashContainer }
    public var filename: String { "Trash" }
    public var contentType: UTType { .folder }
    public var capabilities: NSFileProviderItemCapabilities {
        [.allowsReading, .allowsContentEnumerating]
    }
    public var itemVersion: NSFileProviderItemVersion {
        NSFileProviderItemVersion(contentVersion: Data("trash".utf8), metadataVersion: Data("trash".utf8))
    }

    override public init() {
        super.init()
    }
}

public final class DriveFileProviderItem: NSObject, NSFileProviderItem, NSFileProviderItemDecorating, @unchecked Sendable {
    public let driveItemID: UUID
    public let itemIdentifier: NSFileProviderItemIdentifier
    public let parentItemIdentifier: NSFileProviderItemIdentifier
    public let filename: String
    public let contentType: UTType
    public let capabilities: NSFileProviderItemCapabilities
    public let documentSize: NSNumber?
    public let childItemCount: NSNumber?
    public let creationDate: Date?
    public let contentModificationDate: Date?
    public let lastUsedDate: Date?
    public let itemVersion: NSFileProviderItemVersion
    public let isItemTrashed: Bool
    public let isUploaded: Bool
    public let isUploading: Bool
    public let uploadingError: (any Error)?
    public let downloadingError: (any Error)?
    public let isMostRecentVersionDownloaded: Bool
    public let isShared: Bool
    public let isSharedByCurrentUser: Bool
    public let contentPolicy: NSFileProviderContentPolicy
    public let decorations: [NSFileProviderItemDecorationIdentifier]?
    public let userInfo: [AnyHashable: Any]?

    public static func conflictBadgedIDs(in catalog: DriveCatalog, conflictItemIDs: Set<UUID>) -> Set<UUID> {
        guard !conflictItemIDs.isEmpty else { return [] }
        var badged = conflictItemIDs
        for conflictID in conflictItemIDs {
            if let conflictItem = catalog.items[conflictID] {
                for ancestor in catalog.ancestors(of: conflictItem) {
                    badged.insert(ancestor.id)
                }
            }
        }
        return badged
    }

    public static func contentVersion(for item: DriveItem) -> Data {
        if item.isFolder {
            return Data("folder".utf8)
        } else if let ver = item.current {
            return Data("\(ver.id.uuidString.lowercased()):\(ver.size):\(ver.blockCount)".utf8)
        } else {
            return Data("empty".utf8)
        }
    }

    public static func resolvedContentType(for item: DriveItem) -> UTType {
        if item.isFolder {
            return .folder
        }
        let resolved = item.contentType
        if resolved.conforms(to: .symbolicLink) || resolved.conforms(to: .aliasFile) {
            return .data
        }
        if resolved.isDeclared {
            return resolved
        }
        let fallback: UTType? = switch item.fileExtension {
        case "md", "markdown", "txt", "log", "csv", "tsv", "toml", "yaml", "yml", "ini", "conf", "cfg", "env":
            .plainText
        case "json", "jsonl":
            .json
        case "xml":
            .xml
        case "html", "htm":
            .html
        case "rs", "ts", "tsx", "js", "jsx", "mjs", "cjs", "swift", "kt", "kts", "py", "go", "rb", "sh", "zsh", "bash", "sql", "css", "scss", "c", "h", "cpp", "hpp", "m", "mm", "java":
            .sourceCode
        case "svg":
            .svg
        case "webp":
            .webP
        case "pdf":
            .pdf
        case "avif":
            .image
        default:
            nil
        }
        if let fallback, fallback.isDeclared {
            return fallback
        }
        return .data
    }

    public static func sharedState(
        for item: DriveItem,
        in catalog: DriveCatalog,
        isTeamDrive: Bool = false,
        currentAccountDID: String? = nil,
        isReadOnlyOverride: Bool? = nil
    ) -> (isShared: Bool, isSharedByCurrentUser: Bool, isReadOnly: Bool) {
        if isTeamDrive {
            return (true, false, isReadOnlyOverride ?? false)
        }
        let mount = item.sharedMount ?? catalog.ancestors(of: item).reversed().compactMap(\.sharedMount).first
        if let mount {
            let ownedByCurrent = currentAccountDID != nil && mount.ownerDID == currentAccountDID
            let readOnly = isReadOnlyOverride ?? !mount.role.canWrite
            return (true, ownedByCurrent, readOnly)
        }
        return (false, false, isReadOnlyOverride ?? false)
    }

    private struct StampMetadata {
        let parentItemIdentifier: NSFileProviderItemIdentifier
        let contentModificationDate: Date
        let isItemTrashed: Bool
        let contentVersion: Data
        let metadataVersion: Data
    }

    public static func parentItemIdentifier(for item: DriveItem) -> NSFileProviderItemIdentifier {
        if item.trashedAt != nil {
            return .trashContainer
        } else if let parent = item.parent {
            return NSFileProviderItemIdentifier(parent.uuidString.lowercased())
        } else {
            return .rootContainer
        }
    }

    private static func makeStampMetadata(
        item: DriveItem,
        catalog: DriveCatalog,
        isPendingUpload: Bool,
        isUploading: Bool,
        hasConflict: Bool,
        isDownloadedLocally: Bool,
        isPinnedOffline: Bool,
        isReadOnly: Bool,
        uploadingErrorCode: Int?
    ) -> StampMetadata {
        let parentItemIdentifier = parentItemIdentifier(for: item)
        let modDate = item.current?.date ?? item.modified
        let isItemTrashed = item.trashedAt != nil || catalog.ancestors(of: item).contains { $0.trashedAt != nil }
        let contentVersion = Self.contentVersion(for: item)

        let modMillis = Int64((modDate.timeIntervalSinceReferenceDate * 1000.0).rounded())
        let errorTag = uploadingErrorCode.map(String.init) ?? "none"
        let metaPayload = "\(item.name)|\(parentItemIdentifier.rawValue)|\(modMillis)|\(item.starred)|\(isItemTrashed)|\(isPendingUpload)|\(isUploading)|\(hasConflict)|\(isDownloadedLocally)|\(isPinnedOffline)|\(isReadOnly)|\(errorTag)"
        let metadataVersion = Data(SHA256.hash(data: Data(metaPayload.utf8)))

        return StampMetadata(
            parentItemIdentifier: parentItemIdentifier,
            contentModificationDate: modDate,
            isItemTrashed: isItemTrashed,
            contentVersion: contentVersion,
            metadataVersion: metadataVersion
        )
    }

    public static func makeStamp(
        item: DriveItem,
        catalog: DriveCatalog,
        isPendingUpload: Bool,
        conflictItemIDs: Set<UUID> = [],
        badgedConflictIDs: Set<UUID>? = nil,
        isUploading: Bool = false,
        isDownloadedLocally: Bool = true,
        isPinnedOffline: Bool = false,
        isTeamDrive: Bool = false,
        currentAccountDID: String? = nil,
        isReadOnlyOverride: Bool? = nil,
        uploadingError: (any Error)? = nil
    ) -> DriveItemStamp {
        let resolvedBadgedIDs = badgedConflictIDs ?? Self.conflictBadgedIDs(in: catalog, conflictItemIDs: conflictItemIDs)
        let hasConflict = resolvedBadgedIDs.contains(item.id)
        let shared = Self.sharedState(
            for: item,
            in: catalog,
            isTeamDrive: isTeamDrive,
            currentAccountDID: currentAccountDID,
            isReadOnlyOverride: isReadOnlyOverride
        )
        // Direct-conflict uploadingError is already captured by `hasConflict` in the stamp payload;
        // hash only explicit domain-level `uploadingError` so `makeStamp(badgedConflictIDs:)` stays
        // identical to `DriveFileProviderItem(conflictItemIDs:).stamp`.
        let metadata = makeStampMetadata(
            item: item,
            catalog: catalog,
            isPendingUpload: isPendingUpload,
            isUploading: isUploading && isPendingUpload,
            hasConflict: hasConflict,
            isDownloadedLocally: isDownloadedLocally,
            isPinnedOffline: isPinnedOffline,
            isReadOnly: shared.isReadOnly,
            uploadingErrorCode: uploadingError.map { ($0 as NSError).code }
        )
        return DriveItemStamp(
            parentRawID: metadata.parentItemIdentifier.rawValue,
            name: item.name,
            contentVersion: metadata.contentVersion,
            metadataVersion: metadata.metadataVersion,
            isTrashed: metadata.isItemTrashed,
            isFolder: item.isFolder,
            isHidden: false
        )
    }

    private static func resolvedUploadingError(explicit: (any Error)?, directConflict: Bool) -> (any Error)? {
        if let explicit {
            return explicit
        }
        if directConflict {
            return NSFileProviderError(
                .cannotSynchronize,
                userInfo: [
                    NSLocalizedDescriptionKey: "Sync conflict — open ATProtoDrive to resolve.",
                ]
            )
        }
        return nil
    }

    public static func directChildCounts(in catalog: DriveCatalog, hiddenIDs: Set<UUID>) -> [UUID: Int] {
        var counts: [UUID: Int] = [:]
        for child in catalog.items.values {
            guard let parentID = child.parent,
                  !hiddenIDs.contains(child.id),
                  let parent = catalog.items[parentID],
                  parent.isFolder
            else { continue }
            if parent.trashedAt == nil && child.trashedAt != nil { continue }
            counts[parentID, default: 0] += 1
        }
        return counts
    }

    public init(
        item: DriveItem,
        catalog: DriveCatalog,
        isPendingUpload: Bool,
        conflictItemIDs: Set<UUID> = [],
        badgedConflictIDs: Set<UUID>? = nil,
        hiddenIDs: Set<UUID> = [],
        childItemCount: Int? = nil,
        isUploading: Bool = false,
        isCloudDomain: Bool = false,
        isTeamDrive: Bool = false,
        currentAccountDID: String? = nil,
        isDownloadedLocally: Bool = true,
        isPinnedOffline: Bool = false,
        canEvictLocally: Bool = false,
        isReadOnlyOverride: Bool? = nil,
        uploadingError: (any Error)? = nil,
        downloadingError: (any Error)? = nil
    ) {
        let resolvedBadgedIDs = badgedConflictIDs ?? Self.conflictBadgedIDs(in: catalog, conflictItemIDs: conflictItemIDs)
        let hasConflict = resolvedBadgedIDs.contains(item.id)
        let directConflict = conflictItemIDs.contains(item.id)
        let shared = Self.sharedState(
            for: item,
            in: catalog,
            isTeamDrive: isTeamDrive,
            currentAccountDID: currentAccountDID,
            isReadOnlyOverride: isReadOnlyOverride
        )
        let resolvedUploading = isUploading && isPendingUpload
        let resolvedUploadingError = Self.resolvedUploadingError(explicit: uploadingError, directConflict: directConflict)
        let metadata = Self.makeStampMetadata(
            item: item,
            catalog: catalog,
            isPendingUpload: isPendingUpload,
            isUploading: resolvedUploading,
            hasConflict: hasConflict,
            isDownloadedLocally: isDownloadedLocally,
            isPinnedOffline: isPinnedOffline,
            isReadOnly: shared.isReadOnly,
            uploadingErrorCode: uploadingError.map { ($0 as NSError).code }
        )
        self.driveItemID = item.id
        self.itemIdentifier = NSFileProviderItemIdentifier(item.id.uuidString.lowercased())
        self.parentItemIdentifier = metadata.parentItemIdentifier

        self.filename = item.name
        self.contentType = Self.resolvedContentType(for: item)
        if item.isFolder {
            self.documentSize = nil
            let directChildren = childItemCount ?? catalog.items.values.filter { child in
                guard child.parent == item.id else { return false }
                if item.trashedAt == nil && child.trashedAt != nil { return false }
                if hiddenIDs.contains(child.id) { return false }
                return true
            }.count
            self.childItemCount = NSNumber(value: directChildren)
        } else {
            self.documentSize = NSNumber(value: item.current?.size ?? 0)
            self.childItemCount = nil
        }

        self.creationDate = item.created
        self.contentModificationDate = metadata.contentModificationDate
        self.isItemTrashed = metadata.isItemTrashed
        self.lastUsedDate = (!item.isFolder && !metadata.isItemTrashed) ? metadata.contentModificationDate : nil

        self.isUploaded = !isPendingUpload
        self.isUploading = resolvedUploading
        self.uploadingError = resolvedUploadingError
        self.downloadingError = downloadingError
        self.isMostRecentVersionDownloaded = isDownloadedLocally
        self.isShared = shared.isShared
        self.isSharedByCurrentUser = shared.isSharedByCurrentUser
        self.contentPolicy = (isPinnedOffline && !metadata.isItemTrashed)
            ? .downloadEagerlyAndKeepDownloaded
            : .inherited
        self.itemVersion = NSFileProviderItemVersion(
            contentVersion: metadata.contentVersion,
            metadataVersion: metadata.metadataVersion
        )

        if metadata.isItemTrashed {
            if item.isFolder {
                self.capabilities = [
                    .allowsReading,
                    .allowsContentEnumerating,
                    .allowsReparenting,
                    .allowsRenaming,
                    .allowsDeleting,
                ]
            } else {
                self.capabilities = [
                    .allowsReading,
                    .allowsReparenting,
                    .allowsRenaming,
                    .allowsDeleting,
                ]
            }
        } else if shared.isReadOnly {
            if item.isFolder {
                self.capabilities = [.allowsReading, .allowsContentEnumerating]
            } else {
                self.capabilities = [.allowsReading]
            }
        } else if item.isFolder {
            self.capabilities = [
                .allowsReading,
                .allowsAddingSubItems,
                .allowsContentEnumerating,
                .allowsRenaming,
                .allowsReparenting,
                .allowsTrashing,
                .allowsDeleting,
            ]
        } else {
            self.capabilities = [
                .allowsReading,
                .allowsWriting,
                .allowsRenaming,
                .allowsReparenting,
                .allowsTrashing,
                .allowsDeleting,
            ]
        }

        var badges: [NSFileProviderItemDecorationIdentifier] = []
        if hasConflict {
            badges.append(DriveDecorationID.conflict)
        }
        if isPendingUpload {
            badges.append(DriveDecorationID.pendingUpload)
        }
        if item.starred && !metadata.isItemTrashed {
            badges.append(DriveDecorationID.starred)
        }
        self.decorations = badges.isEmpty ? nil : badges
        self.userInfo = [
            "atdStarred": item.starred,
            "atdPending": isPendingUpload,
            "atdUploading": resolvedUploading,
            "atdConflict": hasConflict,
            "atdTrashed": metadata.isItemTrashed,
            "atdIsCloud": isCloudDomain,
            "atdDownloaded": isDownloadedLocally,
            "atdPinned": isPinnedOffline,
            "atdCanEvict": canEvictLocally && isDownloadedLocally && !isPendingUpload && !metadata.isItemTrashed,
            "atdIsFolder": item.isFolder,
            "atdReadOnly": shared.isReadOnly,
        ]

        super.init()
    }

    public var stamp: DriveItemStamp {
        DriveItemStamp(
            parentRawID: parentItemIdentifier.rawValue,
            name: filename,
            contentVersion: itemVersion.contentVersion,
            metadataVersion: itemVersion.metadataVersion,
            isTrashed: isItemTrashed,
            isFolder: contentType == .folder,
            isHidden: false
        )
    }
}
