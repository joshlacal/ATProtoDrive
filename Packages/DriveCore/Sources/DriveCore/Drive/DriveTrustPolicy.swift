#if os(macOS)
import CoreServices
#endif
import Darwin
import Foundation
import UniformTypeIdentifiers

/// Origin-trust classification for Drive materialization, export, and preview workflows.
///
/// Distinguishes trusted local-only/personal-owned data from cross-boundary sources
/// (Team Shared Drives, read-only Shared Copies, offline `.atdlock` archives, remote
/// conflict versions, and cloud/Team File Provider domains).
public enum DriveTrustOrigin: Hashable, Sendable {
    /// Local-only personal library ("On My Mac") or local File Provider domain.
    case localPersonal
    /// User's own personal cloud Space ("My Drive") inside the app.
    case personalCloud
    /// Multi-user Team Shared Drive.
    case teamSharedDrive
    /// Read-only Shared Copy from another user.
    case sharedCopy
    /// Offline `.atdlock` archive extraction or preview.
    case archive
    /// Remote conflict version fetched from server during conflict resolution.
    case remoteConflict
    /// Remote or Team cloud File Provider domain materialized for Finder.
    case cloudFileProvider

    /// Whether this origin crosses a user, archive, or Finder/File Provider trust boundary.
    public var isCrossBoundary: Bool {
        switch self {
        case .localPersonal, .personalCloud:
            return false
        case .teamSharedDrive, .sharedCopy, .archive, .remoteConflict, .cloudFileProvider:
            return true
        }
    }

    /// Whether files materialized to disk from this origin must carry a verified
    /// `com.apple.quarantine` extended attribute before exposure to Finder or Quick Look.
    public var requiresQuarantine: Bool {
        isCrossBoundary
    }

    /// Whether Quick Look previews from this origin must pass the passive-format allowlist.
    public var enforcesPassivePreviewAllowlist: Bool {
        isCrossBoundary
    }

    /// Whether `QLPreviewView` is allowed to auto-start playback/generators for this origin.
    public var allowsPreviewAutostart: Bool {
        !isCrossBoundary
    }

    /// Human-readable source label for safe-preview UI notices.
    public var sourceDescription: String {
        switch self {
        case .localPersonal:
            return "On My Mac"
        case .personalCloud:
            return "My Drive"
        case .teamSharedDrive:
            return "this Team Shared Drive"
        case .sharedCopy:
            return "this Shared Copy"
        case .archive:
            return "this encrypted backup"
        case .remoteConflict:
            return "the remote conflict copy"
        case .cloudFileProvider:
            return "this cloud Drive"
        }
    }
}

/// App Sandbox-compatible macOS `com.apple.quarantine` tagging and fail-closed verification
/// shared across Drive exports, archives, Quick Look previews, public blobs, and File Provider.
public enum DriveQuarantine {
    public static let attributeName = "com.apple.quarantine"

    public typealias Applier = @Sendable (URL) throws -> Void
    public typealias Checker = @Sendable (URL) -> Bool

    /// Returns `true` when `com.apple.quarantine` is present and non-empty on `fileURL`.
    public static func hasAttribute(at fileURL: URL) -> Bool {
        let xattrSize = fileURL.withUnsafeFileSystemRepresentation { path -> Int in
            guard let path else { return -1 }
            return getxattr(path, attributeName, nil, 0, 0, 0)
        }
        return xattrSize > 0
    }

    /// Applies the standard macOS `com.apple.quarantine` extended attribute to a materialized file
    /// using LaunchServices `quarantineProperties` (sandbox-compatible) and verifies persistence
    /// via `getxattr`. iOS has no quarantine attribute or Gatekeeper, so there is nothing to apply.
    public static func applyAttribute(to fileURL: URL) throws {
        #if os(macOS)
        var targetURL = fileURL
        var resourceValues = URLResourceValues()
        resourceValues.quarantineProperties = [
            kLSQuarantineAgentNameKey as String: "ATProtoDrive",
            kLSQuarantineAgentBundleIdentifierKey as String: Bundle.main.bundleIdentifier ?? "blue.catbird.atprotodrive",
            kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String
        ]
        do {
            try targetURL.setResourceValues(resourceValues)
        } catch {
            throw DriveError.quarantineFailed(
                path: fileURL.path,
                reason: error.localizedDescription
            )
        }

        let xattrSize = fileURL.withUnsafeFileSystemRepresentation { path -> Int in
            guard let path else { return -1 }
            return getxattr(path, attributeName, nil, 0, 0, 0)
        }
        guard xattrSize > 0 else {
            let code = errno
            let reason = code != 0
                ? "\(String(cString: strerror(code))) (errno \(code))"
                : "quarantine attribute not persisted"
            throw DriveError.quarantineFailed(
                path: fileURL.path,
                reason: reason
            )
        }
        #endif
    }

