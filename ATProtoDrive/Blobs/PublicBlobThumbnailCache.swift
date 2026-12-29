import AppKit
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// Bounded, memory-only lazy thumbnail cache for public AT Protocol image blobs.
///
/// Security & performance invariants:
/// - Strictly limited to `.publicRepository` scopes (never falls back across Space boundaries).
/// - Strictly blocks active/download-only formats (`BlobPayloadService.isActiveDownloadOnlyFormat`)
///   on both declared record metadata and the verified HTTP `Content-Type` header.
/// - Verifies CIDv1 SHA-256 digests before decoding any image bytes.
/// - Caps both in-memory cache size and concurrent PDS fetches so contact sheets scroll at 60fps.
public actor PublicBlobThumbnailCache {
    public static let defaultMaximumBytes = 16 * 1024 * 1024
    public static let defaultMaximumSide = 320
    public static let defaultMaxConcurrentFetches = 4

    private let cache = NSCache<NSString, CGImage>()
    private let maximumBytes: Int
    private let maximumSide: Int
    private let maxConcurrentFetches: Int

    private struct FetchWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Bool, Never>
    }

    private var activeFetches = 0
    private var waiters: [FetchWaiter] = []
    private var inFlight: [BlobLocator: Task<CGImage?, Never>] = [:]
    private var inFlightWaiters: [BlobLocator: Set<UUID>] = [:]

    public init(
        maximumBytes: Int = PublicBlobThumbnailCache.defaultMaximumBytes,
        maximumSide: Int = PublicBlobThumbnailCache.defaultMaximumSide,
        maxConcurrentFetches: Int = PublicBlobThumbnailCache.defaultMaxConcurrentFetches,
        totalCostLimit: Int = 24 * 1024 * 1024,
        countLimit: Int = 160
    ) {
        self.maximumBytes = max(1, maximumBytes)
        self.maximumSide = max(32, maximumSide)
        self.maxConcurrentFetches = max(1, maxConcurrentFetches)
        cache.totalCostLimit = totalCostLimit
        cache.countLimit = countLimit
    }

    public func clear() {
        cache.removeAllObjects()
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

        let cacheKey = blob.locator.stableID
        if let hit = cache.object(forKey: cacheKey as NSString) {
            return hit
        }

        let locator = blob.locator
        let task: Task<CGImage?, Never>
        if let existing = inFlight[locator] {
            task = existing
        } else {
            let maxBytes = maximumBytes
            let maxSide = maximumSide
            let created = Task<CGImage?, Never> {
                guard await self.acquireFetchSlot() else { return nil }
                defer { self.releaseFetchSlot() }

                guard !Task.isCancelled else { return nil }
                guard let verified = try? await payloadService.fetchVerifiedBlob(locator, maxBytes: maxBytes) else {
                    return nil
                }
                guard !Task.isCancelled else { return nil }

                if let verifiedMIME = verified.contentType {
                    guard !BlobPayloadService.isActiveDownloadOnlyFormat(mimeType: verifiedMIME),
                          BlobPayloadService.isInlinePreviewableImage(mimeType: verifiedMIME) else {
                        return nil
                    }
                }

                // Decode off-actor so ImageIO work never blocks cached thumbnail lookups.
                let data = verified.data
                let decoded = await Task.detached(priority: .utility) {
                    Self.decodeThumbnail(from: data, maxPixelSize: maxSide)
                }.value
                guard let decoded, !Task.isCancelled else {
                    return nil
                }

                self.storeThumbnail(decoded, forKey: cacheKey)
                return decoded
            }
            inFlight[locator] = created
            task = created
        }

        let waiterID = UUID()
        inFlightWaiters[locator, default: []].insert(waiterID)
        defer {
            removeInFlightWaiter(waiterID, for: locator, task: task, cancelIfEmpty: false)
        }

        let image = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task {
                await self.removeInFlightWaiter(waiterID, for: locator, task: task, cancelIfEmpty: true)
            }
        }
        return Task.isCancelled ? nil : image
    }

    private func removeInFlightWaiter(
        _ waiterID: UUID,
        for locator: BlobLocator,
        task: Task<CGImage?, Never>,
        cancelIfEmpty: Bool
    ) {
        guard var active = inFlightWaiters[locator] else { return }
        active.remove(waiterID)
        if active.isEmpty {
            inFlightWaiters.removeValue(forKey: locator)
            if inFlight[locator] == task {
                inFlight.removeValue(forKey: locator)
                if cancelIfEmpty {
                    task.cancel()
                }
            }
        } else {
            inFlightWaiters[locator] = active
        }
    }

    private func storeThumbnail(_ image: CGImage, forKey key: String) {
        cache.setObject(image, forKey: key as NSString, cost: image.bytesPerRow * image.height)
    }

    private func acquireFetchSlot() async -> Bool {
        if Task.isCancelled { return false }
        if activeFetches < maxConcurrentFetches {
            activeFetches += 1
            return true
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else if activeFetches < maxConcurrentFetches {
                    activeFetches += 1
                    continuation.resume(returning: true)
                } else {
                    waiters.append(FetchWaiter(id: waiterID, continuation: continuation))
                }
            }
        } onCancel: {
            Task {
                await self.cancelWaiter(id: waiterID)
            }
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(returning: false)
    }

    private func releaseFetchSlot() {
        activeFetches = max(0, activeFetches - 1)
        while !waiters.isEmpty && activeFetches < maxConcurrentFetches {
            let next = waiters.removeFirst()
            activeFetches += 1
            next.continuation.resume(returning: true)
        }
    }

    public static func decodeThumbnail(from data: Data, maxPixelSize: Int = defaultMaximumSide) -> CGImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options) else { return nil }
        let parameters = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true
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
