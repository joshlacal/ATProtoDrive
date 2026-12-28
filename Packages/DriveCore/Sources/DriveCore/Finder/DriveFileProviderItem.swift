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
}

public final class DriveRootFileProviderItem: NSObject, NSFileProviderItem, @unchecked Sendable {
    public var itemIdentifier: NSFileProviderItemIdentifier { .rootContainer }
    public var parentItemIdentifier: NSFileProviderItemIdentifier { .rootContainer }
    public var filename: String { "ATProtoDrive" }
    public var contentType: UTType { .folder }
    public var capabilities: NSFileProviderItemCapabilities {
        [.allowsReading, .allowsAddingSubItems, .allowsContentEnumerating]
    }
    public var itemVersion: NSFileProviderItemVersion {
        NSFileProviderItemVersion(contentVersion: Data("root".utf8), metadataVersion: Data("root".utf8))
    }

    public override init() {
        super.init()
    }
}

public final class DriveTrashFileProviderItem: NSObject, NSFileProviderItem, @unchecked Sendable {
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

    public override init() {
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
    public let itemVersion: NSFileProviderItemVersion
    public let isItemTrashed: Bool
    public let isUploaded: Bool
    public let isUploading: Bool
    public let contentPolicy: NSFileProviderContentPolicy = .inherited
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
        hasConflict: Bool
    ) -> StampMetadata {
        let parentItemIdentifier = parentItemIdentifier(for: item)
        let modDate = item.current?.date ?? item.modified
        let isItemTrashed = item.trashedAt != nil || catalog.ancestors(of: item).contains { $0.trashedAt != nil }

        let contentVersion: Data
        if item.isFolder {
            contentVersion = Data("folder".utf8)
        } else if let ver = item.current {
            contentVersion = Data("\(ver.id.uuidString.lowercased()):\(ver.size):\(ver.blockCount)".utf8)
        } else {
            contentVersion = Data("empty".utf8)
        }

        let modMillis = Int64((modDate.timeIntervalSinceReferenceDate * 1000.0).rounded())
        let metaPayload = "\(item.name)|\(parentItemIdentifier.rawValue)|\(modMillis)|\(item.starred)|\(item.trashedAt != nil)|\(isPendingUpload)|\(hasConflict)"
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
        badgedConflictIDs: Set<UUID>? = nil
    ) -> DriveItemStamp {
        let resolvedBadgedIDs = badgedConflictIDs ?? Self.conflictBadgedIDs(in: catalog, conflictItemIDs: conflictItemIDs)
        let hasConflict = resolvedBadgedIDs.contains(item.id)
        let metadata = makeStampMetadata(
            item: item,
            catalog: catalog,
            isPendingUpload: isPendingUpload,
            hasConflict: hasConflict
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
        childItemCount: Int? = nil
    ) {
        let resolvedBadgedIDs = badgedConflictIDs ?? Self.conflictBadgedIDs(in: catalog, conflictItemIDs: conflictItemIDs)
        let hasConflict = resolvedBadgedIDs.contains(item.id)
        let metadata = Self.makeStampMetadata(
            item: item,
            catalog: catalog,
            isPendingUpload: isPendingUpload,
            hasConflict: hasConflict
        )
        self.driveItemID = item.id
        self.itemIdentifier = NSFileProviderItemIdentifier(item.id.uuidString.lowercased())
        self.parentItemIdentifier = metadata.parentItemIdentifier

        self.filename = item.name
        if item.isFolder {
            self.contentType = .folder
            self.documentSize = nil
            let directChildren = childItemCount ?? catalog.items.values.filter { child in
                guard child.parent == item.id else { return false }
                if item.trashedAt == nil && child.trashedAt != nil { return false }
                if hiddenIDs.contains(child.id) { return false }
                return true
            }.count
            self.childItemCount = NSNumber(value: directChildren)
        } else {
            let resolved = item.contentType
            if resolved.conforms(to: .symbolicLink) || resolved.conforms(to: .aliasFile) || !resolved.isDeclared {
                self.contentType = .data
            } else {
                self.contentType = resolved
            }
            self.documentSize = NSNumber(value: item.current?.size ?? 0)
            self.childItemCount = nil
        }

        self.creationDate = item.created
        self.contentModificationDate = metadata.contentModificationDate
        self.isItemTrashed = metadata.isItemTrashed
        self.isUploaded = !isPendingUpload
        self.isUploading = false
        self.itemVersion = NSFileProviderItemVersion(
            contentVersion: metadata.contentVersion,
            metadataVersion: metadata.metadataVersion
        )

        if item.trashedAt != nil {
            self.capabilities = [.allowsReading, .allowsReparenting, .allowsRenaming, .allowsDeleting]
        } else if item.isFolder {
            self.capabilities = [
                .allowsReading,
                .allowsAddingSubItems,
                .allowsContentEnumerating,
                .allowsRenaming,
                .allowsReparenting,
                .allowsTrashing,
                .allowsDeleting,
                .allowsEvicting,
            ]
        } else {
            self.capabilities = [
                .allowsReading,
                .allowsWriting,
                .allowsRenaming,
                .allowsReparenting,
                .allowsTrashing,
                .allowsDeleting,
                .allowsEvicting,
            ]
        }

        var badges: [NSFileProviderItemDecorationIdentifier] = []
        if hasConflict {
            badges.append(DriveDecorationID.conflict)
        }
        if isPendingUpload {
            badges.append(DriveDecorationID.pendingUpload)
        }
        if item.starred && !self.isItemTrashed {
            badges.append(DriveDecorationID.starred)
        }
        self.decorations = badges.isEmpty ? nil : badges
        self.userInfo = [
            "atdStarred": item.starred,
            "atdPending": isPendingUpload,
            "atdConflict": hasConflict,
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
