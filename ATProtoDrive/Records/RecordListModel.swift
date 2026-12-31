//
//  RecordListModel.swift
//  ATProtoDrive
//

import AppKit
import Foundation
import Observation
import Petrel
import UniformTypeIdentifiers
import SwiftUI
import SwanSpaces

public struct BlobRefEntry: Identifiable, Hashable, Sendable {
    public var id: String { cid }
    public let cid: String
    public let mimeType: String?
    public let size: Int?

    public init(
        cid: String,
        mimeType: String? = nil,
        size: Int? = nil
    ) {
        self.cid = cid
        self.mimeType = mimeType
        self.size = size
    }
}
public enum RecordOrigin: Hashable, Sendable {
    case unknown
    case publicRepository(did: String)
    case space(space: SpaceRef, repoDID: String)
}


public struct RecordRow: Identifiable, Hashable, Sendable {
    public var id: String { uri }
    public let uri: String        // full space record URI: at:space/{spaceDid}/{spaceType}/{skey}/{authorDid}/{collection}/{rkey}
    public let collection: String
    public let rkey: String
    public let cid: String
    public let json: String       // pretty-printed record value
    public let blobRefs: [String] // extracted blob cids or links if any
    public let blobEntries: [BlobRefEntry]
    public let origin: RecordOrigin

    public init(
        uri: String,
        collection: String,
        rkey: String,
        cid: String,
        json: String,
        blobRefs: [String] = [],
        blobEntries: [BlobRefEntry]? = nil,
        origin: RecordOrigin = .unknown
    ) {
        self.uri = uri
        self.collection = collection
        self.rkey = rkey
        self.cid = cid
        self.json = json
        if let blobEntries = blobEntries {
            self.blobEntries = blobEntries
            self.blobRefs = blobEntries.map(\.cid)
        } else {
            self.blobRefs = blobRefs
            self.blobEntries = blobRefs.map { BlobRefEntry(cid: $0) }
        }
        self.origin = origin
    }
}

public enum BlobFileHelperError: Error, LocalizedError, Equatable, Sendable {
    case invalidFilenameComponent(String)
    case destinationOutsideDirectory(String)

    public var errorDescription: String? {
        switch self {
        case .invalidFilenameComponent(let value):
            return "Invalid blob filename component: '\(value)'."
        case .destinationOutsideDirectory(let path):
            return "Refusing to write temporary blob outside target directory: '\(path)'."
        }
    }
}

public enum BlobFileHelper {
    private static func isSafeSingleComponent(_ value: String) -> Bool {
        guard !value.isEmpty, value != ".", value != ".." else {
            return false
        }
        guard !value.contains("/"),
              !value.contains("\\"),
              !value.contains("\0"),
              !value.contains(".."),
              !value.contains(":") else {
            return false
        }
        return value.unicodeScalars.allSatisfy { scalar in
            (scalar >= "a" && scalar <= "z")
                || (scalar >= "A" && scalar <= "Z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "-"
                || scalar == "_"
        }
    }

    private static func isSafeExtension(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            (scalar >= "a" && scalar <= "z")
                || (scalar >= "A" && scalar <= "Z")
                || (scalar >= "0" && scalar <= "9")
        }
    }

    private static func normalizedDirectoryPath(_ url: URL) -> String {
        let path = url.path
        if path.hasSuffix("/") && path != "/" {
            return String(path.dropLast())
        }
        return path
    }
    public static func fileExtension(forMimeType mimeType: String?) -> String? {
        guard let mimeType = mimeType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !mimeType.isEmpty else {
            return nil
        }
        if let utType = UTType(mimeType: mimeType), let ext = utType.preferredFilenameExtension {
            return ext
        }
        let fallbackMap: [String: String] = [
            "image/jpeg": "jpg",
            "image/jpg": "jpg",
            "image/png": "png",
            "image/gif": "gif",
            "image/webp": "webp",
            "image/svg+xml": "svg",
            "text/plain": "txt",
            "text/html": "html",
            "text/markdown": "md",
            "text/csv": "csv",
            "application/json": "json",
            "application/pdf": "pdf",
            "application/zip": "zip",
            "application/gzip": "gz",
            "application/octet-stream": "bin",
            "audio/mpeg": "mp3",
            "audio/wav": "wav",
            "audio/ogg": "ogg",
            "video/mp4": "mp4",
            "video/webm": "webm",
            "video/quicktime": "mov"
        ]
        return fallbackMap[mimeType]
    }

    public static func suggestedFilename(cid: String, mimeType: String?) -> String {
        let safeBase = isSafeSingleComponent(cid) ? cid : "blob"
        if let ext = fileExtension(forMimeType: mimeType), isSafeExtension(ext) {
            return "\(safeBase).\(ext)"
        }
        return safeBase
    }

    public static func writeTempFile(
        cid: String,
        mimeType: String?,
        data: Data,
        directory: URL = FileManager.default.temporaryDirectory
    ) throws -> URL {
        guard isSafeSingleComponent(cid) else {
            throw BlobFileHelperError.invalidFilenameComponent(cid)
        }
        let normalizedMIME = BlobPayloadService.normalizedMIMEType(mimeType)
        guard let normalizedMIME, BlobPayloadService.isSafePreviewFormat(mimeType: normalizedMIME) else {
            throw BlobPayloadError.activeFormatDownloadOnly(mimeType: normalizedMIME ?? "unknown")
        }

        let filename: String
        if let ext = BlobPayloadService.safePreviewFileExtension(forMIMEType: normalizedMIME),
           isSafeExtension(ext) {
            filename = "\(cid).\(ext)"
        } else {
            filename = cid
        }
        guard !filename.isEmpty,
              filename != ".",
              filename != "..",
              !filename.contains("/"),
              !filename.contains("\\"),
              !filename.contains("\0"),
              !filename.contains("..") else {
            throw BlobFileHelperError.invalidFilenameComponent(filename)
        }

        let inputCanonicalDirectory = directory.standardizedFileURL.resolvingSymlinksInPath()
        let standardizedPath = normalizedDirectoryPath(inputCanonicalDirectory)
        let defaultTempPath = normalizedDirectoryPath(
            FileManager.default.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath()
        )
        let isSharedTemp = standardizedPath == "/tmp"
            || standardizedPath == "/private/tmp"
            || standardizedPath == defaultTempPath

        let targetDirectory: URL
        if isSharedTemp {
            targetDirectory = BlobPayloadService.defaultPreviewRootDirectory
            try PrivateFileStorage.createPrivateDirectory(at: targetDirectory, withIntermediateDirectories: true)
        } else {
            targetDirectory = inputCanonicalDirectory
        }

        let canonicalDirectory = targetDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let candidateURL = canonicalDirectory.appendingPathComponent(filename, isDirectory: false)
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: candidateURL.path)) != nil {
            throw BlobFileHelperError.destinationOutsideDirectory(candidateURL.path)
        }

        let canonicalFileURL = candidateURL.standardizedFileURL.resolvingSymlinksInPath()
        let canonicalParent = canonicalFileURL.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()

        guard canonicalFileURL.lastPathComponent == filename,
              normalizedDirectoryPath(canonicalParent) == normalizedDirectoryPath(canonicalDirectory) else {
            throw BlobFileHelperError.destinationOutsideDirectory(canonicalFileURL.path)
        }

        try PrivateFileStorage.writePrivateFile(data, to: canonicalFileURL, hardenDirectory: true)
        do {
            try BlobPayloadService.applyQuarantineAttribute(to: canonicalFileURL)
        } catch {
            try? FileManager.default.removeItem(at: canonicalFileURL)
            throw error
        }
        return canonicalFileURL
    }

    /// Atomically writes blob data to a user-selected target URL while properly managing
    /// security-scoped resource access and enforcing fail-closed `com.apple.quarantine`.
    public static func saveBlobData(_ data: Data, to targetURL: URL) throws {
        try BlobPayloadService.writeVerifiedDataAtomically(data, to: targetURL)
    }
}

public protocol PasteboardWriting: Sendable {
    var changeCount: Int { get }
    @discardableResult
    func copyString(_ string: String) -> Bool
    func readString() -> String?
    @discardableResult
    func copySecretString(_ string: String, markerTypes: [NSPasteboard.PasteboardType]) -> Int?
    @discardableResult
    func clearIfUnchanged(expectedChangeCount: Int) -> Bool
}

public final class AppKitPasteboard: PasteboardWriting, @unchecked Sendable {
    private let pasteboard: NSPasteboard

    public init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    public var changeCount: Int {
        pasteboard.changeCount
    }

    @discardableResult
    public func copyString(_ string: String) -> Bool {
        pasteboard.clearContents()
        return pasteboard.setString(string, forType: .string)
    }

    public func readString() -> String? {
        pasteboard.string(forType: .string)
    }

    @discardableResult
    public func copySecretString(_ string: String, markerTypes: [NSPasteboard.PasteboardType]) -> Int? {
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(string, forType: .string)
        for markerType in markerTypes {
            item.setString("", forType: markerType)
        }
        guard pasteboard.writeObjects([item]) else {
            return nil
        }
        return pasteboard.changeCount
    }

