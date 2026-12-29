import AVFoundation
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import QuickLookThumbnailing
import SwiftUI

/// Bounded, cancellation-aware async slot limiter used to cap concurrent fetches
/// and CPU-intensive ImageIO decodes without blocking cache actors.
actor ThumbnailSlotLimiter {
    private let limit: Int
    private var active = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    /// Acquires a slot, returning `true` if acquired or `false` if cancelled while waiting.
    func acquire() async -> Bool {
        if Task.isCancelled { return false }
        if active < limit {
            active += 1
            return true
        }

        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                    return
                }
                if active < limit {
                    active += 1
                    continuation.resume(returning: true)
                    return
                }
                waiters.append((id: waiterID, continuation: continuation))
            }
        } onCancel: {
            Task {
                await self.cancelWaiter(id: waiterID)
            }
        }
    }

    /// Releases a held slot, handing it directly to the next queued waiter if present.
    func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume(returning: true)
            return
        }
        active = max(0, active - 1)
    }

    private func cancelWaiter(id: UUID) {
        if let index = waiters.firstIndex(where: { $0.id == id }) {
            let waiter = waiters.remove(at: index)
            waiter.continuation.resume(returning: false)
        }
    }
}

/// Bounded, memory-only thumbnails belong to a single Drive window. Scrolling
/// through a remote directory never fetches the file payloads automatically.
actor DriveThumbnails {
    typealias ThumbnailDecoder = @Sendable (Data, Int) -> CGImage?

    enum FormatKind: Equatable, Sendable {
        case image
        case pdf
        case video
        case quickLook
    }

    private static let maximumBytes = 16 * 1024 * 1024
    private static let maximumVideoBytes = 32 * 1024 * 1024
    private static let maximumSide = 320
    static let defaultMaxConcurrentDecodes = max(2, min(ProcessInfo.processInfo.activeProcessorCount, 4))
    private static let maxFailedCacheEntries = 512

    private static let imageFormats: Set<String> = [
        "avif", "bmp", "gif", "heic", "heif", "icns", "ico",
        "jp2", "jpeg", "jpg", "png", "tif", "tiff", "webp"
    ]
    private static let pdfFormats: Set<String> = ["pdf"]
    private static let videoFormats: Set<String> = ["m4v", "mov", "mp4"]
    private static let quickLookFormats: Set<String> = [
        "docx", "key", "numbers", "pages", "pptx", "rtf", "usdz", "xlsx"
    ]

    private struct InFlightEntry {
        let id: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<CGImage?, Error>] = [:]
    }

    private let cache = NSCache<NSString, CGImage>()
    private let decodeLimiter: ThumbnailSlotLimiter
    private let decode: ThumbnailDecoder
    private var inFlight: [UUID: InFlightEntry] = [:]
    private var failedVersions: Set<UUID> = []
    private var generation: UInt64 = 0

    init(
        maxConcurrentDecodes: Int = DriveThumbnails.defaultMaxConcurrentDecodes,
        decoder: @escaping ThumbnailDecoder = DriveThumbnails.decodeThumbnail(from:maxPixelSize:)
    ) {
        self.decodeLimiter = ThumbnailSlotLimiter(limit: maxConcurrentDecodes)
        self.decode = decoder
        cache.totalCostLimit = 24 * 1024 * 1024
        cache.countLimit = 160
    }

    func clear() {
        generation &+= 1
        cache.removeAllObjects()
        failedVersions.removeAll(keepingCapacity: false)
        let entries = Array(inFlight.values)
        inFlight.removeAll(keepingCapacity: false)
        for entry in entries {
            entry.task.cancel()
            for continuation in entry.waiters.values {
                continuation.resume(throwing: CancellationError())
            }
        }
    }

    func hasCachedImage(for item: DriveItem) -> Bool {
        guard let version = item.current else { return false }
        return cache.object(forKey: version.id.uuidString as NSString) != nil
    }

    static func formatKind(for fileExtension: String) -> FormatKind? {
        let normalized = fileExtension.lowercased()
        if imageFormats.contains(normalized) { return .image }
        if pdfFormats.contains(normalized) { return .pdf }
        if videoFormats.contains(normalized) { return .video }
        if quickLookFormats.contains(normalized) { return .quickLook }
        return nil
    }

    static func maximumBytes(for kind: FormatKind) -> Int {
        switch kind {
        case .video: maximumVideoBytes
        case .image, .pdf, .quickLook: maximumBytes
        }
    }

    static func supports(_ item: DriveItem) -> Bool {
        guard let version = item.current else { return false }
        return supports(version: version, fileExtension: item.fileExtension)
    }

    static func supports(version: DriveVersion, fileExtension: String) -> Bool {
        guard let kind = formatKind(for: fileExtension) else { return false }
        return (1...Int64(maximumBytes(for: kind))).contains(version.size)
    }

    func image(_ item: DriveItem, from storage: any DriveStorage) async throws -> CGImage? {
        guard let version = item.current else { return nil }
        return try await image(version: version, fileExtension: item.fileExtension, from: storage)
    }

    func image(version: DriveVersion, fileExtension: String, from storage: any DriveReadable) async throws -> CGImage? {
        guard let kind = Self.formatKind(for: fileExtension),
              (1...Int64(Self.maximumBytes(for: kind))).contains(version.size) else { return nil }
        try Task.checkCancellation()

        let key = version.id.uuidString as NSString
        if let hit = cache.object(forKey: key) { return hit }
        if failedVersions.contains(version.id) { return nil }

        let versionID = version.id
        let normalizedExtension = fileExtension.lowercased()
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CGImage?, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if let hit = cache.object(forKey: key) {
                    continuation.resume(returning: hit)
                    return
                }
                if failedVersions.contains(versionID) {
                    continuation.resume(returning: nil)
                    return
                }
                if inFlight[versionID] == nil {
                    inFlight[versionID] = startInFlight(
                        version: version,
                        kind: kind,
                        fileExtension: normalizedExtension,
                        from: storage
                    )
                }
                inFlight[versionID]?.waiters[waiterID] = continuation
            }
        } onCancel: {
            Task {
                await self.cancelWaiter(versionID: versionID, waiterID: waiterID)
            }
        }
    }

    // MARK: - Concurrency & Deduplication Internals

    private func startInFlight(
        version: DriveVersion,
        kind: FormatKind,
        fileExtension: String,
        from storage: any DriveReadable
    ) -> InFlightEntry {
        let versionID = version.id
        let entryID = UUID()
        let startGeneration = generation
        let decodeLimiter = self.decodeLimiter
        let decode = self.decode
        let limit = Self.maximumBytes(for: kind)

        let workTask = Task.detached(priority: .userInitiated) { [weak self] in
            let result: Result<CGImage?, Error>
            do {
                let data = try await DriveFiles.read(version, from: storage, maximum: limit)
                try Task.checkCancellation()
                guard await decodeLimiter.acquire() else {
                    throw CancellationError()
                }
                let preview: CGImage?
                do {
                    try Task.checkCancellation()
                    preview = try await Self.renderThumbnail(
                        data: data,
                        kind: kind,
                        fileExtension: fileExtension,
                        imageDecoder: decode
                    )
                } catch {
                    await decodeLimiter.release()
                    throw error
                }
                await decodeLimiter.release()
                try Task.checkCancellation()
                result = .success(preview)
            } catch {
                result = .failure(error)
            }

            await self?.completeInFlight(
                versionID: versionID,
                entryID: entryID,
                generation: startGeneration,
                result: result
            )
        }

        return InFlightEntry(id: entryID, task: workTask)
    }

    private func recordFailure(for versionID: UUID) {
        if failedVersions.count >= Self.maxFailedCacheEntries {
            failedVersions.removeAll(keepingCapacity: true)
        }
        failedVersions.insert(versionID)
    }

    private func cancelWaiter(versionID: UUID, waiterID: UUID) {
        guard var entry = inFlight[versionID],
              let continuation = entry.waiters.removeValue(forKey: waiterID) else {
            return
        }
        continuation.resume(throwing: CancellationError())
        if entry.waiters.isEmpty {
            inFlight.removeValue(forKey: versionID)
            entry.task.cancel()
        } else {
            inFlight[versionID] = entry
        }
    }

    private func completeInFlight(
        versionID: UUID,
        entryID: UUID,
        generation: UInt64,
        result: Result<CGImage?, Error>
    ) {
        guard let entry = inFlight[versionID], entry.id == entryID else {
            return
        }
        inFlight.removeValue(forKey: versionID)
        if generation == self.generation, case .success(let image) = result {
            if let image {
                let cost = max(1, image.bytesPerRow * image.height)
                cache.setObject(image, forKey: versionID.uuidString as NSString, cost: cost)
            } else {
                recordFailure(for: versionID)
            }
        }
        for continuation in entry.waiters.values {
            continuation.resume(with: result)
        }
    }

    // MARK: - Off-Main-Thread Multi-Format Renderers

    nonisolated private static func renderThumbnail(
        data: Data,
        kind: FormatKind,
        fileExtension: String,
        imageDecoder: ThumbnailDecoder
    ) async throws -> CGImage? {
        try Task.checkCancellation()
        switch kind {
        case .image:
            return imageDecoder(data, maximumSide)
        case .pdf:
            return renderPDFThumbnail(data: data)
        case .video:
            return try await renderVideoThumbnail(data: data, fileExtension: fileExtension)
        case .quickLook:
            return try await renderQuickLookThumbnail(data: data, fileExtension: fileExtension)
        }
    }

    nonisolated static func renderImageThumbnail(data: Data, maxPixelSize: Int = maximumSide) -> CGImage? {
        decodeThumbnail(from: data, maxPixelSize: maxPixelSize)
    }

    nonisolated static func decodeThumbnail(from data: Data, maxPixelSize: Int = maximumSide) -> CGImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options) else { return nil }
        let parameters = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ] as [CFString: Any] as CFDictionary
        guard let preview = CGImageSourceCreateThumbnailAtIndex(source, 0, parameters),
              max(preview.width, preview.height) <= maxPixelSize else { return nil }
        return preview
    }

    nonisolated static func renderPDFThumbnail(data: Data, maxPixelSize: Int = maximumSide) -> CGImage? {
        guard let provider = CGDataProvider(data: data as CFData),
              let document = CGPDFDocument(provider),
              !document.isEncrypted || document.isUnlocked,
              let page = document.page(at: 1) else { return nil }

        let cropBox = page.getBoxRect(.cropBox)
        guard cropBox.width > 0, cropBox.height > 0 else { return nil }

        let rotation = abs(page.rotationAngle) % 180
        let orientedSize = rotation == 90
            ? CGSize(width: cropBox.height, height: cropBox.width)
            : cropBox.size

        let scale = min(CGFloat(maxPixelSize) / orientedSize.width, CGFloat(maxPixelSize) / orientedSize.height)
        let targetWidth = max(1, min(maxPixelSize, Int((orientedSize.width * scale).rounded())))
        let targetHeight = max(1, min(maxPixelSize, Int((orientedSize.height * scale).rounded())))

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        let bounds = CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight)
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(bounds)
        context.interpolationQuality = .high
        context.saveGState()
        let transform = page.getDrawingTransform(.cropBox, rect: bounds, rotate: 0, preserveAspectRatio: true)
        context.concatenate(transform)
        context.drawPDFPage(page)
        context.restoreGState()

        return context.makeImage()
    }

    nonisolated private static func renderVideoThumbnail(data: Data, fileExtension: String) async throws -> CGImage? {
        let tempDir = try makeEphemeralTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("frame.\(fileExtension)")
        try data.write(to: fileURL, options: .atomic)
        try Task.checkCancellation()

        let asset = AVURLAsset(url: fileURL)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maximumSide, height: maximumSide)
        generator.requestedTimeToleranceBefore = .positiveInfinity
        generator.requestedTimeToleranceAfter = .positiveInfinity

        let preferredTimes = [CMTime(seconds: 0.25, preferredTimescale: 600), .zero]
        for time in preferredTimes {
            try Task.checkCancellation()
            do {
                let result = try await generator.image(at: time)
                try Task.checkCancellation()
                return downscaleIfNeeded(result.image, maxPixelSize: maximumSide)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
            }
        }
        try Task.checkCancellation()
        return nil
    }

    /// Lock-guarded coordinator bridging `QLThumbnailGenerator`'s completion callback
    /// to cooperative Swift Task cancellation and a hard timeout so stalled QuickLook
    /// requests can never pin thumbnail generation slots or ephemeral temp directories.
    private final class QuickLookRequestState: @unchecked Sendable {
        // SAFETY: All mutable state (`completed`, `cancelled`, `continuation`, `timeoutTask`)
        // is accessed strictly under `lock`. `QLThumbnailGenerator.shared.cancel(_:)` is
        // thread-safe per Apple's QuickLookThumbnailing documentation.
        private let lock = NSLock()
        private let request: QLThumbnailGenerator.Request
        private var completed = false
        private var cancelled = false
        private var continuation: CheckedContinuation<CGImage?, Error>?
        private var timeoutTask: Task<Void, Never>?

        init(request: QLThumbnailGenerator.Request) {
            self.request = request
        }

        func register(
            continuation: CheckedContinuation<CGImage?, Error>,
            timeoutTask: Task<Void, Never>
        ) -> Bool {
            let alreadyCancelled: Bool
            lock.lock()
            if cancelled || completed {
                alreadyCancelled = true
                completed = true
            } else {
                alreadyCancelled = false
                self.continuation = continuation
                self.timeoutTask = timeoutTask
            }
            lock.unlock()

            if alreadyCancelled {
                timeoutTask.cancel()
                QLThumbnailGenerator.shared.cancel(request)
                continuation.resume(throwing: CancellationError())
                return false
            }
            return true
        }

        func complete(with result: Result<CGImage?, Error>) {
            let pending: CheckedContinuation<CGImage?, Error>?
            let timer: Task<Void, Never>?
            lock.lock()
            if completed {
                pending = nil
                timer = nil
            } else {
                completed = true
                pending = continuation
                continuation = nil
                timer = timeoutTask
                timeoutTask = nil
            }
            lock.unlock()

            timer?.cancel()
            if let pending {
                pending.resume(with: result)
            }
        }

        func cancel(throwing error: Error?) {
            let pending: CheckedContinuation<CGImage?, Error>?
            let timer: Task<Void, Never>?
            lock.lock()
            cancelled = true
            if completed {
                pending = nil
                timer = nil
            } else {
                completed = true
                pending = continuation
                continuation = nil
                timer = timeoutTask
                timeoutTask = nil
            }
            lock.unlock()

            timer?.cancel()
            QLThumbnailGenerator.shared.cancel(request)
            if let pending {
                if let error {
                    pending.resume(throwing: error)
                } else {
                    pending.resume(returning: nil)
                }
            }
        }
    }

    nonisolated private static func renderQuickLookThumbnail(data: Data, fileExtension: String) async throws -> CGImage? {
        let tempDir = try makeEphemeralTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("thumb.\(fileExtension)")
        try data.write(to: fileURL, options: .atomic)
        try Task.checkCancellation()

        let request = QLThumbnailGenerator.Request(
            fileAt: fileURL,
            size: CGSize(width: maximumSide, height: maximumSide),
            scale: 1.0,
            representationTypes: .thumbnail
        )
        let state = QuickLookRequestState(request: request)

        let rawImage: CGImage? = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let timeoutTask = Task.detached(priority: .utility) {
                    do {
                        try await Task.sleep(for: .seconds(5))
                    } catch {
                        return
                    }
                    state.cancel(throwing: nil)
                }
                guard state.register(continuation: continuation, timeoutTask: timeoutTask) else { return }
                QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { representation, error in
                    if let cgImage = representation?.cgImage {
                        state.complete(with: .success(cgImage))
                    } else if let error {
                        state.complete(with: .failure(error))
                    } else {
                        state.complete(with: .success(nil))
                    }
                }
            }
        } onCancel: {
            state.cancel(throwing: CancellationError())
        }

        try Task.checkCancellation()
        guard let rawImage else { return nil }
        return downscaleIfNeeded(rawImage, maxPixelSize: maximumSide)
    }

    nonisolated private static func makeEphemeralTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ATD-thumb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return dir
    }

    nonisolated private static func downscaleIfNeeded(_ image: CGImage, maxPixelSize: Int) -> CGImage? {
        let longest = max(image.width, image.height)
        guard longest > maxPixelSize else { return image }
        let ratio = CGFloat(maxPixelSize) / CGFloat(longest)
        let width = max(1, Int((CGFloat(image.width) * ratio).rounded()))
        let height = max(1, Int((CGFloat(image.height) * ratio).rounded()))
        let colorSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}