    /// Applies and verifies `com.apple.quarantine` on `fileURL`. If quarantine fails,
    /// deletes `fileURL` immediately (fail-closed) and rethrows the error.
    public static func applyFailClosed(
        to fileURL: URL,
        applier: Applier = DriveQuarantine.applyAttribute(to:)
    ) throws {
        do {
            try applier(fileURL)
        } catch {
            try? FileManager.default.removeItem(at: fileURL)
            throw error
        }
    }

    /// Applies fail-closed quarantine when `origin.requiresQuarantine` is `true`.
    public static func applyIfRequired(
        for origin: DriveTrustOrigin,
        to fileURL: URL,
        applier: Applier = DriveQuarantine.applyAttribute(to:)
    ) throws {
        guard origin.requiresQuarantine else { return }
        try applyFailClosed(to: fileURL, applier: applier)
    }
}

/// Shared passive-format Quick Look allowlist and content inspection policy aligned with
/// `BlobPayloadService.isSafePreviewFormat(mimeType:)`.
public enum DrivePreviewTrustPolicy {
    public struct PreviewBlockedNotice: Equatable, Sendable {
        public let fileName: String
        public let formatLabel: String
        public let origin: DriveTrustOrigin

        public init(fileName: String, formatLabel: String, origin: DriveTrustOrigin) {
            self.fileName = fileName
            self.formatLabel = formatLabel
            self.origin = origin
        }

        public var title: String {
            "Inline preview disabled for this file type"
        }

        public var message: String {
            "“\(fileName)” (\(formatLabel)) is not in the passive preview allowlist for \(origin.sourceDescription). Save a quarantined copy to Finder to inspect or open it with macOS Gatekeeper protection."
        }
    }

    public static let safeInlineImageMIMETypes: Set<String> = [
        "image/png",
        "image/jpeg",
        "image/jpg",
        "image/gif",
        "image/webp",
        "image/tiff",
        "image/bmp",
        "image/heic",
        "image/avif"
    ]

    public static let safePreviewExtensionsByMIMEType: [String: String] = [
        "image/png": "png",
        "image/jpeg": "jpg",
        "image/jpg": "jpg",
        "image/gif": "gif",
        "image/webp": "webp",
        "image/tiff": "tiff",
        "image/bmp": "bmp",
        "image/heic": "heic",
        "image/avif": "avif",
        "application/pdf": "pdf",
        "text/plain": "txt",
        "audio/mpeg": "mp3",
        "audio/wav": "wav",
        "audio/ogg": "ogg",
        "audio/mp4": "m4a",
        "video/mp4": "mp4",
        "video/quicktime": "mov",
        "video/webm": "webm"
    ]

    public static let safePreviewMIMETypeByExtension: [String: String] = [
        "png": "image/png",
        "jpg": "image/jpeg",
        "jpeg": "image/jpeg",
        "gif": "image/gif",
        "webp": "image/webp",
        "tiff": "image/tiff",
        "tif": "image/tiff",
        "bmp": "image/bmp",
        "heic": "image/heic",
        "heif": "image/heic",
        "avif": "image/avif",
        "pdf": "application/pdf",
        "txt": "text/plain",
        "text": "text/plain",
        "log": "text/plain",
        "mp3": "audio/mpeg",
        "wav": "audio/wav",
        "ogg": "audio/ogg",
        "m4a": "audio/mp4",
        "mp4": "video/mp4",
        "mov": "video/quicktime",
        "webm": "video/webm"
    ]

    /// Explicit defense-in-depth denylist for active, scriptable, markup, or executable formats.
    public static let blockedActiveExtensions: Set<String> = [
        "html", "htm", "xhtml", "shtml", "mht", "mhtml", "webarchive",
        "svg", "svgz", "xml", "xsl", "xslt",
        "js", "mjs", "cjs", "ts", "jsx", "tsx",
        "sh", "bash", "zsh", "csh", "fish", "ksh", "command", "tool",
        "py", "rb", "pl", "php", "lua", "scpt", "scptd", "applescript", "osascript",
        "app", "pkg", "mpkg", "dmg", "iso", "img", "sparseimage", "sparsebundle",
        "workflow", "action", "prefpane", "qlgenerator", "mdimporter", "plugin", "bundle",
        "kext", "dylib", "so", "jar", "jnlp",
        "exe", "dll", "bat", "cmd", "ps1", "vbs", "hta", "lnk",
        "webloc", "url", "inetloc", "term", "terminal", "mobileconfig", "plist"
    ]