    @discardableResult
    public func clearIfUnchanged(expectedChangeCount: Int) -> Bool {
        guard pasteboard.changeCount == expectedChangeCount else {
            return false
        }
        pasteboard.clearContents()
        return true
    }
}

public final class InMemoryPasteboard: PasteboardWriting, @unchecked Sendable {
    private var contents: String?
    private var _changeCount: Int = 0
    private var _markerTypes: Set<NSPasteboard.PasteboardType> = []
    private var _failNextWrite: Bool = false
    private let lock = NSLock()

    public init(initialContent: String? = nil) {
        self.contents = initialContent
    }

    public var changeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _changeCount
    }

    public var markerTypes: Set<NSPasteboard.PasteboardType> {
        lock.lock()
        defer { lock.unlock() }
        return _markerTypes
    }

    public var failNextWrite: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _failNextWrite
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _failNextWrite = newValue
        }
    }

    @discardableResult
    public func copyString(_ string: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if _failNextWrite {
            _failNextWrite = false
            return false
        }
        _changeCount += 1
        self.contents = string
        self._markerTypes = []
        return true
    }

    public func readString() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return contents
    }

    @discardableResult
    public func copySecretString(_ string: String, markerTypes: [NSPasteboard.PasteboardType]) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        if _failNextWrite {
            _failNextWrite = false
            return nil
        }
        _changeCount += 1
        self.contents = string
        self._markerTypes = Set(markerTypes)
        return _changeCount
    }

    @discardableResult
    public func clearIfUnchanged(expectedChangeCount: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard _changeCount == expectedChangeCount else {
            return false
        }
        _changeCount += 1
        self.contents = nil
        self._markerTypes = []
        return true
    }
}

public enum SecurePasteboard {
    public static let defaultClearDelay: TimeInterval = 60
    public static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    public static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    public static let secretMarkerTypes: [NSPasteboard.PasteboardType] = [concealedType, transientType]

    public typealias Scheduler = @Sendable (_ delay: TimeInterval, _ action: @escaping @Sendable () -> Void) -> Void

    public static let defaultScheduler: Scheduler = { delay, action in
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delay)) {
            action()
        }
    }

    /// Copies a secret string with concealed and transient markers and schedules a
    /// `changeCount`-guarded auto-clear after `clearAfter` seconds.
    /// Returns the pasteboard `changeCount` captured immediately after writing, or `nil` if the write failed.
    @discardableResult
    public static func copySecret(
        _ string: String,
        clearAfter: TimeInterval = defaultClearDelay,
        pasteboard: any PasteboardWriting = AppKitPasteboard(),
        schedule: Scheduler = defaultScheduler
    ) -> Int? {
        guard let generation = pasteboard.copySecretString(string, markerTypes: secretMarkerTypes) else {
            return nil
        }
        if clearAfter > 0 {
            schedule(clearAfter) {
                _ = pasteboard.clearIfUnchanged(expectedChangeCount: generation)
            }
        }
        return generation
    }
}

public enum PasteboardHelper {
    public static func changeCount(pasteboard: any PasteboardWriting = AppKitPasteboard()) -> Int {
        pasteboard.changeCount
    }

    @discardableResult
    public static func copyString(_ string: String, pasteboard: any PasteboardWriting = AppKitPasteboard()) -> Bool {
        pasteboard.copyString(string)
    }

    public static func readString(pasteboard: any PasteboardWriting = AppKitPasteboard()) -> String? {
        pasteboard.readString()
    }

    @discardableResult
    public static func copySecret(
        _ string: String,
        clearAfter: TimeInterval = SecurePasteboard.defaultClearDelay,
        pasteboard: any PasteboardWriting = AppKitPasteboard(),
        schedule: SecurePasteboard.Scheduler = SecurePasteboard.defaultScheduler
    ) -> Int? {
        SecurePasteboard.copySecret(string, clearAfter: clearAfter, pasteboard: pasteboard, schedule: schedule)
    }
}

public enum RecordCopyAction {
    @discardableResult
    public static func copyRecordURI(_ record: RecordRow, pasteboard: any PasteboardWriting = AppKitPasteboard()) -> Bool {
        pasteboard.copyString(record.uri)
    }

    @discardableResult
    public static func copyRecordCID(_ record: RecordRow, pasteboard: any PasteboardWriting = AppKitPasteboard()) -> Bool {
        pasteboard.copyString(record.cid)
    }

    @discardableResult
    public static func copyRecordJSON(_ record: RecordRow, pasteboard: any PasteboardWriting = AppKitPasteboard()) -> Bool {
        pasteboard.copyString(record.json)
    }

    @discardableResult
    public static func copyBlobCID(_ blob: BlobRefEntry, pasteboard: any PasteboardWriting = AppKitPasteboard()) -> Bool {
        pasteboard.copyString(blob.cid)
    }

    @discardableResult
    public static func copySpaceRef(_ space: SpaceItem, pasteboard: any PasteboardWriting = AppKitPasteboard()) -> Bool {
        pasteboard.copyString(space.ref.uriString())
    }

    @discardableResult
    public static func copySpaceRef(_ spaceRef: SpaceRef, pasteboard: any PasteboardWriting = AppKitPasteboard()) -> Bool {
        pasteboard.copyString(spaceRef.uriString())
    }
}
public struct ContextMenuItem: Identifiable, Sendable {
    public let id: String
    public let title: String
    public let systemImage: String
    public let isDestructive: Bool
    public let isDividerBefore: Bool
    public let isEnabled: Bool
    public let action: @MainActor @Sendable () -> Void
    public let payload: (@Sendable () -> String?)?

    public init(
        id: String? = nil,
        title: String,
        systemImage: String,
        isDestructive: Bool = false,
        isDividerBefore: Bool = false,
        isEnabled: Bool = true,
        payload: (@Sendable () -> String?)? = nil,
        action: @escaping @MainActor @Sendable () -> Void
    ) {
        self.id = id ?? title
        self.title = title
        self.systemImage = systemImage
        self.isDestructive = isDestructive
        self.isDividerBefore = isDividerBefore
        self.isEnabled = isEnabled
        self.payload = payload
        self.action = action
    }
}

public struct ContextMenuEntriesView: View {
    public let items: [ContextMenuItem]

    public init(items: [ContextMenuItem]) {
        self.items = items
    }

    public var body: some View {
        ForEach(items) { item in
            if item.isDividerBefore {
                Divider()
            }
            Button(role: item.isDestructive ? .destructive : nil) {
                item.action()
            } label: {
                Label(item.title, systemImage: item.systemImage)
            }
            .disabled(!item.isEnabled)
        }
    }
}

public enum RecordMenuDescriptors {
    public static func recordRowMenu(
        for record: RecordRow,
        isOwnRepo: Bool,
        hasAccount: Bool,
        pasteboard: any PasteboardWriting = AppKitPasteboard(),
        onDelete: (@MainActor @Sendable () -> Void)? = nil
    ) -> [ContextMenuItem] {
        [
            ContextMenuItem(
                id: "copyRecordURI",
                title: "Copy at:// URI",
                systemImage: "link",
                payload: { record.uri },
                action: { RecordCopyAction.copyRecordURI(record, pasteboard: pasteboard) }
            ),
            ContextMenuItem(
                id: "copyRecordCID",
                title: "Copy CID",
                systemImage: "doc.on.doc",
                payload: { record.cid },
                action: { RecordCopyAction.copyRecordCID(record, pasteboard: pasteboard) }
            ),
            ContextMenuItem(
                id: "copyRecordJSON",
                title: "Copy JSON",
                systemImage: "curlybraces",
                payload: { record.json },
                action: { RecordCopyAction.copyRecordJSON(record, pasteboard: pasteboard) }
            ),
            ContextMenuItem(
                id: "deleteRecord",
                title: "Delete Record",
                systemImage: "trash",
                isDestructive: true,
                isDividerBefore: true,
                isEnabled: isOwnRepo && hasAccount,
                action: { onDelete?() }
            )
        ]
    }

    public static func blobRefMenu(
        for blob: BlobRefEntry,
        hasAccount: Bool,
        pasteboard: any PasteboardWriting = AppKitPasteboard(),
        onDownload: (@MainActor @Sendable () -> Void)? = nil,
        onQuickLook: (@MainActor @Sendable () -> Void)? = nil
    ) -> [ContextMenuItem] {
        let isDownloadOnly = BlobPayloadService.isKnownDownloadOnlyFormat(mimeType: blob.mimeType)
        return [
            ContextMenuItem(
                id: "downloadBlob",
                title: "Download…",
                systemImage: "arrow.down.circle",
                isEnabled: hasAccount,
                action: { onDownload?() }
            ),
            ContextMenuItem(
                id: "quickLookBlob",
                title: "Quick Look",
                systemImage: "eye",
                isEnabled: hasAccount && !isDownloadOnly,
                action: { onQuickLook?() }
            ),
            ContextMenuItem(
                id: "copyBlobCID",
                title: "Copy CID",
                systemImage: "doc.on.doc",
                isDividerBefore: true,
                payload: { blob.cid },
                action: { RecordCopyAction.copyBlobCID(blob, pasteboard: pasteboard) }
            )
        ]
    }

