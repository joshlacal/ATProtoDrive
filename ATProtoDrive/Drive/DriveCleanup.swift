import SwiftUI

/// Something that can't be undone, waiting for a yes.
enum DriveDeletion: Equatable, Sendable {
    case items(Set<UUID>)
    /// The number of items shown in Trash.
    case trash(Int)
    case version(UUID, of: UUID)
    case versions(days: Int, count: Int, bytes: Int64)

    var title: String {
        switch self {
        case .items(let ids): "Delete \(Self.items(ids.count)) permanently?"
        case .trash: "Empty Trash?"
        case .version: "Delete this version permanently?"
        case .versions(let days, _, _): "Remove versions older than \(Self.age(days))?"
        }
    }

    var message: String {
        switch self {
        case .items(let ids):
            "This also deletes \(ids.count == 1 ? "its" : "their") earlier versions, \(Self.everywhere)"
        case .trash(let count): "\(Self.items(count)) will be deleted permanently, \(Self.everywhere)"
        case .version: "It will be deleted \(Self.everywhere)"
        case .versions(_, let count, let bytes):
            "\(Self.versions(count, bytes)) will be deleted permanently, \(Self.everywhere) Every file keeps its current version."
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

extension DriveBrowser {
    /// Older cloud drives can't delete, and On My Mac doesn't offer it yet.
    var canDelete: Bool { loaded && !readOnly && cloud is DriveV3Storage }

    /// Items that Trash shows. What a deleted folder holds isn't counted.
    var trashCount: Int { trashed.count }

    private var trashed: Set<UUID> {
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

    func emptyTrash() { deletePermanently(trashed) }

    func removeVersions(_ versions: Set<UUID>, of id: UUID) {
        guard canDelete, !versions.isEmpty else { return }
        update("Deleting version") { catalog in
            try catalog.removeVersions(versions, of: id)
            return [id]
        }
    }

    func removeVersions(olderThan days: Int) {
        guard canDelete else { return }
        let date = Self.date(days)
        update("Removing old versions") { catalog in
            _ = catalog.removeVersions(before: date)
            return []
        }
    }

    /// What `removeVersions(olderThan:)` would remove.
    func versions(olderThan days: Int) -> (count: Int, bytes: Int64) {
        let date = Self.date(days)
        var count = 0, bytes: Int64 = 0
        for item in catalog.items.values {
            for version in item.versions where version.id != item.current?.id && version.date < date {
                count += 1
                bytes += version.size
            }
        }
        return (count, bytes)
    }

    private static func date(_ days: Int) -> Date { Date() - TimeInterval(days) * 24 * 60 * 60 }

    func confirm(_ deletion: DriveDeletion) {
        self.deletion = nil
        switch deletion {
        case .items(let ids): deletePermanently(ids)
        case .trash: emptyTrash()
        case .version(let version, let id): removeVersions([version], of: id)
        case .versions(let days, _, _):
            dialog = nil
            removeVersions(olderThan: days)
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
        } message: { Text($0.message) }
    }
}
