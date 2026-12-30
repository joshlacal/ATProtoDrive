import AppKit
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// Bounded, cancellation-aware async slot limiter used to cap concurrent PDS fetches
/// and CPU-intensive ImageIO decodes without blocking cache actors.
private actor PublicBlobThumbnailSlotLimiter {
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

/// Bounded, memory-only lazy thumbnail cache for public AT Protocol image blobs.
///
/// Security & performance invariants:
/// - Strictly limited to `.publicRepository` scopes (never falls back across Space boundaries).
/// - Strictly blocks active/download-only formats (`BlobPayloadService.isActiveDownloadOnlyFormat`)
///   on both declared record metadata and the verified HTTP `Content-Type` header.
/// - Verifies CIDv1 SHA-256 digests before decoding any image bytes.
/// - Caps both in-memory cache size and concurrent PDS fetches/decodes so contact sheets scroll at 60fps.
public actor PublicBlobThumbnailCache {
    public static let defaultMaximumBytes = 16 * 1024 * 1024
    public static let defaultMaximumSide = 320
    public static let defaultMaxConcurrentFetches = 4
    static let defaultMaxConcurrentDecodes = max(2, min(ProcessInfo.processInfo.activeProcessorCount, 4))

    typealias ThumbnailDecoder = @Sendable (Data, Int) -> CGImage?

    private struct InFlightEntry {
        let id: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<CGImage?, Never>] = [:]
    }

    private let cache = NSCache<NSString, CGImage>()
    private let maximumBytes: Int
    private let maximumSide: Int
    private let fetchLimiter: PublicBlobThumbnailSlotLimiter
    private let decodeLimiter: PublicBlobThumbnailSlotLimiter
    private let decode: ThumbnailDecoder

    private var inFlight: [BlobLocator: InFlightEntry] = [:]
    private var generation: UInt64 = 0

    public init(
        maximumBytes: Int = PublicBlobThumbnailCache.defaultMaximumBytes,
        maximumSide: Int = PublicBlobThumbnailCache.defaultMaximumSide,
        maxConcurrentFetches: Int = PublicBlobThumbnailCache.defaultMaxConcurrentFetches,
        totalCostLimit: Int = 24 * 1024 * 1024,
        countLimit: Int = 160
    ) {
        self.maximumBytes = max(1, maximumBytes)
        self.maximumSide = max(32, maximumSide)
        self.fetchLimiter = PublicBlobThumbnailSlotLimiter(limit: maxConcurrentFetches)
        self.decodeLimiter = PublicBlobThumbnailSlotLimiter(limit: Self.defaultMaxConcurrentDecodes)
        self.decode = Self.decodeThumbnail(from:maxPixelSize:)
        cache.totalCostLimit = totalCostLimit
        cache.countLimit = countLimit
    }

    init(
        maximumBytes: Int = PublicBlobThumbnailCache.defaultMaximumBytes,
        maximumSide: Int = PublicBlobThumbnailCache.defaultMaximumSide,
        maxConcurrentFetches: Int = PublicBlobThumbnailCache.defaultMaxConcurrentFetches,
        maxConcurrentDecodes: Int = PublicBlobThumbnailCache.defaultMaxConcurrentDecodes,
        totalCostLimit: Int = 24 * 1024 * 1024,
        countLimit: Int = 160,
        decoder: @escaping ThumbnailDecoder
    ) {
        self.maximumBytes = max(1, maximumBytes)
        self.maximumSide = max(32, maximumSide)
        self.fetchLimiter = PublicBlobThumbnailSlotLimiter(limit: maxConcurrentFetches)
        self.decodeLimiter = PublicBlobThumbnailSlotLimiter(limit: maxConcurrentDecodes)
        self.decode = decoder
        cache.totalCostLimit = totalCostLimit
        cache.countLimit = countLimit
    }

    public func clear() {
        generation &+= 1
        cache.removeAllObjects()
        let entries = Array(inFlight.values)
        inFlight.removeAll()
        for entry in entries {
            entry.task.cancel()
            for continuation in entry.waiters.values {
                continuation.resume(returning: nil)
            }
        }
    }

    public func cachedThumbnail(for locator: BlobLocator) -> CGImage? {
        cache.object(forKey: locator.stableID as NSString)
    }

    public static func supportsThumbnail(
        for blob: BlobDescriptor,
        maximumBytes: Int = PublicBlobThumbnailCache.defaultMaximumBytes
    ) -> Bool {
        guard case .publicRepository = blob.locator.scope else { return false }
        guard !BlobPayloadService.isActiveDownloadOnlyFormat(mimeType: blob.mimeType),
              BlobPayloadService.isInlinePreviewableImage(mimeType: blob.mimeType) else {
            return false
        }
        if let declaredSize = blob.declaredSize, !(1 ... maximumBytes).contains(declaredSize) {
            return false
        }
        return true
    }

    public func thumbnail(
        for blob: BlobDescriptor,
        using payloadService: BlobPayloadService
    ) async -> CGImage? {
        guard Self.supportsThumbnail(for: blob, maximumBytes: maximumBytes) else { return nil }
        guard !Task.isCancelled else { return nil }

        let locator = blob.locator
        let cacheKey = locator.stableID as NSString
        if let hit = cache.object(forKey: cacheKey) {
            return hit
        }

        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<CGImage?, Never>) in
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                    return
                }
                if let hit = cache.object(forKey: cacheKey) {
                    continuation.resume(returning: hit)
                    return
                }
                if inFlight[locator] == nil {
                    inFlight[locator] = startInFlight(for: blob, using: payloadService)
                }
                inFlight[locator]?.waiters[waiterID] = continuation
            }
        } onCancel: {
            Task {
                await self.cancelWaiter(locator: locator, waiterID: waiterID)
            }
        }
    }

    private func startInFlight(
        for blob: BlobDescriptor,
        using payloadService: BlobPayloadService
    ) -> InFlightEntry {
        let locator = blob.locator
        let cacheKey = locator.stableID
        let maxBytes = maximumBytes
        let maxSide = maximumSide
        let entryID = UUID()
        let startGeneration = generation
        let fetchLimiter = self.fetchLimiter
        let decodeLimiter = self.decodeLimiter
        let decode = self.decode

        let workTask = Task.detached(priority: .userInitiated) { [weak self] in
            let image = await Self.fetchAndDecodeThumbnail(
                locator: locator,
                maxBytes: maxBytes,
                maxSide: maxSide,
                payloadService: payloadService,
                fetchLimiter: fetchLimiter,
                decodeLimiter: decodeLimiter,
                decode: decode
            )

            await self?.completeInFlight(
                locator: locator,
                cacheKey: cacheKey,
                entryID: entryID,
                generation: startGeneration,
                image: image
            )
        }

        return InFlightEntry(id: entryID, task: workTask)
    }

    nonisolated private static func fetchAndDecodeThumbnail(
        locator: BlobLocator,
        maxBytes: Int,
        maxSide: Int,
        payloadService: BlobPayloadService,
        fetchLimiter: PublicBlobThumbnailSlotLimiter,
        decodeLimiter: PublicBlobThumbnailSlotLimiter,
        decode: ThumbnailDecoder
    ) async -> CGImage? {
        guard await fetchLimiter.acquire() else { return nil }
        let verified: VerifiedBlobPayload?
        if Task.isCancelled {
            await fetchLimiter.release()
            return nil
        }
        verified = try? await payloadService.fetchVerifiedBlob(locator, maxBytes: maxBytes)
        await fetchLimiter.release()

        guard !Task.isCancelled, let verified else { return nil }

        if let verifiedMIME = verified.contentType {
            guard !BlobPayloadService.isActiveDownloadOnlyFormat(mimeType: verifiedMIME),
                  BlobPayloadService.isInlinePreviewableImage(mimeType: verifiedMIME) else {
                return nil
            }
        }

        guard await decodeLimiter.acquire() else { return nil }
        let decoded: CGImage?
        if Task.isCancelled {
            await decodeLimiter.release()
            return nil
        }
        decoded = decode(verified.data, maxSide)
        await decodeLimiter.release()

        guard !Task.isCancelled else { return nil }
        return decoded
    }

    private func cancelWaiter(locator: BlobLocator, waiterID: UUID) {
        guard var entry = inFlight[locator],
              let continuation = entry.waiters.removeValue(forKey: waiterID) else {
            return
        }
        continuation.resume(returning: nil)
        if entry.waiters.isEmpty {
            inFlight.removeValue(forKey: locator)
            entry.task.cancel()
        } else {
            inFlight[locator] = entry
        }
    }

    private func completeInFlight(
        locator: BlobLocator,
        cacheKey: String,
        entryID: UUID,
        generation: UInt64,
        image: CGImage?
    ) {
        guard let entry = inFlight[locator], entry.id == entryID else {
            return
        }
        inFlight.removeValue(forKey: locator)
        if generation == self.generation, let image {
            storeThumbnail(image, forKey: cacheKey)
        }
        for continuation in entry.waiters.values {
            continuation.resume(returning: image)
        }
    }

    private func storeThumbnail(_ image: CGImage, forKey key: String) {
        cache.setObject(image, forKey: key as NSString, cost: image.bytesPerRow * image.height)
    }

    public static func decodeThumbnail(from data: Data, maxPixelSize: Int = defaultMaximumSide) -> CGImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options) else { return nil }
        let parameters = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ] as [CFString: Any] as CFDictionary
        guard let preview = CGImageSourceCreateThumbnailAtIndex(source, 0, parameters),
              max(preview.width, preview.height) <= maxPixelSize else {
            return nil
        }
        return preview
    }
}

