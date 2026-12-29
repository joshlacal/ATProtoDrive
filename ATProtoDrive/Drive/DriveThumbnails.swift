import AVFoundation
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import PDFKit
import QuickLookThumbnailing
import SwiftUI

/// Bounded, memory-only thumbnails belong to a single Drive window.
/// Concurrency is capped and identical in-flight requests are deduplicated by content blocks.
/// Remote folders never fetch file payloads automatically unless the user explicitly enables
/// remote previews via `DriveBrowser.fetchRemoteThumbnails`.
actor DriveThumbnails {
    static let defaultMaxConcurrentFetches = 4
    static let cacheTotalCostLimit = 24 * 1024 * 1024
    static let cacheCountLimit = 160
    private static let maximumBytes = 16 * 1024 * 1024
    private static let maximumSide = 320
    private static let imageFormats: Set<String> = [
        "avif", "bmp", "gif", "heic", "heif", "jpeg", "jpg", "png", "tif", "tiff", "webp"
    ]
    private static let pdfFormats: Set<String> = ["pdf"]
    private static let videoFormats: Set<String> = ["m4v", "mov", "mp4", "mpeg", "mpg"]
    private static let officeFormats: Set<String> = [
        "doc", "docx", "key", "numbers", "pages", "ppt", "pptx", "xls", "xlsx"
    ]
    private static let formats: Set<String> = imageFormats
        .union(pdfFormats)
        .union(videoFormats)
        .union(officeFormats)

    private struct InFlightEntry {
        let id: UUID
        let task: Task<Void, Never>
        var subscribers: [UUID: CheckedContinuation<CGImage?, any Error>]
    }

    private let maxConcurrentFetches: Int
    private let cache = NSCache<NSString, CGImage>()
    private var activeFetches = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []
    private var inFlight: [String: InFlightEntry] = [:]

    init(maxConcurrentFetches: Int = DriveThumbnails.defaultMaxConcurrentFetches) {
        self.maxConcurrentFetches = max(1, maxConcurrentFetches)
        cache.totalCostLimit = Self.cacheTotalCostLimit
        cache.countLimit = Self.cacheCountLimit
    }

    var memoryCostLimit: Int { cache.totalCostLimit }
    var entryCountLimit: Int { cache.countLimit }

    func clear() {
        cache.removeAllObjects()
        let activeEntries = inFlight.values
        inFlight.removeAll()
        for entry in activeEntries {
            entry.task.cancel()
            for continuation in entry.subscribers.values {
                continuation.resume(throwing: CancellationError())
            }
        }
    }

    func hasCachedImage(for item: DriveItem) -> Bool {
        guard let version = item.current else { return false }
        let key = Self.cacheKey(for: version, fileExtension: item.fileExtension) as NSString
        return cache.object(forKey: key) != nil
    }

    static func cacheKey(for version: DriveVersion, fileExtension: String) -> String {
        let ext = fileExtension.lowercased()
        if let blocks = version.blocks, !blocks.isEmpty {
            return "\(ext):\(blocks.joined(separator: ","))"
        }
        return "\(ext):\(version.id.uuidString)"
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
        let ext = fileExtension.lowercased()
        guard Self.supports(version: version, fileExtension: ext) else { return nil }
        try Task.checkCancellation()
        let key = Self.cacheKey(for: version, fileExtension: ext)
        let nsKey = key as NSString
        if let hit = cache.object(forKey: nsKey) { return hit }

        let entryID: UUID
        if let existing = inFlight[key] {
            entryID = existing.id
        } else {
            let newID = UUID()
            let task = Task<Void, Never> { [weak self] in
                guard let self else { return }
                let result: Result<CGImage?, any Error>
                do {
                    try await self.acquireSlot()
                    do {
                        try Task.checkCancellation()
                        let data = try await DriveFiles.read(version, from: storage, maximum: Self.maximumBytes)
                        try Task.checkCancellation()
                        let preview = try await Self.renderThumbnail(data: data, fileExtension: ext, maxPixel: Self.maximumSide)
                        try Task.checkCancellation()
                        if let preview {
                            await self.storeInCache(preview, forKey: key)
                        }
                        await self.releaseSlot()
                        result = .success(preview)
                    } catch {
                        await self.releaseSlot()
                        result = .failure(error)
                    }
                } catch {
                    result = .failure(error)
                }
                await self.finishInFlight(key: key, entryID: newID, result: result)
            }
            inFlight[key] = InFlightEntry(id: newID, task: task, subscribers: [:])
            entryID = newID
        }

        let subscriberID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CGImage?, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    if let entry = inFlight[key], entry.id == entryID, entry.subscribers.isEmpty {
                        inFlight.removeValue(forKey: key)
                        entry.task.cancel()
                    }
                    return
                }
                if let hit = cache.object(forKey: nsKey) {
                    continuation.resume(returning: hit)
                    return
                }
                if var entry = inFlight[key], entry.id == entryID {
                    entry.subscribers[subscriberID] = continuation
                    inFlight[key] = entry
                } else {
                    continuation.resume(returning: cache.object(forKey: nsKey))
                }
            }
        } onCancel: {
            Task { await self.cancelSubscriber(key: key, entryID: entryID, subscriberID: subscriberID) }
        }
    }

    private func storeInCache(_ preview: CGImage, forKey key: String) {
        cache.setObject(preview, forKey: key as NSString, cost: preview.bytesPerRow * preview.height)
    }

    private func finishInFlight(key: String, entryID: UUID, result: Result<CGImage?, any Error>) {
        guard let entry = inFlight[key], entry.id == entryID else { return }
        inFlight.removeValue(forKey: key)
        for continuation in entry.subscribers.values {
            continuation.resume(with: result)
        }
    }

    private func cancelSubscriber(key: String, entryID: UUID, subscriberID: UUID) {
        guard var entry = inFlight[key], entry.id == entryID,
              let continuation = entry.subscribers.removeValue(forKey: subscriberID) else { return }
        continuation.resume(throwing: CancellationError())
        if entry.subscribers.isEmpty {
            inFlight.removeValue(forKey: key)
            entry.task.cancel()
        } else {
            inFlight[key] = entry
        }
    }

    private func acquireSlot() async throws {
        try Task.checkCancellation()
        if activeFetches < maxConcurrentFetches {
            activeFetches += 1
            return
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if activeFetches < maxConcurrentFetches {
                    activeFetches += 1
                    continuation.resume()
                    return
                }
                waiters.append((waiterID, continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(waiterID) }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func releaseSlot() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume()
            return
        }
        activeFetches = max(0, activeFetches - 1)
    }

    nonisolated private static func renderThumbnail(data: Data, fileExtension: String, maxPixel: Int) async throws -> CGImage? {
        try Task.checkCancellation()
        if imageFormats.contains(fileExtension) {
            return renderImageThumbnail(data: data, maxPixel: maxPixel)
        }
        if pdfFormats.contains(fileExtension) {
            return renderPDFThumbnail(data: data, maxPixel: maxPixel)
        }
        if videoFormats.contains(fileExtension) {
            return try await renderVideoThumbnail(data: data, fileExtension: fileExtension, maxPixel: maxPixel)
        }
        if officeFormats.contains(fileExtension) {
            return try await renderQuickLookThumbnail(data: data, fileExtension: fileExtension, maxPixel: maxPixel)
        }
        return nil
    }

    nonisolated private static func renderImageThumbnail(data: Data, maxPixel: Int) -> CGImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options) else { return nil }
        let parameters = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true
        ] as [CFString: Any] as CFDictionary
        guard let preview = CGImageSourceCreateThumbnailAtIndex(source, 0, parameters),
              max(preview.width, preview.height) <= maxPixel else { return nil }
        return preview
    }

    nonisolated private static func renderPDFThumbnail(data: Data, maxPixel: Int) -> CGImage? {
        guard let document = PDFDocument(data: data), !document.isLocked,
              let page = document.page(at: 0) else { return nil }
        let pageRect = page.bounds(for: .mediaBox)
        guard pageRect.width > 0, pageRect.height > 0 else { return nil }
        let scale = min(CGFloat(maxPixel) / pageRect.width, CGFloat(maxPixel) / pageRect.height)
        let width = max(1, Int((pageRect.width * scale).rounded()))
        let height = max(1, Int((pageRect.height * scale).rounded()))
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: CGFloat(width) / pageRect.width, y: CGFloat(height) / pageRect.height)
        context.translateBy(x: -pageRect.origin.x, y: -pageRect.origin.y)
        page.draw(with: .mediaBox, to: context)
        return context.makeImage()
    }

    nonisolated private static func withTemporaryFile<T>(
        data: Data,
        fileExtension: String,
        body: (URL) async throws -> T
    ) async throws -> T {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ATD-thumb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("source.\(fileExtension)")
        try data.write(to: fileURL, options: .atomic)
        return try await body(fileURL)
    }

    nonisolated private static func renderVideoThumbnail(data: Data, fileExtension: String, maxPixel: Int) async throws -> CGImage? {
        try await withTemporaryFile(data: data, fileExtension: fileExtension) { fileURL in
            try Task.checkCancellation()
            let asset = AVURLAsset(url: fileURL)
            let videoTracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
            guard !videoTracks.isEmpty else { return nil }
            try Task.checkCancellation()
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: maxPixel, height: maxPixel)
            let duration = (try? await asset.load(.duration)) ?? .zero
            let targetSeconds: Double = if duration.isNumeric && duration.seconds.isFinite && duration.seconds > 0 {
                min(1.0, duration.seconds * 0.1)
            } else {
                0
            }
            let targetTime = CMTime(seconds: targetSeconds, preferredTimescale: 600)
            do {
                let (image, _) = try await generator.image(at: targetTime)
                return image
            } catch {
                if Task.isCancelled || error is CancellationError { throw CancellationError() }
                guard targetSeconds > 0 else { return nil }
                do {
                    let (image, _) = try await generator.image(at: .zero)
                    return image
                } catch {
                    if Task.isCancelled || error is CancellationError { throw CancellationError() }
                    return nil
                }
            }
        }
    }

    nonisolated private static func renderQuickLookThumbnail(data: Data, fileExtension: String, maxPixel: Int) async throws -> CGImage? {
        try await withTemporaryFile(data: data, fileExtension: fileExtension) { fileURL in
            try Task.checkCancellation()
            let request = QLThumbnailGenerator.Request(
                fileAt: fileURL,
                size: CGSize(width: maxPixel, height: maxPixel),
                scale: 1.0,
                representationTypes: .thumbnail
            )
            do {
                let representation = try await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
                return representation.cgImage
            } catch {
                if Task.isCancelled || error is CancellationError { throw CancellationError() }
                return nil
            }
        }
    }
}

struct DriveThumbnail: View {
    let model: DriveBrowser
    let item: DriveItem
    let size: CGFloat
    @State private var rendered: CGImage?

    var body: some View {
        let available = model.allowsAutomaticThumbnails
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
            let thumbnail = try? await model.thumbnailImage(for: item)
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
