import Foundation
import UniformTypeIdentifiers

public extension BlobDescriptor {
    var suggestedFilename: String {
        guard let mimeType,
              let contentType = UTType(mimeType: mimeType),
              let filenameExtension = contentType.preferredFilenameExtension else {
            return locator.cid
        }
        return "\(locator.cid).\(filenameExtension)"
    }

    var displayMIMEType: String { mimeType ?? "Unknown" }

    var ownerDID: String {
        switch locator.scope {
        case .publicRepository(let did, _): did
        case .permissionedSpace(_, let writerDID, _): writerDID
        }
    }

    var dataPlaneLabel: String {
        switch locator.scope {
        case .publicRepository: "Public Repository"
        case .permissionedSpace: "Permissioned Space"
        }
    }

    var verificationLabel: String {
        switch verification {
        case .notVerified: "Not Verified"
        case .hashVerified: "Hash Verified"
        case .failed: "Verification Failed"
        }
    }

    var fileSymbolName: String {
        guard let mimeType, let type = UTType(mimeType: mimeType) else { return "doc" }
        if type.conforms(to: .image) { return "photo" }
        if type.conforms(to: .movie) { return "film" }
        if type.conforms(to: .audio) { return "waveform" }
        if type.conforms(to: .pdf) { return "doc.richtext" }
        if type.conforms(to: .archive) { return "archivebox" }
        if type.conforms(to: .text) { return "doc.text" }
        return "doc"
    }
}

public struct BlobTableItem: Identifiable, Hashable, Sendable {
    public let blob: BlobDescriptor
    public let suggestedFilename: String
    public var id: String { blob.id }
    public var reference: ResourceReference { .blob(blob.locator) }

    public init(blob: BlobDescriptor) {
        self.blob = blob
        self.suggestedFilename = blob.suggestedFilename
    }

    public var cid: String { blob.locator.cid }
    public var mimeType: String { blob.displayMIMEType }
    public var sizeSortValue: Int { blob.declaredSize ?? .max }
    public var referenceCount: Int { blob.referenceCount }
    public var verification: String { blob.verificationLabel }

    public var declaredSizeLabel: String {
        guard let size = blob.declaredSize else { return "Unknown" }
        return ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
    }

    /// A public record can omit the size or disagree with the verified bytes.
    /// Keep the declared-size column and its sort key independent of downloads.
    func verifiedSizeLabel(_ count: Int64?) -> String? {
        guard case .hashVerified = blob.verification, let count, count >= 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    func compactDetails(verifiedSize: Int64? = nil) -> String {
        if let size = verifiedSizeLabel(verifiedSize) {
            let type = blob.mimeType ?? "Unknown type"
            return "\(type) · \(size) · \(verification)"
        }
        let details = blob.mimeType == nil && blob.declaredSize == nil
            ? "Type and size unknown" : "\(mimeType) · \(declaredSizeLabel)"
        return "\(details) · \(verification)"
    }

    var referenceSummary: String {
        if !blob.referenceIndexComplete { return referenceCount == 0 ? "Not scanned" : referenceCountLabel }
        return referenceCount == 1 ? "1 reference" : "\(referenceCount) references"
    }

    public var referenceCountLabel: String {
        if blob.referenceIndexComplete {
            return "\(blob.referenceCount) found · scan complete"
        }
        return "\(blob.referenceCount) found · scan incomplete"
    }
}

public enum BlobBrowserSurfaceState: Equatable, Sendable {
    case rows([BlobTableItem])
    case emptyInventory
    case noMatches
    case unsupportedTokens([SearchToken])
}

/// A file type can become searchable either when the next page arrives or when a
/// reference scan supplies the metadata. An empty result is only final after both.
enum BlobSearchCoverage: Equatable {
    case stale, morePages, needsReferences, complete

    init(snapshot: BlobInventorySnapshot, stale: Bool) {
        if stale { self = .stale }
        else if !snapshot.blobEnumerationComplete { self = .morePages }
        else if !snapshot.referenceScanComplete && !snapshot.blobs.isEmpty { self = .needsReferences }
        else { self = .complete }
    }

    var title: String {
        switch self {
        case .stale: "No matches in the previous list"
        case .morePages: "No matches in the files loaded so far"
        case .needsReferences: "No matches in the available file details"
        case .complete: "No files match this search"
        }
    }