/// Lazily loads and displays a verified thumbnail for supported public image blobs,
/// falling back to the blob's SF Symbol for non-image MIME types or while loading.
public struct PublicBlobThumbnailView: View {
    public let blob: BlobDescriptor
    public let payloadService: BlobPayloadService
    public var maxWidth: CGFloat? = nil
    public var maxHeight: CGFloat = 80
    public var symbolFont: Font = .system(size: 28, weight: .regular)

    @Environment(\.publicBlobThumbnailCache) private var cache
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var rendered: CGImage?
    @State private var isLoading = false

    public init(
        blob: BlobDescriptor,
        payloadService: BlobPayloadService,
        maxWidth: CGFloat? = nil,
        maxHeight: CGFloat = 80,
        symbolFont: Font = .system(size: 28, weight: .regular)
    ) {
        self.blob = blob
        self.payloadService = payloadService
        self.maxWidth = maxWidth
        self.maxHeight = maxHeight
        self.symbolFont = symbolFont
    }

    public var body: some View {
        let supports = PublicBlobThumbnailCache.supportsThumbnail(for: blob)
        ZStack {
            if let rendered, supports {
                Image(decorative: rendered, scale: 2)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: maxWidth ?? .infinity, maxHeight: maxHeight)
                    .clipShape(RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous))
                    .accessibilityLabel(blob.suggestedFilename)
                    .transition(.opacity)
            } else {
                Image(systemName: blob.fileSymbolName)
                    .font(symbolFont)
                    .foregroundStyle(.secondary.opacity(isLoading ? 0.45 : 1))
                    .frame(maxWidth: maxWidth ?? .infinity, maxHeight: maxHeight)
                    .accessibilityLabel(blob.displayMIMEType)
                if isLoading {
                    ProgressView()
                        .controlSize(.mini)
                        .accessibilityHidden(true)
                }
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: rendered != nil)
        .task(id: ThumbnailRequestID(locator: blob.locator, mimeType: blob.mimeType, declaredSize: blob.declaredSize)) {
            guard supports else {
                rendered = nil
                isLoading = false
                return
            }
            if let cached = await cache.cachedThumbnail(for: blob.locator) {
                rendered = cached
                isLoading = false
                return
            }
            rendered = nil
            isLoading = true
            let image = await cache.thumbnail(for: blob, using: payloadService)
            guard !Task.isCancelled else { return }
            isLoading = false
            rendered = image
        }
    }

    private struct ThumbnailRequestID: Hashable {
        let locator: BlobLocator
        let mimeType: String?
        let declaredSize: Int?
    }
}