struct DriveThumbnail: View {
    let model: DriveBrowser
    let item: DriveItem
    let size: CGFloat
    @State private var rendered: CGImage?
    @State private var renderedVersionID: UUID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let available = model.account == nil || model.offlineStatus != nil
        let version = available && DriveThumbnails.supports(item) ? item.current : nil
        let isMatchingThumbnail = rendered != nil && version != nil && renderedVersionID == version?.id
        let cornerRadius = max(4, min(DriveTheme.Radius.control, size * 0.08))

        Group {
            if let rendered, isMatchingThumbnail {
                Image(decorative: rendered, scale: 2)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius)
                            .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
                    )
                    .frame(maxWidth: size * 1.65, maxHeight: size * 1.24)
                    .accessibilityLabel(item.typeLabel)
                    .transition(reduceMotion ? .identity : .opacity)
            } else {
                DriveIcon(item: item, size: size)
            }
        }
        .animation(DriveTheme.Motion.quick(reduceMotion: reduceMotion), value: renderedVersionID)
        .task(id: version) {
            guard let version else {
                rendered = nil
                renderedVersionID = nil
                return
            }
            if renderedVersionID != version.id {
                rendered = nil
                renderedVersionID = nil
            }
            let thumbnail = try? await model.thumbnails.image(item, from: model.storage)
            guard !Task.isCancelled else { return }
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
