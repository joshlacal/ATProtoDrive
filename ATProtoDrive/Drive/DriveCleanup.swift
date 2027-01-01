import SwiftUI

/// Which drive a destructive confirmation applies to, so warning copy matches reality.
enum DriveDeletionScope: Equatable, Sendable {
    case localMac
    case personalCloud
    case teamDrive
}

/// Something that can't be undone, waiting for a yes.
enum DriveDeletion: Equatable, Sendable {
    case items(Set<UUID>)
    /// What Trash shows, and everything in it when the question was asked.
    case trash(Set<UUID>, holding: Set<UUID>)
    case version(UUID, of: UUID)
    case versions(days: Int, DriveOldVersions)

    var title: String {
        switch self {
        case .items(let ids): "Delete \(Self.items(ids.count)) permanently?"
        case .trash: "Empty Trash?"
        case .version: "Delete this version permanently?"
        case .versions(let days, _): "Remove versions older than \(Self.age(days))?"
        }
    }

    var message: String {
        message(for: .personalCloud)
    }

    func message(for scope: DriveDeletionScope) -> String {
        switch (self, scope) {
        case (.items(let ids), .localMac):
            "This also deletes \(ids.count == 1 ? "its" : "their") earlier versions permanently from this Mac. You can't undo this."
        case (.items(let ids), .personalCloud):
            "This also deletes \(ids.count == 1 ? "its" : "their") earlier versions, \(Self.everywhere)"
        case (.items(let ids), .teamDrive):
            "This also deletes \(ids.count == 1 ? "its" : "their") earlier versions permanently for all team members. You can't undo this."
        case (.trash(let shown, _), .localMac):
            "\(Self.items(shown.count)) will be deleted permanently from this Mac. You can't undo this."
        case (.trash(let shown, _), .personalCloud):
            "\(Self.items(shown.count)) will be deleted permanently, \(Self.everywhere)"
        case (.trash(let shown, _), .teamDrive):
            "\(Self.items(shown.count)) will be deleted permanently for all team members. You can't undo this."
        case (.version, .localMac):
            "It will be deleted permanently from this Mac. You can't undo this."
        case (.version, .personalCloud):
            "It will be deleted \(Self.everywhere)"
        case (.version, .teamDrive):
            "It will be deleted permanently for all team members. You can't undo this."
        case (.versions(_, let old), .localMac):
            "\(Self.versions(old.count, old.bytes)) will be deleted permanently from this Mac. You can't undo this. Every file keeps its current version."
        case (.versions(_, let old), .personalCloud):
            "\(Self.versions(old.count, old.bytes)) will be deleted permanently, \(Self.everywhere) Every file keeps its current version."
        case (.versions(_, let old), .teamDrive):
            "\(Self.versions(old.count, old.bytes)) will be deleted permanently for all team members. You can't undo this. Every file keeps its current version."
        }
    }

    var action: String {
        switch self {
        case .items, .version: "Delete"
        case .trash: "Empty Trash"
        case .versions: "Remove"
        }
    }

    private static let everywhere = "on this server and on your other Macs. You can't undo this."

    private static func items(_ count: Int) -> String { "\(count.formatted()) \(count == 1 ? "item" : "items")" }

    static func versions(_ count: Int, _ bytes: Int64) -> String {
        "\(count.formatted()) \(count == 1 ? "version" : "versions") (\(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)))"
    }

    static func age(_ days: Int) -> String { days == 365 ? "1 year" : "\(days) days" }
}

/// Old versions as they were when counted.
struct DriveOldVersions: Equatable, Sendable {
    var ids: [UUID: Set<UUID>] = [:]
    var bytes: Int64 = 0
    var count: Int { ids.values.reduce(0) { $0 + $1.count } }
}

extension DriveBrowser {
    /// Writable On My Mac, Personal My Drive (v3), and Team Shared Drives support permanent deletion
    /// and aged-version pruning; read-only drives and legacy pre-v3 servers remain blocked.
    var canDelete: Bool {
        loaded && !readOnly && (cloud == nil || cloud is DriveV3Storage || cloud is TeamDriveStorage)
    }

    var deletionScope: DriveDeletionScope {
        if teamDrive != nil || cloud is TeamDriveStorage { return .teamDrive }
        if cloud == nil { return .localMac }
        return .personalCloud
    }

    /// Items that Trash shows. What a deleted folder holds isn't counted.
    var trashCount: Int { trashed.count }

    var trashed: Set<UUID> {
        Set(catalog.items.values.filter { item in
            item.trashedAt != nil && !catalog.ancestors(of: item).contains { $0.trashedAt != nil }
        }.map(\.id))
    }

    func deletePermanently(_ ids: Set<UUID>) {
        guard canDelete, !ids.isEmpty else { return }
        update("Deleting") { catalog in
            try catalog.deletePermanently(ids)
            return []
        }
    }

    var trashDeletion: DriveDeletion { .trash(trashed, holding: contents(of: trashed)) }

    private func contents(of roots: Set<UUID>) -> Set<UUID> {
        Set(catalog.items.values.filter { item in
            roots.contains(item.id) || catalog.ancestors(of: item).contains { roots.contains($0.id) }
        }.map(\.id))
    }

    func removeVersions(_ versions: Set<UUID>, of id: UUID) {
        guard canDelete, !versions.isEmpty else { return }
        update("Deleting version") { catalog in
            try catalog.removeVersions(versions, of: id)
            return [id]
        }
    }

    func removeVersions(_ old: DriveOldVersions) {
        guard canDelete, old.count > 0 else { return }
        update("Removing old versions") { catalog in
            for (id, versions) in old.ids {
                guard let item = catalog.items[id], let current = item.current else { continue }
                let left = versions.intersection(item.versions.map(\.id)).subtracting([current.id])
                if !left.isEmpty { try catalog.removeVersions(left, of: id) }
            }
            return []
        }
    }

    /// Never a file's current version.
    func versions(olderThan days: Int) -> DriveOldVersions {
        let date = Self.date(days)
        var old = DriveOldVersions()
        for item in catalog.items.values {
            for version in item.versions where version.id != item.current?.id && version.date < date {
                old.ids[item.id, default: []].insert(version.id)
                old.bytes += version.size
            }
        }
        return old
    }

    private static func date(_ days: Int) -> Date { Date() - TimeInterval(days) * 24 * 60 * 60 }

    func confirm(_ deletion: DriveDeletion) {
        self.deletion = nil
        switch deletion {
        case .items(let ids): deletePermanently(ids)
        case .trash(let shown, let holding):
            // Only what the question was about, and only if it is still in Trash.
            deletePermanently(shown.intersection(trashed).filter { contents(of: [$0]).isSubset(of: holding) })
        case .version(let version, let id): removeVersions([version], of: id)
        case .versions(_, let old):
            dialog = nil
            removeVersions(old)
        }
    }
}

extension View {
    /// `active` is false while a sheet in front asks instead.
    func confirmsDeletion(_ model: DriveBrowser, active: Bool = true) -> some View {
        confirmationDialog(
            model.deletion?.title ?? "",
            isPresented: Binding(get: { active && model.deletion != nil }, set: { if !$0, active { model.deletion = nil } }),
            presenting: model.deletion
        ) { deletion in
            Button(deletion.action, role: .destructive) { model.confirm(deletion) }
            Button("Cancel", role: .cancel) {}
        } message: { Text($0.message(for: model.deletionScope)) }
    }
}