/// Materializes a verified public blob to a temporary export file for Finder drag-out.
public enum PublicBlobDragExporter {
    public static var defaultExportRootDirectory: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ATProtoDrive", isDirectory: true)
            .appendingPathComponent("PublicBlobDragExports", isDirectory: true)
    }

    public static func exportVerifiedFile(
        for blob: BlobDescriptor,
        using payloadService: BlobPayloadService,
        rootDirectory: URL = defaultExportRootDirectory
    ) async throws -> URL {
        guard case .publicRepository = blob.locator.scope else {
            throw BlobPayloadError.unsupportedScope
        }
        let verified = try await payloadService.fetchVerifiedBlob(blob.locator)
        let filename = sanitizedExportFilename(for: blob, resolvedMIMEType: verified.contentType)
        let exportDir = rootDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: exportDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let targetURL = exportDir.appendingPathComponent(filename, isDirectory: false)
        try verified.data.write(to: targetURL, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: targetURL.path)
        return targetURL
    }

    public static func sanitizedExportFilename(
        for blob: BlobDescriptor,
        resolvedMIMEType: String? = nil
    ) -> String {
        let effectiveMIME = blob.mimeType ?? resolvedMIMEType
        let base = BlobPayloadService.sanitizedPathComponent(blob.locator.cid)
        if let ext = BlobPayloadService.fileExtension(forMIMEType: effectiveMIME), !ext.isEmpty {
            return "\(base).\(BlobPayloadService.sanitizedPathComponent(ext))"
        }
        return BlobPayloadService.sanitizedPathComponent(blob.suggestedFilename)
    }
}

/// SwiftUI `Transferable` payload enabling direct Finder drag-out of verified public blobs.
public struct PublicBlobDragItem: Transferable, Sendable {
    public let blob: BlobDescriptor
    public let payloadService: BlobPayloadService

    public init(blob: BlobDescriptor, payloadService: BlobPayloadService) {
        self.blob = blob
        self.payloadService = payloadService
    }

    public static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .data) { item in
            let fileURL = try await PublicBlobDragExporter.exportVerifiedFile(
                for: item.blob,
                using: item.payloadService
            )
            return SentTransferredFile(fileURL)
        }
    }
}