    public static func spaceRowMenu(
        for space: SpaceItem,
        pasteboard: any PasteboardWriting = AppKitPasteboard(),
        onDelete: (@MainActor @Sendable () -> Void)? = nil
    ) -> [ContextMenuItem] {
        var items = [
            ContextMenuItem(
                id: "copySpaceRef",
                title: "Copy Space Ref",
                systemImage: "doc.on.doc",
                payload: { space.ref.uriString() },
                action: { RecordCopyAction.copySpaceRef(space, pasteboard: pasteboard) }
            )
        ]
        if let onDelete = onDelete, space.isOwnAuthority, !space.isDriveBackingSpace {
            items.append(
                ContextMenuItem(
                    id: "deleteSpace",
                    title: "Delete Space…",
                    systemImage: "trash",
                    isDestructive: true,
                    isDividerBefore: true,
                    action: { onDelete() }
                )
            )
        }
        return items
    }

    public static func recordInspectorCIDMenu(
        for record: RecordRow,
        pasteboard: any PasteboardWriting = AppKitPasteboard()
    ) -> [ContextMenuItem] {
        [
            ContextMenuItem(
                id: "copyRecordCID",
                title: "Copy CID",
                systemImage: "doc.on.doc",
                payload: { record.cid },
                action: { RecordCopyAction.copyRecordCID(record, pasteboard: pasteboard) }
            )
        ]
    }

    public static func recordInspectorURIMenu(
        for record: RecordRow,
        pasteboard: any PasteboardWriting = AppKitPasteboard()
    ) -> [ContextMenuItem] {
        [
            ContextMenuItem(
                id: "copyRecordURI",
                title: "Copy at:// URI",
                systemImage: "link",
                payload: { record.uri },
                action: { RecordCopyAction.copyRecordURI(record, pasteboard: pasteboard) }
            )
        ]
    }

    public static func recordInspectorJSONMenu(
        for record: RecordRow,
        pasteboard: any PasteboardWriting = AppKitPasteboard()
    ) -> [ContextMenuItem] {
        [
            ContextMenuItem(
                id: "copyRecordJSON",
                title: "Copy JSON",
                systemImage: "curlybraces",
                payload: { record.json },
                action: { RecordCopyAction.copyRecordJSON(record, pasteboard: pasteboard) }
            )
        ]
    }
}

@MainActor
@Observable
public final class RecordListModel {
    public enum ErrorState: Equatable, Sendable {
        case repoNotFound(String)
        case tombstone(String)
        case reconsentNeeded(String)
        case authorizationRefused(String)
        case tokenRejected(String)
        case general(String)

        public var message: String {
            switch self {
            case let .repoNotFound(msg),
                 let .tombstone(msg),
                 let .reconsentNeeded(msg),
                 let .authorizationRefused(msg),
                 let .tokenRejected(msg),
                 let .general(msg):
                return msg
            }
        }
    }

    public private(set) var rows: [RecordRow] = []
    public private(set) var commit: (rev: String, hash: String)?
    public private(set) var isLoading: Bool = false
    public private(set) var error: String?
    public private(set) var errorState: ErrorState?
    private var loadGeneration: Int = 0
    private var mutationVersion: Int = 0
    private var activeLoadGeneration: Int?
    private var pendingLoadMutations: [PendingLoadMutation] = []

    private enum PendingLoadMutation {
        case upsert(RecordRow)
        case remove(uri: String, collection: String, rkey: String)
    }

    public var sortOrder: [KeyPathComparator<RecordRow>] = [
        KeyPathComparator(\.collection, order: .forward),
        KeyPathComparator(\.rkey, order: .forward)
    ] {
        didSet {
            applySorting()
        }
    }

    public init(
        rows: [RecordRow] = [],
        commit: (rev: String, hash: String)? = nil,
        isLoading: Bool = false,
        error: String? = nil,
        errorState: ErrorState? = nil,
        sortOrder: [KeyPathComparator<RecordRow>] = [
            KeyPathComparator(\.collection, order: .forward),
            KeyPathComparator(\.rkey, order: .forward)
        ]
    ) {
        self.rows = rows
        self.commit = commit
        self.isLoading = isLoading
        self.error = error
        self.errorState = errorState
        self.sortOrder = sortOrder
        if !rows.isEmpty {
            applySorting()
        }
    }

    private struct SortOrderBox: @unchecked Sendable {
        let comparators: [KeyPathComparator<RecordRow>]
    }

    private func applySorting() {
        rows.sort(using: sortOrder)
    }

    private static func applyMutation(_ mutation: PendingLoadMutation, to rows: inout [RecordRow]) {
        switch mutation {
        case .upsert(let row):
            if let existingIndex = rows.firstIndex(where: {
                $0.uri == row.uri || ($0.collection == row.collection && $0.rkey == row.rkey)
            }) {
                rows[existingIndex] = row
            } else {
                rows.append(row)
            }
        case .remove(let uri, let collection, let rkey):
            rows.removeAll {
                $0.uri == uri || ($0.collection == collection && $0.rkey == rkey)
            }
        }
    }

    @discardableResult
    private func applyIncrementalMutation(_ mutation: PendingLoadMutation) -> Int {
        mutationVersion &+= 1
        let version = mutationVersion
        Self.applyMutation(mutation, to: &rows)
        if case .upsert = mutation {
            applySorting()
        }
        if activeLoadGeneration != nil {
            pendingLoadMutations.append(mutation)
        }
        commit = nil
        error = nil
        errorState = nil
        return version
    }

    private func refreshLatestCommit(
        space: SpaceItem,
        repo: RepoEntry,
        account: AccountStore.Account,
        expectedVersion: Int,
        hasInjectedTransport: Bool,
        clientGetLatestCommit: (@Sendable () async throws -> (responseCode: Int, output: ComAtprotoSpaceGetLatestCommit.Output?))?
    ) async {
        guard clientGetLatestCommit != nil || !hasInjectedTransport else {
            return
        }
        let getCommitClosure: @Sendable () async throws -> (responseCode: Int, output: ComAtprotoSpaceGetLatestCommit.Output?) = clientGetLatestCommit ?? {
            let repoDIDObj = try DID(didString: repo.did)
            let (responseCode, output) = try await account.client.com.atproto.space.getLatestCommit(
                input: ComAtprotoSpaceGetLatestCommit.Parameters(
                    space: space.ref,
                    repo: repoDIDObj
                )
            )
            return (responseCode, output)
        }

        do {
            let (responseCode, commitOutput) = try await getCommitClosure()
            guard !Task.isCancelled, mutationVersion == expectedVersion else { return }
            guard (200...299).contains(responseCode), let commitObj = commitOutput?.commit else {
                self.commit = nil
                return
            }
            let hashStr = commitObj.data.data.base64EncodedString()
            self.commit = (rev: commitObj.rev.description, hash: hashStr)
        } catch {
            if !Task.isCancelled, mutationVersion == expectedVersion {
                self.commit = nil
            }
        }
    }
    // MARK: - Validation & Write Pipelines

    public enum RecordValidationError: LocalizedError, Equatable, Sendable {
        case empty
        case notJSONObject
        case serializationFailed(String)
        case decodingFailed(String)
        case typeMismatch(expected: String, found: String)

        public var errorDescription: String? {
            switch self {
            case .empty:
                return "JSON content cannot be empty."
            case .notJSONObject:
                return "Invalid JSON: Root must be a JSON object ({ ... })."
            case .serializationFailed(let msg):
                return "Invalid JSON syntax: \(msg)"
            case .decodingFailed(let msg):
                return "Failed to parse ATProtocol value: \(msg)"
            case .typeMismatch(let expected, let found):
                return "Record $type '\(found)' does not match collection '\(expected)'."
            }
        }
    }

    /// Validates raw JSON string using JSONSerialization, ensures/injects `$type` field consistent with `collection` if provided, and decodes into ATProtocolUnknown.
    nonisolated public static func validateRecordJSON(_ text: String, collection: String? = nil) throws -> ATProtocolUnknown {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw RecordValidationError.empty
        }
        guard let data = trimmed.data(using: .utf8) else {
            throw RecordValidationError.serializationFailed("Could not encode string as UTF-8")
        }

        let jsonObject: Any
        do {
            jsonObject = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw RecordValidationError.serializationFailed(error.localizedDescription)
        }

        guard var dict = jsonObject as? [String: Any] else {
            throw RecordValidationError.notJSONObject
        }

        if let collection = collection?.trimmingCharacters(in: .whitespacesAndNewlines), !collection.isEmpty {
            if let existingType = dict["$type"] as? String {
                if existingType != collection {
                    throw RecordValidationError.typeMismatch(expected: collection, found: existingType)
                }
            } else {
                dict["$type"] = collection
            }
        }