    /// File extensions rendered purely as plain UTF-8 text inside SwiftUI (`DriveQuickPreviewStage`)
    /// rather than handed off to Quick Look (`QLPreviewView`) or external viewers.
    /// Active, scriptable, and markup formats in `blockedActiveExtensions` remain excluded.
    public static let safeInAppTextPreviewExtensions: Set<String> = [
        "c", "cc", "cpp", "css", "csv", "go", "h", "hpp", "ini",
        "java", "json", "kt", "log", "markdown", "md", "rs",
        "sql", "swift", "text", "toml", "txt", "yaml", "yml"
    ]

    private static let maxContentInspectionBytes = 4096
    private static let maxInAppTextPreviewBytes = 512 * 1024

    public static func normalizedMIMEType(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let base = raw.split(separator: ";", maxSplits: 1).first.map(String.init) ?? raw
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty ? nil : trimmed
    }

    public static func isSafePreviewFormat(mimeType: String?) -> Bool {
        guard let normalized = normalizedMIMEType(mimeType) else { return false }
        return safePreviewExtensionsByMIMEType[normalized] != nil
    }

    public static func safePreviewFileExtension(forMIMEType mimeType: String?) -> String? {
        guard let normalized = normalizedMIMEType(mimeType) else { return nil }
        return safePreviewExtensionsByMIMEType[normalized]
    }

    public static func isInlinePreviewableImage(mimeType: String?) -> Bool {
        guard let normalized = normalizedMIMEType(mimeType) else { return false }
        return safeInlineImageMIMETypes.contains(normalized)
    }

    /// Evaluates whether a file name and optional UTType belong to the passive Quick Look
    /// and external-viewer preview allowlist.
    public static func isSafePreviewFileName(_ fileName: String, contentType: UTType? = nil) -> Bool {
        let ext = (fileName as NSString).pathExtension.lowercased()
        guard !ext.isEmpty, !blockedActiveExtensions.contains(ext) else {
            return false
        }
        guard safePreviewMIMETypeByExtension[ext] != nil else {
            return false
        }
        let resolvedType = contentType ?? UTType(filenameExtension: ext)
        if let resolvedType {
            if isDisallowedUTType(resolvedType) {
                return false
            }
        }
        return true
    }

    /// Evaluates whether a file name and optional UTType are eligible for plain UTF-8 in-app
    /// SwiftUI text preview (never handed off to Quick Look or external viewers).
    public static func isSafeInAppTextPreviewFileName(_ fileName: String, contentType: UTType? = nil) -> Bool {
        let ext = (fileName as NSString).pathExtension.lowercased()
        guard !ext.isEmpty, !blockedActiveExtensions.contains(ext) else {
            return false
        }
        if let contentType, isDisallowedInAppTextUTType(contentType) {
            return false
        }
        if safeInAppTextPreviewExtensions.contains(ext) {
            return true
        }
        if let contentType, contentType.conforms(to: .plainText) {
            return true
        }
        return false
    }

    /// Validates that a bounded byte prefix decodes cleanly as UTF-8 text without NUL bytes.
    public static func isValidUTF8TextPrefix(
        _ chunk: Data,
        maxBytes: Int = maxInAppTextPreviewBytes
    ) -> Bool {
        let truncated = chunk.count > maxBytes
        var endOffset = truncated ? maxBytes : chunk.count

        if truncated && endOffset > 0 {
            let base = chunk.startIndex
            let lastByte = chunk[base + endOffset - 1]
            if lastByte >= 0x80 {
                var leadOffset = endOffset - 1
                var continuations = 0
                while leadOffset > 0 && (chunk[base + leadOffset] & 0xC0) == 0x80 && continuations < 3 {
                    leadOffset -= 1
                    continuations += 1
                }
                let leadByte = chunk[base + leadOffset]
                let expectedLength: Int?
                if (leadByte & 0xE0) == 0xC0 {
                    expectedLength = 2
                } else if (leadByte & 0xF0) == 0xE0 {
                    expectedLength = 3
                } else if (leadByte & 0xF8) == 0xF0 {
                    expectedLength = 4
                } else {
                    expectedLength = nil
                }
                if let expectedLength, (endOffset - leadOffset) < expectedLength {
                    endOffset = leadOffset
                }
            }
        }

        let usable = chunk.prefix(endOffset)
        guard let text = String(data: Data(usable), encoding: .utf8) else {
            return false
        }
        return !text.utf8.contains(0)
    }

