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

    private var activeFetches = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var inFlight: [BlobLocator: Task<CGImage?, Never>] = [:]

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

        if let existing = inFlight[blob.locator] {
            return await existing.value
        }

        let locator = blob.locator
        let maxBytes = maximumBytes
        let maxSide = maximumSide

        let task = Task<CGImage?, Never> {
            await self.acquireFetchSlot()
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

            guard let decoded = Self.decodeThumbnail(from: verified.data, maxPixelSize: maxSide) else {
                return nil
            }
            guard !Task.isCancelled else { return nil }

            self.storeThumbnail(decoded, forKey: cacheKey)
            return decoded
        }

        inFlight[locator] = task
        let result = await task.value
        inFlight[locator] = nil
        return result
    }

    private func storeThumbnail(_ image: CGImage, forKey key: String) {
        cache.setObject(image, forKey: key as NSString, cost: image.bytesPerRow * image.height)
    }

    private func acquireFetchSlot() async {
        if activeFetches < maxConcurrentFetches {
            activeFetches += 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
        activeFetches += 1
    }

    private func releaseFetchSlot() {
        activeFetches = max(0, activeFetches - 1)
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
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
    @State private var rendered: CGImage?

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
        Group {
            if let rendered, supports {
                Image(decorative: rendered, scale: 2)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: maxWidth ?? .infinity, maxHeight: maxHeight)
                    .clipShape(.rect(cornerRadius: 6))
                    .accessibilityLabel(blob.suggestedFilename)
            } else {
                Image(systemName: blob.fileSymbolName)
                    .font(symbolFont)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: maxWidth ?? .infinity, maxHeight: maxHeight)
                    .accessibilityLabel(blob.displayMIMEType)
            }
        }
        .task(id: ThumbnailRequestID(locator: blob.locator, mimeType: blob.mimeType, declaredSize: blob.declaredSize)) {
            guard supports else {
                rendered = nil
                return
            }
            if let cached = await cache.cachedThumbnail(for: blob.locator) {
                rendered = cached
                return
            }
            rendered = nil
            let image = await cache.thumbnail(for: blob, using: payloadService)
            guard !Task.isCancelled else { return }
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
