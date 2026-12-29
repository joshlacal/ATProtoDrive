import AVFoundation
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import QuickLookThumbnailing
import SwiftUI

/// Bounded, memory-only lazy thumbnails belonging to a single Drive window.
/// Cloud thumbnails are bounded in size and concurrency and never persist raw
/// decrypted payloads on disk. Local and offline-synced files also render
/// thumbnails for PDFs, videos, and rich documents.
actor DriveThumbnails {
    static let defaultMaximumBytes = 16 * 1024 * 1024
    static let defaultLocalDocumentMaximumBytes = 64 * 1024 * 1024
    static let defaultLocalMediaMaximumBytes = Int(DriveFormat.maximumQuickLookBytes)
    static let defaultMaximumSide = 320
    static let defaultMaxConcurrentFetches = 4

    private static let rasterFormats: Set<String> = [
        "avif", "gif", "heic", "heif", "jpeg", "jpg", "png", "tif", "tiff", "webp"
    ]
    private static let pdfFormats: Set<String> = ["pdf"]
    private static let videoFormats: Set<String> = [
        "avi", "m2ts", "m4v", "mkv", "mov", "mp4", "mpeg", "mpg", "mts", "webm"
    ]
    private static let richDocumentFormats: Set<String> = [
        "doc", "docx", "epub", "key", "numbers", "odp", "ods", "odt",
        "pages", "ppt", "pptx", "rtf", "xls", "xlsx"
    ]

    private enum FormatKind: Sendable {
        case raster
        case pdf
        case video
        case richDocument
    }

    private struct InFlightEntry {
        let task: Task<CGImage?, Error>
        var consumers: Set<UUID>
    }

    private let cache = NSCache<NSString, CGImage>()
    private let maximumSide: Int
    private let maxConcurrentFetches: Int

    private var activeFetches = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    private var inFlight: [UUID: InFlightEntry] = [:]

    init(
        maximumSide: Int = DriveThumbnails.defaultMaximumSide,
        maxConcurrentFetches: Int = DriveThumbnails.defaultMaxConcurrentFetches,
        totalCostLimit: Int = 24 * 1024 * 1024,
        countLimit: Int = 160
    ) {
        self.maximumSide = max(32, maximumSide)
        self.maxConcurrentFetches = max(1, maxConcurrentFetches)
        cache.totalCostLimit = totalCostLimit
        cache.countLimit = countLimit
    }

    func clear() {
        for entry in inFlight.values {
            entry.task.cancel()
        }
        inFlight.removeAll()
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.continuation.resume(throwing: CancellationError())
        }
        cache.removeAllObjects()
    }

    func hasCachedImage(for item: DriveItem) -> Bool {
        guard let version = item.current else { return false }
        return cache.object(forKey: version.id.uuidString as NSString) != nil
    }

    func cachedImage(for versionID: UUID) -> CGImage? {
        cache.object(forKey: versionID.uuidString as NSString)
    }

    private static func formatKind(for fileExtension: String) -> FormatKind? {
        let ext = fileExtension.lowercased()
        if rasterFormats.contains(ext) { return .raster }
        if pdfFormats.contains(ext) { return .pdf }
        if videoFormats.contains(ext) { return .video }
        if richDocumentFormats.contains(ext) { return .richDocument }
        return nil
    }

    private static func maximumBytes(for kind: FormatKind, local: Bool) -> Int? {
        switch kind {
        case .raster:
            return defaultMaximumBytes
        case .pdf:
            return local ? defaultLocalDocumentMaximumBytes : defaultMaximumBytes
        case .video:
            return local ? defaultLocalMediaMaximumBytes : nil
        case .richDocument:
            return local ? defaultLocalDocumentMaximumBytes : nil
        }
    }

    static func supports(_ item: DriveItem, local: Bool = false) -> Bool {
        guard !item.isFolder, item.trashedAt == nil, let version = item.current else { return false }
        return supports(version: version, fileExtension: item.fileExtension, local: local)
    }

    static func supports(version: DriveVersion, fileExtension: String, local: Bool = false) -> Bool {
        guard let kind = formatKind(for: fileExtension),
              let limit = maximumBytes(for: kind, local: local) else { return false }
        return (1...Int64(limit)).contains(version.size)
    }

    func image(_ item: DriveItem, from storage: any DriveStorage, local: Bool? = nil) async throws -> CGImage? {
        guard !item.isFolder, let version = item.current else { return nil }
        return try await image(version: version, fileExtension: item.fileExtension, from: storage, local: local)
    }

    func image(
        version: DriveVersion,
        fileExtension: String,
        from storage: any DriveReadable,
        local: Bool? = nil
    ) async throws -> CGImage? {
        let isLocal = local ?? (storage is DiskDriveStorage || storage is DriveReplica)
        guard let kind = Self.formatKind(for: fileExtension),
              let maxBytes = Self.maximumBytes(for: kind, local: isLocal),
              (1...Int64(maxBytes)).contains(version.size) else { return nil }
        try Task.checkCancellation()

        let key = version.id.uuidString as NSString
        if let hit = cache.object(forKey: key) { return hit }

        let consumerID = UUID()
        let task: Task<CGImage?, Error>
        if var existing = inFlight[version.id] {
            existing.consumers.insert(consumerID)
            inFlight[version.id] = existing
            task = existing.task
        } else {
            let maxSide = maximumSide
            let ext = fileExtension.lowercased()
            let created = Task<CGImage?, Error> {
                try await self.acquireFetchSlot()
                defer { self.releaseFetchSlot() }

                try Task.checkCancellation()
                let preview = try await Self.renderThumbnail(
                    version: version,
                    fileExtension: ext,
                    kind: kind,
                    maxBytes: maxBytes,
                    maxPixelSize: maxSide,
                    from: storage
                )
                try Task.checkCancellation()
                if let preview {
                    self.storeThumbnail(preview, forKey: version.id)
                }
                return preview
            }
            inFlight[version.id] = InFlightEntry(task: created, consumers: [consumerID])
            task = created
        }

        return try await withTaskCancellationHandler {
            defer { releaseConsumer(versionID: version.id, consumerID: consumerID) }
            return try await task.value
        } onCancel: {
            Task { await self.releaseConsumer(versionID: version.id, consumerID: consumerID) }
        }
    }

    private func storeThumbnail(_ image: CGImage, forKey versionID: UUID) {
        cache.setObject(image, forKey: versionID.uuidString as NSString, cost: image.bytesPerRow * image.height)
    }

    private func releaseConsumer(versionID: UUID, consumerID: UUID) {
        guard var entry = inFlight[versionID] else { return }
        entry.consumers.remove(consumerID)
        if entry.consumers.isEmpty {
            inFlight.removeValue(forKey: versionID)
            entry.task.cancel()
        } else {
            inFlight[versionID] = entry
        }
    }

    private func acquireFetchSlot() async throws {
        try Task.checkCancellation()
        if activeFetches < maxConcurrentFetches {
            activeFetches += 1
            return
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if activeFetches < maxConcurrentFetches {
                    activeFetches += 1
                    continuation.resume()
                } else {
                    waiters.append((id: waiterID, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func releaseFetchSlot() {
        while !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume()
            return
        }
        activeFetches = max(0, activeFetches - 1)
    }

    private nonisolated static func renderThumbnail(
        version: DriveVersion,
        fileExtension: String,
        kind: FormatKind,
        maxBytes: Int,
        maxPixelSize: Int,
        from storage: any DriveReadable
    ) async throws -> CGImage? {
        switch kind {
        case .raster:
            let data = try await DriveFiles.read(version, from: storage, maximum: maxBytes)
            try Task.checkCancellation()
            return try await Task.detached(priority: .utility) {
                try Task.checkCancellation()
                return decodeRasterThumbnail(from: data, maxPixelSize: maxPixelSize)
            }.value
        case .pdf:
            let data = try await DriveFiles.read(version, from: storage, maximum: maxBytes)
            try Task.checkCancellation()
            return try await Task.detached(priority: .utility) {
                try Task.checkCancellation()
                return renderPDFThumbnail(from: data, maxPixelSize: maxPixelSize)
            }.value
        case .video:
            return try await withPrivateScratchFile(
                version: version,
                fileExtension: fileExtension,
                maxBytes: maxBytes,
                from: storage
            ) { fileURL in
                if let frame = try await renderVideoFrameThumbnail(from: fileURL, maxPixelSize: maxPixelSize) {
                    return frame
                }
                return try await renderQuickLookThumbnail(from: fileURL, maxPixelSize: maxPixelSize)
            }
        case .richDocument:
            return try await withPrivateScratchFile(
                version: version,
                fileExtension: fileExtension,
                maxBytes: maxBytes,
                from: storage
            ) { fileURL in
                try await renderQuickLookThumbnail(from: fileURL, maxPixelSize: maxPixelSize)
            }
        }
    }

    nonisolated static func decodeRasterThumbnail(from data: Data, maxPixelSize: Int = defaultMaximumSide) -> CGImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options) else { return nil }
        let parameters = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true
        ] as [CFString: Any] as CFDictionary
        guard let preview = CGImageSourceCreateThumbnailAtIndex(source, 0, parameters),
              max(preview.width, preview.height) <= maxPixelSize else { return nil }
        return preview
    }

    nonisolated static func renderPDFThumbnail(from data: Data, maxPixelSize: Int = defaultMaximumSide) -> CGImage? {
        guard let provider = CGDataProvider(data: data as CFData),
              let document = CGPDFDocument(provider),
              document.numberOfPages >= 1,
              let page = document.page(at: 1) else { return nil }
        var box = page.getBoxRect(.cropBox)
        if box.isEmpty || box.isNull {
            box = page.getBoxRect(.mediaBox)
        }
        guard box.width > 0, box.height > 0 else { return nil }

        let rotation = ((page.rotationAngle % 360) + 360) % 360
        let rotated = rotation == 90 || rotation == 270
        let sourceWidth = rotated ? box.height : box.width
        let sourceHeight = rotated ? box.width : box.height
        let scale = min(CGFloat(maxPixelSize) / sourceWidth, CGFloat(maxPixelSize) / sourceHeight)
        let targetWidth = max(1, min(maxPixelSize, Int((sourceWidth * scale).rounded())))
        let targetHeight = max(1, min(maxPixelSize, Int((sourceHeight * scale).rounded())))

        guard let context = CGContext(
            data: nil,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        let targetRect = CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight)
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(targetRect)
        context.interpolationQuality = .high
        let transform = page.getDrawingTransform(.cropBox, rect: targetRect, rotate: 0, preserveAspectRatio: true)
        context.concatenate(transform)
        context.drawPDFPage(page)
        return context.makeImage()
    }

    private nonisolated static func renderVideoFrameThumbnail(from fileURL: URL, maxPixelSize: Int) async throws -> CGImage? {
        let asset = AVURLAsset(url: fileURL)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
        let candidateTimes = [CMTime(seconds: 0.5, preferredTimescale: 600), .zero]
        for time in candidateTimes {
            try Task.checkCancellation()
            if let (image, _) = try? await generator.image(at: time) {
                return image
            }
        }
        return nil
    }

    private nonisolated static func renderQuickLookThumbnail(from fileURL: URL, maxPixelSize: Int) async throws -> CGImage? {
        try Task.checkCancellation()
        let request = QLThumbnailGenerator.Request(
            fileAt: fileURL,
            size: CGSize(width: maxPixelSize, height: maxPixelSize),
            scale: 1,
            representationTypes: .thumbnail
        )
        let representation = try await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
        return representation.cgImage
    }

    /// Writes a local/offline version into an isolated `0o700` temporary directory for
    /// AppKit/AVFoundation/QuickLookThumbnailing renderers and deletes it immediately after use.
    private nonisolated static func withPrivateScratchFile<T>(
        version: DriveVersion,
        fileExtension: String,
        maxBytes: Int,
        from storage: any DriveReadable,
        operation: (URL) async throws -> T
    ) async throws -> T {
        try version.validate()
        guard version.size <= Int64(maxBytes) else { throw DriveError.tooLarge }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ATD-thumb-\(UUID().uuidString)", isDirectory: true)
        try DiskDriveStorage.makePrivateDirectory(directory)
        defer { try? FileManager.default.removeItem(at: directory) }

        let safeExtension = fileExtension.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        let fileName = safeExtension.isEmpty ? "item" : "item.\(safeExtension)"
        let fileURL = directory.appendingPathComponent(fileName, isDirectory: false)
        let fd = open(fileURL.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw DriveError.cannotWrite }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let parts = try await storage.parts(of: version)
        do {
            try await DriveBlockRunner.forEachOrdered(
                parts,
                operation: { _, block in
                    try await storage.verified(block)
                },
                consume: { _, data in
                    try handle.write(contentsOf: data)
                }
            )
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        try Task.checkCancellation()
        return try await operation(fileURL)
    }
}

struct DriveThumbnail: View {
    let model: DriveBrowser
    let item: DriveItem
    let size: CGFloat
    @State private var rendered: CGImage?
    @State private var renderedVersionID: UUID?

    private struct RequestID: Hashable {
        let itemID: UUID
        let version: DriveVersion?
        let local: Bool
    }

    var body: some View {
        let isLocal = model.hasLocalContent
        let version = DriveThumbnails.supports(item, local: isLocal) ? item.current : nil
        Group {
            if let rendered, let version, renderedVersionID == version.id {
                Image(decorative: rendered, scale: 2)
                    .resizable().scaledToFit()
                    .frame(maxWidth: size * 1.65, maxHeight: size * 1.24)
                    .accessibilityLabel(item.typeLabel)
            } else { DriveIcon(item: item, size: size) }
        }
        .task(id: RequestID(itemID: item.id, version: version, local: isLocal)) {
            guard let version else {
                rendered = nil
                renderedVersionID = nil
                return
            }
            if let cached = await model.thumbnails.cachedImage(for: version.id) {
                guard !Task.isCancelled, item.current?.id == version.id else { return }
                rendered = cached
                renderedVersionID = version.id
                return
            }
            rendered = nil
            renderedVersionID = nil
            let thumbnail = try? await model.thumbnails.image(item, from: model.storage, local: isLocal)
            guard !Task.isCancelled, item.current?.id == version.id else { return }
            rendered = thumbnail
            renderedVersionID = thumbnail == nil ? nil : version.id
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
