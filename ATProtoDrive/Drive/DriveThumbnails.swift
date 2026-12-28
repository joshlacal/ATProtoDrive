import Darwin
import Foundation
import ImageIO
import SwiftUI
import DriveCore

/// Bounded, memory-only thumbnails belong to a single Drive window. Scrolling
/// through a remote directory never fetches the file payloads automatically.
actor DriveThumbnails {
    private static let maximumBytes = 16 * 1024 * 1024
    private static let maximumSide = 320
    private static let formats: Set<String> = ["avif", "gif", "heic", "heif", "jpeg", "jpg", "png", "tif", "tiff", "webp"]
    private let cache = NSCache<NSString, CGImage>()

    init() {
        cache.totalCostLimit = 24 * 1024 * 1024
        cache.countLimit = 160
    }

    func clear() {
        cache.removeAllObjects()
    }

    func hasCachedImage(for item: DriveItem) -> Bool {
        guard let version = item.current else { return false }
        return cache.object(forKey: version.id.uuidString as NSString) != nil
    }

    static func supports(_ item: DriveItem) -> Bool {
        guard let version = item.current else { return false }
        return supports(version: version, fileExtension: item.fileExtension)
    }

    static func supports(version: DriveVersion, fileExtension: String) -> Bool {
        (1...Int64(maximumBytes)).contains(version.size) && formats.contains(fileExtension.lowercased())
    }

    func image(_ item: DriveItem, from storage: any DriveStorage) async throws -> CGImage? {
        guard let version = item.current else { return nil }
        return try await image(version: version, fileExtension: item.fileExtension, from: storage)
    }

    func image(version: DriveVersion, fileExtension: String, from storage: any DriveReadable) async throws -> CGImage? {
        guard Self.supports(version: version, fileExtension: fileExtension) else { return nil }
        try Task.checkCancellation()
        let key = version.id.uuidString as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let data = try await DriveFiles.read(version, from: storage, maximum: Self.maximumBytes)
        try Task.checkCancellation()
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options) else { return nil }
        let parameters = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: Self.maximumSide,
            kCGImageSourceCreateThumbnailWithTransform: true
        ] as [CFString: Any] as CFDictionary
        guard let preview = CGImageSourceCreateThumbnailAtIndex(source, 0, parameters),
              max(preview.width, preview.height) <= Self.maximumSide else { return nil }
        try Task.checkCancellation()
        cache.setObject(preview, forKey: key, cost: preview.bytesPerRow * preview.height)
        return preview
    }
}

struct DriveThumbnail: View {
    let model: DriveBrowser
    let item: DriveItem
    let size: CGFloat
    @State private var rendered: CGImage?

    var body: some View {
        let available = model.account == nil || model.offlineStatus != nil
        let version = available && DriveThumbnails.supports(item) ? item.current : nil
        Group {
            if let rendered, version != nil {
                Image(decorative: rendered, scale: 2)
                    .resizable().scaledToFit()
                    .frame(maxWidth: size * 1.65, maxHeight: size * 1.24)
                    .accessibilityLabel(item.typeLabel)
            } else { DriveIcon(item: item, size: size) }
        }
        .task(id: version) {
            rendered = nil
            guard version != nil else { return }
            let thumbnail = try? await model.thumbnails.image(item, from: model.storage)
            guard !Task.isCancelled else { return }
            rendered = thumbnail
        }
    }
}

/// Local snippets are always plain text. They never use Quick Look, create a
/// temporary copy, or ask a replica or network-backed store for bytes.
struct DriveTextPreview: Equatable, Sendable {
    static let maximumBytes = 64 * 1024
    private static let extensions: Set<String> = ["txt", "md", "csv", "log", "json", "yaml", "yml", "toml"]
    let text: String

    static func supports(_ item: DriveItem, version: DriveVersion) -> Bool {
        !item.isFolder && item.trashedAt == nil && extensions.contains(item.fileExtension)
            && (0...Int64(maximumBytes)).contains(version.size)
    }

    /// The immediate predecessor can be too large even when an older version is readable.
    static func comparisonHistory(for item: DriveItem) -> [DriveVersion] {
        guard let current = item.current, supports(item, version: current) else { return [] }
        return item.versions.dropLast().reversed().filter { supports(item, version: $0) }
    }

    @MainActor
    static func localSource(for item: DriveItem, in model: DriveBrowser) -> DiskDriveStorage? {
        guard model.account == nil, !model.readOnly, model.query.section != .trash,
              let disk = model.storage as? DiskDriveStorage, disk === model.library.disk,
              let current = item.current, supports(item, version: current) else { return nil }
        return disk
    }

    static func decodedText(_ data: Data) -> String? {
        guard data.count <= Self.maximumBytes, let source = String(data: data, encoding: .utf8),
              !source.unicodeScalars.contains(where: {
                  ($0.value < 32 && ![9, 10, 13].contains($0.value)) || (127...159).contains($0.value)
              }) else { return nil }
        return source
    }

    init?(data: Data) {
        guard let source = Self.decodedText(data) else { return nil }
        // Cap layout work even for a single very long line or combining sequence.
        let excerpt = source.unicodeScalars.prefix(512)
        text = String(excerpt) + (excerpt.endIndex == source.unicodeScalars.endIndex ? "" : "…")
    }
}

extension DiskDriveStorage {
    func inspectorPreview(_ version: DriveVersion) -> DriveTextPreview? {
        guard let data = inspectorData(version) else { return nil }
        return DriveTextPreview(data: data)
    }

    /// The comparison must never use a shortened excerpt as a complete document.
    func inspectorDocument(_ version: DriveVersion) -> String? {
        guard let data = inspectorData(version) else { return nil }
        return DriveTextPreview.decodedText(data)
    }

    /// A snippet fits in one immutable block. Restrict the synchronous read
    /// to regular, already-local bytes and verify length and digest on that fd.
    private func inspectorData(_ version: DriveVersion) -> Data? {
        guard root.isFileURL, !Task.isCancelled, version.size <= DriveTextPreview.maximumBytes,
              (try? version.validate()) != nil, let blocks = version.blocks else { return nil }
        guard let key = blocks.first else { return Data() }
        guard blocks.count == 1 else { return nil }

        // Darwin's policy is thread-scoped. Never suspend between set and restore.
        let policy = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let original = getiopolicy_np(policy, IOPOL_SCOPE_THREAD)
        guard original >= 0, setiopolicy_np(policy, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else { return nil }
        defer { _ = setiopolicy_np(policy, IOPOL_SCOPE_THREAD, original) }

        let path = root.appendingPathComponent("Objects").appendingPathComponent(key).path
        // Foundation's temporary directory uses the system /var alias on some Macs.
        let localPath = path.hasPrefix("/var/") ? "/private" + path : path
        let fd = open(localPath, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        var volume = statfs()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_flags & UInt32(SF_DATALESS) == 0, info.st_size == version.size,
              fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0,
              let data = try? handle.read(upToCount: Int(version.size) + 1),
              data.count == version.size, DriveFormat.digest(data) == key, !Task.isCancelled else { return nil }
        return data
    }
}