        let encodedData: Data
        do {
            encodedData = try JSONSerialization.data(withJSONObject: dict)
        } catch {
            throw RecordValidationError.serializationFailed(error.localizedDescription)
        }

        do {
            let container = try JSONDecoder().decode(ATProtocolUnknown.self, from: encodedData)
            return container
        } catch {
            throw RecordValidationError.decodingFailed(error.localizedDescription)
        }
    }

    /// Pure helper to construct `ComAtprotoSpaceCreateRecord.Input` after validating JSON and ensuring `$type`.
    nonisolated public static func makeCreateRecordInput(
        space: SpaceRef,
        repoDID: String,
        collection: String,
        rkey: String?,
        jsonText: String,
        validate: Bool? = nil
    ) throws -> ComAtprotoSpaceCreateRecord.Input {
        let trimmedCol = collection.trimmingCharacters(in: .whitespacesAndNewlines)
        let container = try validateRecordJSON(jsonText, collection: trimmedCol)
        let repo = try DID(didString: repoDID.trimmingCharacters(in: .whitespacesAndNewlines))
        let colNSID = try NSID(nsidString: trimmedCol)
        let recordKey: RecordKey?
        if let rkey = rkey?.trimmingCharacters(in: .whitespacesAndNewlines), !rkey.isEmpty {
            recordKey = try RecordKey(keyString: rkey)
        } else {
            recordKey = nil
        }
        return ComAtprotoSpaceCreateRecord.Input(
            space: space,
            repo: repo,
            collection: colNSID,
            rkey: recordKey,
            validate: validate,
            record: container
        )
    }

    /// Pure helper to construct `ComAtprotoSpacePutRecord.Input` after validating JSON and ensuring `$type`.
    nonisolated public static func makePutRecordInput(
        space: SpaceRef,
        repoDID: String,
        collection: String,
        rkey: String,
        jsonText: String,
        validate: Bool? = nil
    ) throws -> ComAtprotoSpacePutRecord.Input {
        let trimmedCol = collection.trimmingCharacters(in: .whitespacesAndNewlines)
        let container = try validateRecordJSON(jsonText, collection: trimmedCol)
        let repo = try DID(didString: repoDID.trimmingCharacters(in: .whitespacesAndNewlines))
        let colNSID = try NSID(nsidString: trimmedCol)
        let recordKey = try RecordKey(keyString: rkey.trimmingCharacters(in: .whitespacesAndNewlines))
        return ComAtprotoSpacePutRecord.Input(
            space: space,
            repo: repo,
            collection: colNSID,
            rkey: recordKey,
            validate: validate,
            record: container
        )
    }

    /// Pure helper to construct `ComAtprotoSpaceDeleteRecord.Input`.
    nonisolated public static func makeDeleteRecordInput(
        space: SpaceRef,
        repoDID: String,
        collection: String,
        rkey: String
    ) throws -> ComAtprotoSpaceDeleteRecord.Input {
        let repo = try DID(didString: repoDID.trimmingCharacters(in: .whitespacesAndNewlines))
        let colNSID = try NSID(nsidString: collection.trimmingCharacters(in: .whitespacesAndNewlines))
        let recordKey = try RecordKey(keyString: rkey.trimmingCharacters(in: .whitespacesAndNewlines))
        return ComAtprotoSpaceDeleteRecord.Input(
            space: space,
            repo: repo,
            collection: colNSID,
            rkey: recordKey
        )
    }

    /// Uploads a blob via `com.atproto.repo.uploadBlob` on the user's PDS.
    nonisolated public static func performUploadBlob(
        data: Data,
        mimeType: String,
        account: AccountStore.Account,
        transport: (@Sendable (_ data: Data, _ mimeType: String) async throws -> (responseCode: Int, data: ComAtprotoRepoUploadBlob.Output?))? = nil
    ) async throws -> Blob {
        let execute = transport ?? { data, mimeType in
            try await account.client.com.atproto.repo.uploadBlob(data: data, mimeType: mimeType)
        }
        let (responseCode, output) = try await execute(data, mimeType)
        guard (200...299).contains(responseCode) else {
            throw ATProtoXRPCError(error: "UploadBlobFailed", message: "Failed with HTTP \(responseCode)", statusCode: responseCode)
        }
        guard let output else {
            throw ATProtoXRPCError(error: "EmptyResponse", message: "No response body from uploadBlob", statusCode: responseCode)
        }
        return output.blob
    }

    /// Formats a `Blob` into standard pretty-printed ATProto JSON.
    nonisolated public static func formatBlobRefJSON(blob: Blob) -> String {
        if let data = try? prettyJSONEncoder.encode(blob), let string = String(data: data, encoding: .utf8) {
            return string
        }
        if let link = blob.ref?.cid.description {
            return """
            {
              "$type": "blob",
              "mimeType": "\(blob.mimeType)",
              "ref": {
                "$link": "\(link)"
              },
              "size": \(blob.size)
            }
            """
        }
        return """
        {
          "$type": "blob",
          "mimeType": "\(blob.mimeType)",
          "size": \(blob.size)
        }
        """
    }

    public enum SpliceBlobError: LocalizedError, Equatable, Sendable {
        case noSelection

        public var errorDescription: String? {
            switch self {
            case .noSelection:
                return "Place cursor in the JSON editor where the blob reference should be inserted."
            }
        }
    }

    /// Splices a formatted blob descriptor JSON into the JSON text at the given range (cursor / selection)
    /// without reparsing or modifying the rest of the document structure.
    /// Throws if no replacement range is provided.
    nonisolated public static func spliceBlobRef(
        into jsonText: String,
        blob: Blob,
        replacementRange: Range<String.Index>?
    ) throws -> String {
        guard let range = replacementRange else {
            throw SpliceBlobError.noSelection
        }
        let blobJSON = formatBlobRefJSON(blob: blob)
        var text = jsonText
        text.replaceSubrange(range, with: blobJSON)
        return text
    }

    // MARK: - Pure Static Helpers

    nonisolated private static let prettyJSONEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    /// Formats an `ATProtocolUnknown` into a pretty-printed JSON string.
    nonisolated public static func formatPrettyJSON(from container: ATProtocolUnknown?) -> String {
        guard let container = container else { return "{}" }
        if let data = try? prettyJSONEncoder.encode(container),
           let string = String(data: data, encoding: .utf8) {
            return string
        }
        return "{}"
    }

    /// Extracts rich `BlobRefEntry` structures from a container where `$type` or type indicates blob.
    nonisolated public static func extractBlobEntries(from container: ATProtocolUnknown?) -> [BlobRefEntry] {
        extractBlobEntries(from: container, toData: { try $0.toData() }, onJSONFallback: nil)
    }

    nonisolated internal static func extractBlobEntries(
        from container: ATProtocolUnknown?,
        toData: (ATProtocolUnknown) throws -> ATProtoData,
        onJSONFallback: (() -> Void)?
    ) -> [BlobRefEntry] {
        guard let container = container else { return [] }
        var entries: [BlobRefEntry] = []

        func traverse(_ val: ATProtoData) {
            switch val {
            case .object(let dict):
                if let typeVal = dict["$type"], case .string(let typeStr) = typeVal, typeStr == "blob" {
                    var cidStr: String?
                    if let refVal = dict["ref"] {
                        if case .link(let link) = refVal {
                            cidStr = link.cid.description
                        } else if case .object(let refDict) = refVal,
                                  let linkVal = refDict["$link"],
                                  case .string(let str) = linkVal {
                            cidStr = str
                        }
                    }
                    var mime: String?
                    if let mimeVal = dict["mimeType"], case .string(let m) = mimeVal {
                        mime = m
                    }
                    var size: Int?
                    if let sizeVal = dict["size"] {
                        if case .integer(let s) = sizeVal {
                            size = s
                        }
                    }
                    if let cid = validatedCIDString(cidStr) {
                        entries.append(BlobRefEntry(cid: cid, mimeType: mime, size: size))
                    }
                }
                for child in dict.values {
                    traverse(child)
                }
            case .array(let arr):
                for item in arr {
                    traverse(item)
                }
            case .link:
                break
            default:
                break
            }
        }

        do {
            let data = try toData(container)
            traverse(data)
        } catch {
            onJSONFallback?()
            if let encoded = try? prettyJSONEncoder.encode(container),
               let jsonObject = try? JSONSerialization.jsonObject(with: encoded) {
                entries = extractBlobEntriesFromJSONObject(jsonObject)
            }
        }

        // Deduplicate entries by CID while preserving first encountered metadata
        var uniqueCIDs = Set<String>()
        var deduplicated: [BlobRefEntry] = []
        for entry in entries {
            if !uniqueCIDs.contains(entry.cid) {
                uniqueCIDs.insert(entry.cid)
                deduplicated.append(entry)
            }
        }
        return deduplicated
    }

    nonisolated private static func extractBlobEntriesFromJSONObject(_ object: Any) -> [BlobRefEntry] {
        var results: [BlobRefEntry] = []
        if let dict = object as? [String: Any] {
            if let type = dict["$type"] as? String, type == "blob" {
                var cidStr: String?
                if let ref = dict["ref"] as? [String: Any], let link = ref["$link"] as? String {
                    cidStr = link
                } else if let ref = dict["ref"] as? String {
                    cidStr = ref
                } else if let cid = dict["cid"] as? String {
                    cidStr = cid
                }
                let mime = dict["mimeType"] as? String
                let size = dict["size"] as? Int
                if let cid = validatedCIDString(cidStr) {
                    results.append(BlobRefEntry(cid: cid, mimeType: mime, size: size))
                }
            }
            for value in dict.values {
                results.append(contentsOf: extractBlobEntriesFromJSONObject(value))
            }
        } else if let array = object as? [Any] {
            for item in array {
                results.append(contentsOf: extractBlobEntriesFromJSONObject(item))
            }
        }
        return results
    }

    nonisolated private static func validatedCIDString(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty, let parsed = try? CID.parse(raw) else {
            return nil
        }
        return parsed.string
    }

    /// Extracts blob references (CIDs / links) from a JSON string or value container where `$type` or type indicates blob.
    nonisolated public static func extractBlobRefs(from container: ATProtocolUnknown?) -> [String] {
        return extractBlobEntries(from: container).map(\.cid)
    }

    /// Constructs the canonical record URI for a space record:
    /// `at:space/{spaceDid}/{spaceType}/{skey}/{authorDid}/{collection}/{rkey}`
    nonisolated public static func makeRecordURI(space: SpaceRef, repoDID: String, collection: String, rkey: String) -> String {
        if let uri = try? space.recordURI(authorDID: repoDID, collection: collection, recordKey: rkey) {
            return uri.uriString()
        }
        return "\(space.uriString())/\(repoDID)/\(collection)/\(rkey)"
    }

    nonisolated private static func makeRecordRow(
        space: SpaceRef,
        repoDID: String,
        collection: String,
        rkey: String,
        cid: String,
        value: ATProtocolUnknown?
    ) -> RecordRow {
        let uri = makeRecordURI(
            space: space,
            repoDID: repoDID,
            collection: collection,
            rkey: rkey
        )
        let json = formatPrettyJSON(from: value)
        let blobEntries = extractBlobEntries(from: value)

        return RecordRow(
            uri: uri,
            collection: collection,
            rkey: rkey,
            cid: cid,
            json: json,
            blobEntries: blobEntries
        )
    }

    /// Maps a `ComAtprotoSpaceListRecords.Record` to a UI `RecordRow`.
    nonisolated public static func mapRecordRow(
        from record: ComAtprotoSpaceListRecords.Record,
        space: SpaceRef,
        repoDID: String
    ) -> RecordRow {
        makeRecordRow(
            space: space,
            repoDID: repoDID,
            collection: record.collection.description,
            rkey: record.rkey.description,
            cid: record.cid.description,
            value: record.value
        )
    }

    /// Builds the full XRPC URL for `com.atproto.space.listRecords` on a member's PDS host.
    nonisolated public static func makeListRecordsURL(
        pdsHost: URL,
        space: SpaceRef,
        repoDID: String,
        collection: String? = nil,
        cursor: String? = nil,
        limit: Int? = nil
    ) -> URL? {
        guard var components = URLComponents(url: pdsHost, resolvingAgainstBaseURL: false) else {
            return nil
        }

        var path = components.path
        if path.hasSuffix("/") {
            path.removeLast()
        }
        path += "/xrpc/com.atproto.space.listRecords"
        components.path = path

        var queryItems = [
            URLQueryItem(name: "space", value: space.uriString()),
            URLQueryItem(name: "repo", value: repoDID)
        ]

        if let collection = collection, !collection.isEmpty {
            queryItems.append(URLQueryItem(name: "collection", value: collection))
        }
        if let cursor = cursor, !cursor.isEmpty {
            queryItems.append(URLQueryItem(name: "cursor", value: cursor))
        }
        if let limit = limit {
            queryItems.append(URLQueryItem(name: "limit", value: String(limit)))
        }

        components.queryItems = queryItems
        return components.url
    }

    /// Builds the full XRPC URL for `com.atproto.space.getLatestCommit` on a member's PDS host.
    nonisolated public static func makeGetLatestCommitURL(
        pdsHost: URL,
        space: SpaceRef,
        repoDID: String
    ) -> URL? {
        guard var components = URLComponents(url: pdsHost, resolvingAgainstBaseURL: false) else {
            return nil
        }

        var path = components.path
        if path.hasSuffix("/") {
            path.removeLast()
        }
        path += "/xrpc/com.atproto.space.getLatestCommit"
        components.path = path

        components.queryItems = [
            URLQueryItem(name: "space", value: space.uriString()),
            URLQueryItem(name: "repo", value: repoDID)
        ]

        return components.url
    }
    /// Builds the full XRPC URL for `com.atproto.space.getBlob` on a member's PDS host.
    nonisolated public static func makeGetBlobURL(
        pdsHost: URL,
        space: SpaceRef,
        repoDID: String,
        cid: String
    ) -> URL? {
        guard var components = URLComponents(url: pdsHost, resolvingAgainstBaseURL: false) else {
            return nil
        }

        var path = components.path
        if path.hasSuffix("/") {
            path.removeLast()
        }
        path += "/xrpc/com.atproto.space.getBlob"
        components.path = path

        components.queryItems = [
            URLQueryItem(name: "space", value: space.uriString()),
            URLQueryItem(name: "repo", value: repoDID),
            URLQueryItem(name: "cid", value: cid)
        ]

        return components.url
    }

    /// Verified blob payload and normalized HTTP `Content-Type` metadata (when returned by the PDS).
    public struct RecordBlobResult: Equatable, Sendable {
        public let data: Data
        public let contentType: String?
        public let verification: BlobVerificationResult

        public init(data: Data, contentType: String?, verification: BlobVerificationResult) {
            self.data = data
            self.contentType = contentType
            self.verification = verification
        }
    }

    /// Pure pipeline helper that decides and executes the own-vs-foreign repo path for blob retrieval,
    /// propagating verified HTTP `Content-Type` metadata when available from the PDS response:
    /// - Validates `cid` as a canonical raw CIDv1 SHA-256 before performing any network fetch
    /// - Own repo: uses `clientGetBlob`
    /// - Foreign repo: uses `resolveDIDToPDS` + MAC-verified `credentialGet`
    /// - Verifies returned bytes against `cid` via `BlobPayloadService.verify`
    nonisolated public static func getBlobWithMetadataPipeline(
        space: SpaceItem,
        repo: RepoEntry,
        cid: String,
        accountDID: String,
        clientGetBlob: @Sendable (_ cid: String) async throws -> (responseCode: Int, data: Data?, contentType: String?),
        resolveDIDToPDS: @Sendable (_ did: String) async throws -> URL,
        credentialGet: @Sendable (_ url: URL, _ space: SpaceRef) async throws -> (responseCode: Int, data: Data, contentType: String?)
    ) async throws -> RecordBlobResult {
        _ = try BlobPayloadService.extractRawSHA256Digest(from: cid)

        let isOwnRepo = (repo.did == accountDID)

        if isOwnRepo {
            let (responseCode, data, contentType) = try await clientGetBlob(cid)
            guard (200...299).contains(responseCode) else {
                if let data = data, let genericError = ATProtoErrorParser.parseGeneric(data: data, statusCode: responseCode) {
                    throw genericError
                }
                throw ATProtoXRPCError(
                    error: "GetBlobFailed_\(responseCode)",
                    message: "HTTP \(responseCode)",
                    statusCode: responseCode
                )
            }
            guard let data = data else {
                throw ATProtoXRPCError(
                    error: "EmptyResponse",
                    message: "No blob data returned",
                    statusCode: responseCode
                )
            }
            let verification = try BlobPayloadService.verify(data: data, expectedCID: cid)
            return RecordBlobResult(
                data: data,
                contentType: BlobPayloadService.normalizedMIMEType(contentType),
                verification: verification
            )
        } else {
            let pdsURL = try await resolveDIDToPDS(repo.did)
            guard let blobURL = makeGetBlobURL(
                pdsHost: pdsURL,
                space: space.ref,
                repoDID: repo.did,
                cid: cid
            ) else {
                throw SpaceHostResolutionError.invalidDID(repo.did)
            }
            let (responseCode, data, contentType) = try await credentialGet(blobURL, space.ref)
            guard (200...299).contains(responseCode) else {
                if let genericError = ATProtoErrorParser.parseGeneric(data: data, statusCode: responseCode) {
                    throw genericError
                }
                throw ATProtoXRPCError(
                    error: "GetBlobFailed_\(responseCode)",
                    message: "HTTP \(responseCode)",
                    statusCode: responseCode
                )
            }
            let verification = try BlobPayloadService.verify(data: data, expectedCID: cid)
            return RecordBlobResult(
                data: data,
                contentType: BlobPayloadService.normalizedMIMEType(contentType),
                verification: verification
            )
        }
    }

    /// Pure pipeline helper that decides and executes the own-vs-foreign repo path for blob retrieval:
    /// - Validates `cid` as a canonical raw CIDv1 SHA-256 before performing any network fetch
    /// - Own repo: uses `clientGetBlob`
    /// - Foreign repo: uses `resolveDIDToPDS` + MAC-verified `credentialGet`
    /// - Verifies returned bytes against `cid` via `BlobPayloadService.verify`
    nonisolated public static func getBlobPipeline(
        space: SpaceItem,
        repo: RepoEntry,
        cid: String,
        accountDID: String,
        clientGetBlob: @Sendable (_ cid: String) async throws -> (responseCode: Int, data: Data?),
        resolveDIDToPDS: @Sendable (_ did: String) async throws -> URL,
        credentialGet: @Sendable (_ url: URL, _ space: SpaceRef) async throws -> (responseCode: Int, data: Data)
    ) async throws -> Data {
        let result = try await getBlobWithMetadataPipeline(
            space: space,
            repo: repo,
            cid: cid,
            accountDID: accountDID,
            clientGetBlob: { blobCID in
                let (code, data) = try await clientGetBlob(blobCID)
                return (code, data, nil)
            },
            resolveDIDToPDS: resolveDIDToPDS,
            credentialGet: { url, spaceRef in
                let (code, data) = try await credentialGet(url, spaceRef)
                return (code, data, nil)
            }
        )
        return result.data
    }


    /// Pure pagination helper: repeatedly invokes `fetchPage` following `output.cursor` until nil,
    /// decoding `ComAtprotoSpaceListRecords.Output` and protecting against duplicate-cursor loops.
    nonisolated public static func fetchAllRecords(
        fetchPage: @Sendable (_ cursor: String?) async throws -> (responseCode: Int, data: Data)
    ) async throws -> [ComAtprotoSpaceListRecords.Record] {
        var allRecords: [ComAtprotoSpaceListRecords.Record] = []
        var nextCursor: String? = nil
        var seenCursors = Set<String>()

        while true {
            let (statusCode, data) = try await fetchPage(nextCursor)

            guard (200...299).contains(statusCode) else {
                if let genericError = ATProtoErrorParser.parseGeneric(data: data, statusCode: statusCode) {
                    throw genericError
                }
                throw ATProtoXRPCError(
                    error: "XRPCError_\(statusCode)",
                    message: "HTTP \(statusCode)",
                    statusCode: statusCode
                )
            }

            let output = try JSONDecoder().decode(ComAtprotoSpaceListRecords.Output.self, from: data)
            allRecords.append(contentsOf: output.records)

            guard let cursor = output.cursor, !cursor.isEmpty else {
                break
            }

            if seenCursors.contains(cursor) {
                break
            }
            seenCursors.insert(cursor)
            nextCursor = cursor
        }

        return allRecords
    }

    /// Pure pagination helper using generated client output type.
    nonisolated public static func fetchAllRecordsClient(
        fetchPage: @Sendable (_ cursor: String?) async throws -> (responseCode: Int, output: ComAtprotoSpaceListRecords.Output?)
    ) async throws -> [ComAtprotoSpaceListRecords.Record] {
        var allRecords: [ComAtprotoSpaceListRecords.Record] = []
        var nextCursor: String? = nil
        var seenCursors = Set<String>()

        while true {
            let (statusCode, output) = try await fetchPage(nextCursor)

            guard (200...299).contains(statusCode), let output = output else {
                throw ATProtoXRPCError(
                    error: "XRPCError_\(statusCode)",
                    message: "HTTP \(statusCode)",
                    statusCode: statusCode
                )
            }

            allRecords.append(contentsOf: output.records)

            guard let cursor = output.cursor, !cursor.isEmpty else {
                break
            }

            if seenCursors.contains(cursor) {
                break
            }
            seenCursors.insert(cursor)
            nextCursor = cursor
        }

        return allRecords
    }

    /// Classifies an error into specific UI error states.
    nonisolated public static func classifyError(_ error: Error) -> ErrorState {
        if let credError = error as? SpaceCredentialError {
            switch credError {
            case .spaceDeleted(_, let message):
                let msg = credError.errorDescription ?? message ?? "SpaceDeleted"
                return .tombstone(msg)
            case .authorizationRefused:
                return .authorizationRefused(credError.errorDescription ?? "You no longer have access to this space.")
            case .tokenRejected:
                return .tokenRejected(credError.errorDescription ?? "Delegation token rejected by host.")
            case .missingDelegationToken:
                return .reconsentNeeded(credError.errorDescription ?? "Missing delegation token")
            case .exchangeFailed, .invalidToken, .invalidResponse, .invalidKey, .invalidSpaceRef, .insecureURL:
                break
            }
        }

        let message: String
        let errorString: String

        if let xrpc = error as? ATProtoXRPCError {
            errorString = xrpc.error
            message = xrpc.errorDescription ?? xrpc.error
        } else if let localized = (error as? LocalizedError)?.errorDescription {
            errorString = ""
            message = localized
        } else {
            errorString = ""
            message = error.localizedDescription
        }

        let lowercasedMessage = message.lowercased()
        let lowercasedError = errorString.lowercased()

        if errorString == "RepoNotFound" || lowercasedError.contains("reponotfound") || lowercasedMessage.contains("reponotfound") {
            return .repoNotFound(message)
        }

        if let xrpc = error as? ATProtoXRPCError,
           xrpc.error == "SpaceDeleted", xrpc.statusCode == 400 {
            return .tombstone(message)
        }

        if lowercasedMessage.contains("rejected the delegation token as invalid") ||
            errorString == "InvalidDelegationToken" ||
            lowercasedError.contains("invaliddelegationtoken") ||
            lowercasedMessage.contains("invaliddelegationtoken") {
            return .tokenRejected(message)
        }

        if lowercasedMessage.contains("you no longer have access") ||
            errorString == "UserNotAuthorized" ||
            errorString == "AppNotAuthorized" ||
            errorString == "NotAuthorized" ||
            errorString == "AccessDenied" ||
            errorString == "Forbidden" ||
            errorString == "PermissionDenied" ||
            lowercasedError.contains("usernotauthorized") ||
            lowercasedError.contains("notauthorized") ||
            lowercasedError.contains("accessdenied") ||
            lowercasedMessage.contains("usernotauthorized") ||
            lowercasedMessage.contains("notauthorized") ||
            lowercasedMessage.contains("access denied") ||
            lowercasedMessage.contains("refused authorization") {
            return .authorizationRefused(message)
        }

        if errorString == "MissingScope" ||
            errorString == "InsufficientScope" ||
            errorString == "InvalidScope" ||
            errorString == "AuthError" ||
            lowercasedMessage.contains("missing scope") ||
            lowercasedMessage.contains("insufficient_scope") ||
            lowercasedMessage.contains("re-consent") ||
            lowercasedMessage.contains("reconsent") {
            return .reconsentNeeded(message)
        }

        return .general(message)
    }

    // MARK: - Pure Pipeline

    /// Pure pipeline helper that decides and executes the own-vs-foreign repo path with injected transports:
    /// - Own repo: uses `clientListRecords` + `clientGetLatestCommit`
    /// - Foreign repo: uses `resolveDIDToPDS` + MAC-verified `credentialGet`, then full STAR verification
    nonisolated public static func loadRecordsPipeline(
        space: SpaceItem,
        repo: RepoEntry,
        accountDID: String,
        clientListRecords: @Sendable (_ cursor: String?) async throws -> (responseCode: Int, output: ComAtprotoSpaceListRecords.Output?),
        clientGetLatestCommit: @Sendable () async throws -> (responseCode: Int, output: ComAtprotoSpaceGetLatestCommit.Output?),
        resolveDIDToPDS: @Sendable (_ did: String) async throws -> URL,
        credentialGet: @Sendable (_ url: URL, _ space: SpaceRef) async throws -> (responseCode: Int, data: Data)
    ) async throws -> (records: [ComAtprotoSpaceListRecords.Record], commit: (rev: String, hash: String)) {
        let isOwnRepo = (repo.did == accountDID)

        if isOwnRepo {
            async let recordsTask = fetchAllRecordsClient { cursor in
                try await clientListRecords(cursor)
            }
            async let commitTask: (rev: String, hash: String) = {
                let (responseCode, commitOutput) = try await clientGetLatestCommit()
                guard (200...299).contains(responseCode), let commitObj = commitOutput?.commit else {
                    throw ATProtoXRPCError(
                        error: "XRPCError_\(responseCode)",
                        message: "HTTP \(responseCode)",
                        statusCode: responseCode
                    )
                }
                let hashStr = commitObj.data.data.base64EncodedString()
                return (rev: commitObj.rev.description, hash: hashStr)
            }()

            let records = try await recordsTask
            let commit = try await commitTask
            return (records, commit)
        } else {
            let pdsURL = try await resolveDIDToPDS(repo.did)

            guard let requestURL = SpaceDetailModel.makeGetRepoURL(
                pdsHost: pdsURL, space: space.ref, repoDID: repo.did
            ) else {
                throw SpaceHostResolutionError.invalidDID(repo.did)
            }
            // The production credential transport verifies the request-bound MAC
            // before returning bytes. Validate the complete archive again here so
            // no record or commit escapes a failed digest/identity check.
            let (responseCode, data) = try await credentialGet(requestURL, space.ref)
            guard (200...299).contains(responseCode) else {
                if let parsed = ATProtoErrorParser.parseGeneric(data: data, statusCode: responseCode) {
                    throw parsed
                }
                throw ATProtoXRPCError(
                    error: "XRPCError_\(responseCode)", message: "HTTP \(responseCode)", statusCode: responseCode
                )
            }
            let snapshot = try SpaceSTAR.verify(archive: data, space: space.ref, repo: repo.did)
            let records = try snapshot.records.map { record in
                let path = record.path.split(separator: "/", omittingEmptySubsequences: false)
                guard path.count == 2 else { throw SpaceVerificationError.invalidRecord }
                return ComAtprotoSpaceListRecords.Record(
                    collection: try NSID(nsidString: String(path[0])),
                    rkey: try RecordKey(keyString: String(path[1])),
                    cid: CIDString(record.cid),
                    value: try ATProtocolUnknown.decodedFromDAGCBOR(record.bytes)
                )
            }
            return (records, (rev: snapshot.revision, hash: snapshot.data.base64EncodedString()))
        }
    }

    // MARK: - Load Action

    /// Internal injected load entry point for testing model state transitions and error handling.
    func load(
        space: SpaceItem,
        repo: RepoEntry,
        accountDID: String,
        clientListRecords: @Sendable @escaping (_ cursor: String?) async throws -> (responseCode: Int, output: ComAtprotoSpaceListRecords.Output?),
        clientGetLatestCommit: @Sendable @escaping () async throws -> (responseCode: Int, output: ComAtprotoSpaceGetLatestCommit.Output?),
        resolveDIDToPDS: @Sendable @escaping (_ did: String) async throws -> URL,
        credentialGet: @Sendable @escaping (_ url: URL, _ space: SpaceRef) async throws -> (responseCode: Int, data: Data),
        onInvalidateSpace: (@Sendable (SpaceRef) async -> Void)? = nil
    ) async {
        loadGeneration &+= 1
        mutationVersion &+= 1
        let generation = loadGeneration
        activeLoadGeneration = generation
        pendingLoadMutations = []
        isLoading = true
        error = nil
        errorState = nil
        rows = []
        commit = nil
        defer {
            if loadGeneration == generation {
                isLoading = false
                activeLoadGeneration = nil
                pendingLoadMutations = []
            }
        }

        do {
            let (fetchedRecords, fetchedCommit) = try await Self.loadRecordsPipeline(
                space: space,
                repo: repo,
                accountDID: accountDID,
                clientListRecords: clientListRecords,
                clientGetLatestCommit: clientGetLatestCommit,
                resolveDIDToPDS: resolveDIDToPDS,
                credentialGet: credentialGet
            )

            guard !Task.isCancelled, loadGeneration == generation else { return }

            let spaceRef = space.ref
            let repoDID = repo.did
            let initialSortOrder = self.sortOrder
            let sortBox = SortOrderBox(comparators: initialSortOrder)

            let mappingTask = Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                var mapped: [RecordRow] = []
                mapped.reserveCapacity(fetchedRecords.count)
                for record in fetchedRecords {
                    try Task.checkCancellation()
                    mapped.append(Self.mapRecordRow(from: record, space: spaceRef, repoDID: repoDID))
                }
                try Task.checkCancellation()
                mapped.sort(using: sortBox.comparators)
                return mapped
            }
            let mappedRows = try await withTaskCancellationHandler {
                try await mappingTask.value
            } onCancel: {
                mappingTask.cancel()
            }

            guard !Task.isCancelled, loadGeneration == generation else { return }

            let mutationsDuringLoad = pendingLoadMutations
            pendingLoadMutations = []

            if mutationsDuringLoad.isEmpty {
                self.rows = mappedRows
                self.commit = fetchedCommit
                if self.sortOrder != initialSortOrder {
                    self.applySorting()
                }
            } else {
                var reconciledRows = mappedRows
                for mutation in mutationsDuringLoad {
                    Self.applyMutation(mutation, to: &reconciledRows)
                }
                reconciledRows.sort(using: self.sortOrder)
                self.rows = reconciledRows
            }
            self.error = nil
            self.errorState = nil
        } catch is CancellationError {
            return
        } catch {
            if (error as? URLError)?.code == .cancelled || Task.isCancelled || loadGeneration != generation {
                return
            }
            if !pendingLoadMutations.isEmpty {
                return
            }
            let classified = Self.classifyError(error)
            self.errorState = classified
            self.error = classified.message
            self.rows = []
            self.commit = nil

            if case .tombstone = classified {
                if let onInvalidateSpace = onInvalidateSpace {
                    await onInvalidateSpace(space.ref)
                }
            }
        }
    }

    public func load(
        space: SpaceItem,
        repo: RepoEntry,
        account: AccountStore.Account,
        clientListRecords: (@Sendable (_ cursor: String?) async throws -> (responseCode: Int, output: ComAtprotoSpaceListRecords.Output?))? = nil,
        clientGetLatestCommit: (@Sendable () async throws -> (responseCode: Int, output: ComAtprotoSpaceGetLatestCommit.Output?))? = nil
    ) async {
        let listRecordsClosure: @Sendable (_ cursor: String?) async throws -> (responseCode: Int, output: ComAtprotoSpaceListRecords.Output?) = clientListRecords ?? { cursor in
            let repoDIDObj = try DID(didString: repo.did)
            let (responseCode, output) = try await account.client.com.atproto.space.listRecords(
                input: ComAtprotoSpaceListRecords.Parameters(
                    space: space.ref,
                    repo: repoDIDObj,
                    cursor: cursor
                )
            )
            return (responseCode, output)
        }

        let getCommitClosure: @Sendable () async throws -> (responseCode: Int, output: ComAtprotoSpaceGetLatestCommit.Output?) = clientGetLatestCommit ?? {
            let repoDIDObj = try DID(didString: repo.did)
            let (responseCode, output) = try await account.client.com.atproto.space.getLatestCommit(
                input: ComAtprotoSpaceGetLatestCommit.Parameters(
                    space: space.ref,
                    repo: repoDIDObj
                )
            )
            return (responseCode, output)
        }

        await load(
            space: space,
            repo: repo,
            accountDID: account.id,
            clientListRecords: listRecordsClosure,
            clientGetLatestCommit: getCommitClosure,
            resolveDIDToPDS: { did in
                try await account.client.resolveDIDToPDSURL(did: did)
            },
            credentialGet: SpaceDetailModel.foreignRepoArchiveGet(account.credentials),
            onInvalidateSpace: { spaceRef in
                await account.credentials.invalidate(spaceRef)
            }
        )
    }

    // MARK: - Mutation Actions

    @discardableResult
    public func createRecord(
        space: SpaceItem,
        repo: RepoEntry,
        collection: String,
        rkey: String?,
        jsonText: String,
        account: AccountStore.Account,
        transport: (@Sendable (_ input: ComAtprotoSpaceCreateRecord.Input) async throws -> (responseCode: Int, data: ComAtprotoSpaceCreateRecord.Output?))? = nil,
        clientListRecords: (@Sendable (_ cursor: String?) async throws -> (responseCode: Int, output: ComAtprotoSpaceListRecords.Output?))? = nil,
        clientGetLatestCommit: (@Sendable () async throws -> (responseCode: Int, output: ComAtprotoSpaceGetLatestCommit.Output?))? = nil
    ) async throws -> ComAtprotoSpaceCreateRecord.Output {
        let input = try Self.makeCreateRecordInput(
            space: space.ref,
            repoDID: account.id,
            collection: collection,
            rkey: rkey,
            jsonText: jsonText
        )
        let execute = transport ?? { input in
            try await account.client.com.atproto.space.createRecord(input: input)
        }
        let (responseCode, output) = try await execute(input)
        guard (200...299).contains(responseCode) else {
            throw ATProtoXRPCError(error: "CreateRecordFailed", message: "Failed with HTTP \(responseCode)", statusCode: responseCode)
        }
        guard let output else {
            throw ATProtoXRPCError(error: "EmptyResponse", message: "No response body", statusCode: responseCode)
        }
        let resolvedRKey: String?
        if let serverRKey = output.uri.recordKey, !serverRKey.isEmpty {
            resolvedRKey = serverRKey
        } else if let requestedRKey = input.rkey?.description, !requestedRKey.isEmpty {
            resolvedRKey = requestedRKey
        } else {
            resolvedRKey = nil
        }
        let resolvedCollection = input.collection.description
        let resolvedCID = output.cid.description
        if let resolvedRKey, !resolvedCollection.isEmpty, !resolvedCID.isEmpty {
            let row = Self.makeRecordRow(
                space: space.ref,
                repoDID: repo.did,
                collection: resolvedCollection,
                rkey: resolvedRKey,
                cid: resolvedCID,
                value: input.record
            )
            let version = applyIncrementalMutation(.upsert(row))
            await refreshLatestCommit(
                space: space,
                repo: repo,
                account: account,
                expectedVersion: version,
                hasInjectedTransport: transport != nil,
                clientGetLatestCommit: clientGetLatestCommit
            )
        } else {
            await load(
                space: space,
                repo: repo,
                account: account,
                clientListRecords: clientListRecords,
                clientGetLatestCommit: clientGetLatestCommit
            )
        }
        return output
    }

    @discardableResult
    public func putRecord(
        space: SpaceItem,
        repo: RepoEntry,
        collection: String,
        rkey: String,
        jsonText: String,
        account: AccountStore.Account,
        transport: (@Sendable (_ input: ComAtprotoSpacePutRecord.Input) async throws -> (responseCode: Int, data: ComAtprotoSpacePutRecord.Output?))? = nil,
        clientListRecords: (@Sendable (_ cursor: String?) async throws -> (responseCode: Int, output: ComAtprotoSpaceListRecords.Output?))? = nil,
        clientGetLatestCommit: (@Sendable () async throws -> (responseCode: Int, output: ComAtprotoSpaceGetLatestCommit.Output?))? = nil
    ) async throws -> ComAtprotoSpacePutRecord.Output {
        let input = try Self.makePutRecordInput(
            space: space.ref,
            repoDID: account.id,
            collection: collection,
            rkey: rkey,
            jsonText: jsonText
        )
        let execute = transport ?? { input in
            try await account.client.com.atproto.space.putRecord(input: input)
        }
        let (responseCode, output) = try await execute(input)
        guard (200...299).contains(responseCode) else {
            throw ATProtoXRPCError(error: "PutRecordFailed", message: "Failed with HTTP \(responseCode)", statusCode: responseCode)
        }
        guard let output else {
            throw ATProtoXRPCError(error: "EmptyResponse", message: "No response body", statusCode: responseCode)
        }
        let resolvedRKey: String
        if let serverRKey = output.uri.recordKey, !serverRKey.isEmpty {
            resolvedRKey = serverRKey
        } else {
            resolvedRKey = input.rkey.description
        }
        let resolvedCollection = input.collection.description
        let resolvedCID = output.cid.description
        if !resolvedRKey.isEmpty, !resolvedCollection.isEmpty, !resolvedCID.isEmpty {
            let row = Self.makeRecordRow(
                space: space.ref,
                repoDID: repo.did,
                collection: resolvedCollection,
                rkey: resolvedRKey,
                cid: resolvedCID,
                value: input.record
            )
            let version = applyIncrementalMutation(.upsert(row))
            await refreshLatestCommit(
                space: space,
                repo: repo,
                account: account,
                expectedVersion: version,
                hasInjectedTransport: transport != nil,
                clientGetLatestCommit: clientGetLatestCommit
            )
        } else {
            await load(
                space: space,
                repo: repo,
                account: account,
                clientListRecords: clientListRecords,
                clientGetLatestCommit: clientGetLatestCommit
            )
        }
        return output
    }

    @discardableResult
    public func deleteRecord(
        space: SpaceItem,
        repo: RepoEntry,
        collection: String,
        rkey: String,
        account: AccountStore.Account,
        transport: (@Sendable (_ input: ComAtprotoSpaceDeleteRecord.Input) async throws -> (responseCode: Int, data: ComAtprotoSpaceDeleteRecord.Output?))? = nil,
        clientListRecords: (@Sendable (_ cursor: String?) async throws -> (responseCode: Int, output: ComAtprotoSpaceListRecords.Output?))? = nil,
        clientGetLatestCommit: (@Sendable () async throws -> (responseCode: Int, output: ComAtprotoSpaceGetLatestCommit.Output?))? = nil
    ) async throws -> ComAtprotoSpaceDeleteRecord.Output {
        let input = try Self.makeDeleteRecordInput(
            space: space.ref,
            repoDID: repo.did,
            collection: collection,
            rkey: rkey
        )
        let execute = transport ?? { input in
            try await account.client.com.atproto.space.deleteRecord(input: input)
        }
        let (responseCode, output) = try await execute(input)
        guard (200...299).contains(responseCode) else {
            throw ATProtoXRPCError(error: "DeleteRecordFailed", message: "Failed with HTTP \(responseCode)", statusCode: responseCode)
        }
        guard let output else {
            throw ATProtoXRPCError(error: "EmptyResponse", message: "No response body", statusCode: responseCode)
        }
        let resolvedCollection = input.collection.description
        let resolvedRKey = input.rkey.description
        let targetURI = Self.makeRecordURI(
            space: space.ref,
            repoDID: repo.did,
            collection: resolvedCollection,
            rkey: resolvedRKey
        )
        let version = applyIncrementalMutation(
            .remove(uri: targetURI, collection: resolvedCollection, rkey: resolvedRKey)
        )
        await refreshLatestCommit(
            space: space,
            repo: repo,
            account: account,
            expectedVersion: version,
            hasInjectedTransport: transport != nil,
            clientGetLatestCommit: clientGetLatestCommit
        )
        return output
    }

    public func uploadBlob(
        data: Data,
        mimeType: String,
        account: AccountStore.Account,
        transport: (@Sendable (_ data: Data, _ mimeType: String) async throws -> (responseCode: Int, data: ComAtprotoRepoUploadBlob.Output?))? = nil
    ) async throws -> Blob {
        return try await Self.performUploadBlob(
            data: data,
            mimeType: mimeType,
            account: account,
            transport: transport
        )
    }
    /// Largest Space blob downloaded, from the user's own repo or a member's.
    /// Petrel stops responses at 10 MiB unless the caller raises the limit.
    /// Upstream bounds a Space blob only by the uploading PDS's upload limit
    /// (5 MiB by default, configurable) and Swan accepts 256 MiB; this covers
    /// raised limits while bounding one in-memory download.
    nonisolated static let spaceBlobLimit = SpaceSTAR.defaultMaximumArchiveBytes

    public func getBlobWithMetadata(
        space: SpaceItem,
        repo: RepoEntry,
        cid: String,
        account: AccountStore.Account,
        clientGetBlob: (@Sendable (_ cid: String) async throws -> (responseCode: Int, data: Data?, contentType: String?))? = nil
    ) async throws -> RecordBlobResult {
        let executeClientGetBlob: @Sendable (_ cid: String) async throws -> (responseCode: Int, data: Data?, contentType: String?) = clientGetBlob ?? { blobCID in
            let repoDIDObj = try DID(didString: repo.did)
            let cidObj = CIDString(try CID.parse(blobCID))
            let limits = NetworkResponseLimits(maximumWireBytes: Self.spaceBlobLimit, maximumDecodedBytes: Self.spaceBlobLimit)
            let (responseCode, output) = try await NetworkService.withResponseLimits(limits) {
                try await account.client.com.atproto.space.getBlob(
                    input: ComAtprotoSpaceGetBlob.Parameters(
                        space: space.ref,
                        repo: repoDIDObj,
                        cid: cidObj
                    )
                )
            }
            return (responseCode, output?.data, nil)
        }

        return try await Self.getBlobWithMetadataPipeline(
            space: space,
            repo: repo,
            cid: cid,
            accountDID: account.id,
            clientGetBlob: executeClientGetBlob,
            resolveDIDToPDS: { did in
                try await account.client.resolveDIDToPDSURL(did: did)
            },
            credentialGet: { url, spaceRef in
                let (data, response) = try await account.credentials.get(
                    url: url,
                    space: spaceRef,
                    maximumBlobBytes: Self.spaceBlobLimit
                )
                return (
                    response.statusCode,
                    data,
                    response.value(forHTTPHeaderField: "Content-Type")
                )
            }
        )
    }

    public func getBlob(
        space: SpaceItem,
        repo: RepoEntry,
        cid: String,
        account: AccountStore.Account,
        clientGetBlob: (@Sendable (_ cid: String) async throws -> (responseCode: Int, data: Data?))? = nil
    ) async throws -> Data {
        let wrappedClientGetBlob: (@Sendable (_ cid: String) async throws -> (responseCode: Int, data: Data?, contentType: String?))?
        if let handler = clientGetBlob {
            wrappedClientGetBlob = { @Sendable (blobCID: String) async throws -> (responseCode: Int, data: Data?, contentType: String?) in
                let (code, data) = try await handler(blobCID)
                return (responseCode: code, data: data, contentType: nil)
            }
        } else {
            wrappedClientGetBlob = nil
        }
        let result = try await getBlobWithMetadata(
            space: space,
            repo: repo,
            cid: cid,
            account: account,
            clientGetBlob: wrappedClientGetBlob
        )
        return result.data
    }
}