    /// Inspects a materialized file on disk to confirm it is valid plain UTF-8 text
    /// suitable for in-app SwiftUI text preview without falling back to Quick Look.
    public static func isSafeInAppTextPreviewFile(
        at fileURL: URL,
        fileName: String? = nil,
        contentType: UTType? = nil,
        maxBytes: Int = maxInAppTextPreviewBytes
    ) -> Bool {
        let effectiveName = fileName ?? fileURL.lastPathComponent
        guard isSafeInAppTextPreviewFileName(effectiveName, contentType: contentType) else {
            return false
        }
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            return false
        }
        defer { try? handle.close() }
        guard let chunk = try? handle.read(upToCount: maxBytes + 1) else {
            return false
        }
        return isValidUTF8TextPrefix(chunk, maxBytes: maxBytes)
    }

    /// Checks a leading byte prefix for disguised active or executable content (such as HTML,
    /// SVG, scripts, webarchives, or native executables masquerading under a passive extension).
    public static func isSafePreviewContent(_ data: Data, fileName: String, contentType: UTType? = nil) -> Bool {
        guard isSafePreviewFileName(fileName, contentType: contentType) else {
            return false
        }
        guard !data.isEmpty else {
            return true
        }

        let prefix = data.prefix(maxContentInspectionBytes)
        let bytes = [UInt8](prefix)

        // Reject Unix scripts (`#!`), ELF binaries, Mach-O / universal binaries, and binary plists/webarchives.
        if bytes.count >= 2 && bytes[0] == 0x23 && bytes[1] == 0x21 { // "#!"
            return false
        }
        if bytes.count >= 4 {
            let b0 = bytes[0], b1 = bytes[1], b2 = bytes[2], b3 = bytes[3]
            let isELF = b0 == 0x7F && b1 == 0x45 && b2 == 0x4C && b3 == 0x46
            let isMachO32 = (b0 == 0xFE && b1 == 0xED && b2 == 0xFA && b3 == 0xCE)
                || (b0 == 0xCE && b1 == 0xFA && b2 == 0xED && b3 == 0xFE)
            let isMachO64 = (b0 == 0xFE && b1 == 0xED && b2 == 0xFA && b3 == 0xCF)
                || (b0 == 0xCF && b1 == 0xFA && b2 == 0xED && b3 == 0xFE)
            let isFatBinary = (b0 == 0xCA && b1 == 0xFE && b2 == 0xBA && b3 == 0xBE)
                || (b0 == 0xBE && b1 == 0xBA && b2 == 0xFE && b3 == 0xCA)
            if isELF || isMachO32 || isMachO64 || isFatBinary {
                return false
            }
        }
        if bytes.count >= 8,
           let magic = String(bytes: bytes.prefix(8), encoding: .ascii),
           magic == "bplist00" {
            return false
        }

        // Reject HTML, SVG, XML, and script markup disguised under a passive extension.
        if let snippet = leadingTrimmedASCIILowercase(bytes) {
            let activePrefixes = [
                "<!doctype html",
                "<html",
                "<svg",
                "<script",
                "<?xml",
                "<iframe",
                "<object",
                "<embed",
                "<meta http-equiv"
            ]
            for activePrefix in activePrefixes where snippet.hasPrefix(activePrefix) {
                return false
            }
        }

        return true
    }

    /// Inspects a materialized file on disk against both filename/UTType and leading content bytes.
    public static func isSafePreviewFile(at fileURL: URL, fileName: String? = nil, contentType: UTType? = nil) -> Bool {
        let effectiveName = fileName ?? fileURL.lastPathComponent
        guard isSafePreviewFileName(effectiveName, contentType: contentType) else {
            return false
        }
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            return false
        }
        defer { try? handle.close() }
        let prefix = (try? handle.read(upToCount: maxContentInspectionBytes)) ?? Data()
        return isSafePreviewContent(prefix, fileName: effectiveName, contentType: contentType)
    }

    public static func formatLabel(for fileName: String, contentType: UTType? = nil) -> String {
        let ext = (fileName as NSString).pathExtension.lowercased()
        if !ext.isEmpty {
            return ".\(ext)"
        }
        if let description = contentType?.localizedDescription, !description.isEmpty {
            return description
        }
        return "unknown format"
    }

    public static func blockedNotice(
        for fileName: String,
        contentType: UTType? = nil,
        origin: DriveTrustOrigin
    ) -> PreviewBlockedNotice {
        PreviewBlockedNotice(
            fileName: fileName,
            formatLabel: formatLabel(for: fileName, contentType: contentType),
            origin: origin
        )
    }

    /// Validates that `fileName` (and optionally the materialized file at `fileURL`) is permitted
    /// for Quick Look preview under `origin`. Throws `DriveError.previewFormatNotAllowed` if blocked.
    public static func validatePreview(
        fileName: String,
        contentType: UTType? = nil,
        origin: DriveTrustOrigin,
        fileURL: URL? = nil
    ) throws {
        guard origin.enforcesPassivePreviewAllowlist else { return }
        if let fileURL {
            guard isSafePreviewFile(at: fileURL, fileName: fileName, contentType: contentType) else {
                throw DriveError.previewFormatNotAllowed(
                    fileName: fileName,
                    format: formatLabel(for: fileName, contentType: contentType)
                )
            }
        } else {
            guard isSafePreviewFileName(fileName, contentType: contentType) else {
                throw DriveError.previewFormatNotAllowed(
                    fileName: fileName,
                    format: formatLabel(for: fileName, contentType: contentType)
                )
            }
        }
    }

    /// Validates that `fileName` (and optionally the materialized file at `fileURL`) is permitted
    /// for plain UTF-8 in-app SwiftUI text preview under `origin` (never handed to Quick Look).
    public static func validateInAppTextPreview(
        fileName: String,
        contentType: UTType? = nil,
        origin: DriveTrustOrigin,
        fileURL: URL? = nil
    ) throws {
        guard origin.enforcesPassivePreviewAllowlist else { return }
        if let fileURL {
            guard isSafeInAppTextPreviewFile(at: fileURL, fileName: fileName, contentType: contentType) else {
                throw DriveError.previewFormatNotAllowed(
                    fileName: fileName,
                    format: formatLabel(for: fileName, contentType: contentType)
                )
            }
        } else {
            guard isSafeInAppTextPreviewFileName(fileName, contentType: contentType) else {
                throw DriveError.previewFormatNotAllowed(
                    fileName: fileName,
                    format: formatLabel(for: fileName, contentType: contentType)
                )
            }
        }
    }

    private static func isDisallowedUTType(_ type: UTType) -> Bool {
        let disallowed: [UTType] = [
            .html,
            .xml,
            .svg,
            .script,
            .executable,
            .application,
            .applicationBundle,
            .package,
            .diskImage,
            .webArchive,
            .propertyList,
            .sourceCode
        ]
        for forbidden in disallowed where type.conforms(to: forbidden) {
            return true
        }
        return false
    }

    private static func isDisallowedInAppTextUTType(_ type: UTType) -> Bool {
        let disallowed: [UTType] = [
            .html,
            .xml,
            .svg,
            .script,
            .executable,
            .application,
            .applicationBundle,
            .package,
            .diskImage,
            .webArchive,
            .propertyList
        ]
        for forbidden in disallowed where type.conforms(to: forbidden) {
            return true
        }
        return false
    }

    private static func leadingTrimmedASCIILowercase(_ bytes: [UInt8]) -> String? {
        var index = 0
        // Skip UTF-8 BOM if present.
        if bytes.count >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF {
            index = 3
        }
        while index < bytes.count {
            let b = bytes[index]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                index += 1
            } else {
                break
            }
        }
        guard index < bytes.count else { return nil }
        let slice = bytes[index ..< min(bytes.count, index + 64)]
        // Only inspect ASCII-compatible prefixes so binary image/video headers don't false-positive.
        var chars: [UInt8] = []
        chars.reserveCapacity(slice.count)
        for byte in slice {
            if byte == 0x00 { break }
            if byte >= 0x41 && byte <= 0x5A {
                chars.append(byte + 32)
            } else {
                chars.append(byte)
            }
        }
        return String(bytes: chars, encoding: .utf8)
    }
}
