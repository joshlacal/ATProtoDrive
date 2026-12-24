import Foundation
import ImageIO
import SwiftUI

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

    static func supports(_ item: DriveItem) -> Bool {
        guard let version = item.current, (1...Int64(maximumBytes)).contains(version.size) else { return false }
        return formats.contains(item.fileExtension)
    }

    func image(_ item: DriveItem, from storage: any DriveStorage) async throws -> CGImage? {
        guard Self.supports(item), let version = item.current else { return nil }
        try Task.checkCancellation()
        let key = version.blocks.joined() as NSString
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