    var guidance: String {
        switch self {
        case .stale: "Retry the refresh to search the latest files."
        case .morePages: "Load more files to keep searching. Your search will stay in place."
        case .needsReferences: "Scan public records to look up file types and sizes without downloading file contents."
        case .complete: "Try another file name, content ID or file type."
        }
    }
}

extension BlobBrowserSurfaceState {
    var visibleCount: Int {
        if case .rows(let items) = self { return items.count }
        return 0
    }
}

public enum BlobBrowserPresentation {
    public static func surface(blobs: [BlobDescriptor], query: SearchQuery) -> BlobBrowserSurfaceState {
        let unsupported = query.unsupportedTokens(for: .publicBlob)
        if !unsupported.isEmpty { return .unsupportedTokens(unsupported) }
        if blobs.isEmpty { return .emptyInventory }
        let matches = blobs.filter { query.matches(blob: $0) }.map(BlobTableItem.init)
        return matches.isEmpty ? .noMatches : .rows(matches)
    }

    /// An action must cover the entire selection or do nothing if the list changed.
    static func inspectionSelection(
        ids: Set<BlobTableItem.ID>,
        rows: [BlobTableItem],
        scope: RepositoryScope
    ) -> Set<ResourceReference> {
        let references = updatedSelection(
            currentSelectedReferences: [:], repositoryScope: scope,
            visibleItems: rows, newSelectedIDs: ids
        )
        return references.count == ids.count ? references : []
    }

    public static func updatedSelection(
        currentSelectedReferences: [String: ResourceReference],
        repositoryScope: RepositoryScope,
        visibleItems: [BlobTableItem],
        newSelectedIDs: Set<BlobTableItem.ID>
    ) -> Set<ResourceReference> {
        let byID = Dictionary(uniqueKeysWithValues: visibleItems.map { ($0.id, $0.reference) })
        return Set(newSelectedIDs.compactMap { id in
            guard let reference = byID[id],
                  case .blob(let locator) = reference,
                  locator.scope == repositoryScope else { return nil }
            return reference
        })
    }

    public static func prunedSelection(
        currentSelectedReferences: [String: ResourceReference],
        repositoryScope: RepositoryScope,
        refreshedBlobs: [BlobDescriptor]
    ) -> Set<ResourceReference> {
        let fresh = Set(refreshedBlobs.map { ResourceReference.blob($0.locator) })
        return Set(currentSelectedReferences.values.filter { reference in
            guard case .blob(let locator) = reference,
                  locator.scope == repositoryScope else { return false }
            return fresh.contains(reference)
        })
    }
}

public extension Array where Element == BlobTableItem {
    func sorted(by sort: BrowserSort) -> [BlobTableItem] {
        sorted { lhs, rhs in
            let comparison: ComparisonResult
            switch sort.field.lowercased() {
            case "cid":
                comparison = lhs.blob.locator.cid.localizedStandardCompare(rhs.blob.locator.cid)
            case "mime", "mime type":
                comparison = lhs.blob.displayMIMEType.localizedStandardCompare(rhs.blob.displayMIMEType)
            case "size":
                comparison = compareOptional(lhs.blob.declaredSize, rhs.blob.declaredSize)
            case "references", "reference count":
                comparison = compare(lhs.blob.referenceCount, rhs.blob.referenceCount)
            case "verification":
                comparison = lhs.blob.verificationLabel.localizedStandardCompare(rhs.blob.verificationLabel)
            default:
                comparison = lhs.suggestedFilename.localizedStandardCompare(rhs.suggestedFilename)
            }
            if comparison == .orderedSame { return lhs.blob.locator.cid < rhs.blob.locator.cid }
            return sort.ascending ? comparison == .orderedAscending : comparison == .orderedDescending
        }
    }

    private func compare(_ lhs: Int, _ rhs: Int) -> ComparisonResult {
        lhs == rhs ? .orderedSame : (lhs < rhs ? .orderedAscending : .orderedDescending)
    }

    private func compareOptional(_ lhs: Int?, _ rhs: Int?) -> ComparisonResult {
        switch (lhs, rhs) {
        case (.some(let lhs), .some(let rhs)): compare(lhs, rhs)
        case (.some, .none): .orderedAscending
        case (.none, .some): .orderedDescending
        case (.none, .none): .orderedSame
        }
    }
}
