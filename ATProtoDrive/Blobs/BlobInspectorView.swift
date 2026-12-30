import AppKit
import ImageIO
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// A preview and a save can finish in either order. Keep the save result
/// separate, even when the preview changes the same file’s verification state.
enum BlobDownloadFeedback: Equatable {
    case tracking(UUID)
    case saving
    case saved(String)
    case cancelled
    case failed(String)
    case cleared

    /// Cancellation is visible in Activity before the network task unwinds.
    /// Never infer success, failure or cancellation solely from a missing row.
    @MainActor
    func resolved(in queue: TransferQueue?) -> Self {
        guard case .tracking(let id) = self else { return self }
        guard let job = queue?.job(id: id) ?? queue?.terminalResult(for: id) else { return .cleared }
        switch job.state {
        case .completed:
            guard let file = job.destinationURL else { return .cleared }
            return .saved(file.lastPathComponent)
        case .cancelled: return .cancelled
        case .failed: return .failed(job.errorMessage ?? "Try again.")
        case .interrupted: return .failed(job.errorMessage ?? "The transfer was interrupted.")
        default: return self
        }
    }

    var message: String {
        switch self {
        case .tracking: "Download in progress. See Activity for details."
        case .saving: "Downloading…"
        case .saved(let name): "Saved and verified at \(name)."
        case .cancelled: "Download cancelled."
        case .failed(let reason): "Download failed: \(reason)"
        case .cleared: "Download history cleared. Check the destination before downloading again."
        }
    }

    var symbol: String {
        switch self {
        case .tracking, .saving: "arrow.down.circle"
        case .saved: "checkmark.circle.fill"
        case .cancelled: "xmark.circle"
        case .failed: "exclamationmark.triangle.fill"
        case .cleared: "info.circle"
        }
    }
}

private actor BlobVerificationCapture {
    private var result: BlobVerificationResult?

    func set(_ value: BlobVerificationResult) {
        result = value
    }

    func get() -> BlobVerificationResult? {
        result
    }
}

@MainActor
enum BlobSavePanelHelper {
    static func presentSavePanel(
        suggestedFilename: String,
        mimeType: String?
    ) async -> URL? {
        let panel = NSSavePanel()
        panel.title = "Download File"
        panel.nameFieldStringValue = suggestedFilename
        panel.canCreateDirectories = true
        if let ext = BlobPayloadService.fileExtension(forMIMEType: mimeType),
           let contentType = UTType(filenameExtension: ext) {
            panel.allowedContentTypes = [contentType]
        }

        return await withCheckedContinuation { continuation in
            if let window = NSApplication.shared.keyWindow ?? NSApplication.shared.mainWindow {
                panel.beginSheetModal(for: window) { response in
                    continuation.resume(returning: response == .OK ? panel.url : nil)
                }
            } else {
                panel.begin { response in
                    continuation.resume(returning: response == .OK ? panel.url : nil)
                }
            }
        }
    }
}

/// Page occurrences, not just records. One record can use a file in several fields.
struct BlobReferencePage {
    let rows: ArraySlice<BlobReferenceOccurrence>
    let summary: String
    let previous: Int?
    let next: Int?

    init(_ references: [BlobReferenceOccurrence], complete: Bool, start: Int) {
        let count = references.count
        let limit = 3
        let lower = references.indices.contains(start) ? start : 0
        let upper = min(count, lower + limit)
        rows = references[lower..<upper]
        previous = lower > 0 ? max(0, lower - limit) : nil
        next = upper < count ? upper : nil
        if count == 0 {
            summary = complete ? "No references found." : "Scan references to find records that use this file."
        } else {
            let span = upper == lower + 1 ? "\(upper)" : "\(lower + 1)–\(upper)"
            let range = count > limit ? "\(span) of \(count)" : "\(count) found"
            summary = complete ? range : "\(range) · Scan incomplete"
        }
    }

    static func title(for record: RecordLocator) -> String {
        let collection = KnownCollectionNames.title(for: record.collection) ?? record.collection
        return "\(collection) · \(record.rkey)"
    }
}

public struct BlobInspectorView: View {
    public let blob: BlobDescriptor
    public let references: [BlobReferenceOccurrence]
    public let onOpenRecord: ((RecordLocator) -> Void)?

    private let payloadService: BlobPayloadService
    @Environment(BrowserSession.self) private var session: BrowserSession?
    @Environment(BlobInventoryStore.self) private var inventory: BlobInventoryStore?
    @Environment(TransferQueue.self) private var transferQueue: TransferQueue?

    @State private var previewID: UUID?
    @State private var previewTask: Task<Void, Never>?
    private var isLoadingPreview: Bool {
        guard let previewID else { return false }
        return session == nil || session?.publicFilePreview.pendingInspector == previewID
    }
    @State private var isDownloading = false
    @State private var downloadFeedback: BlobDownloadFeedback?
    // A task captures a value copy of the old view. A second look at A after
    // switching to B must not inherit A's outstanding panel or error.
    @State private var inspectionID = UUID()
    @State private var standalonePreviewURL: URL?
    @State private var previewResult: BlobPreviewResult?
    @State private var previewImage: NSImage?
    @State private var verifiedState: BlobVerificationState?
    @State private var verifiedByteCount: Int64?
    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var copiedField: String?
    @State private var referenceStart = 0

    public init(
        blob: BlobDescriptor,
        references: [BlobReferenceOccurrence],
        payloadService: BlobPayloadService = BlobPayloadService(),
        onOpenRecord: ((RecordLocator) -> Void)? = nil
    ) {
        self.blob = blob
        self.references = references.sorted {
            ($0.record.uri, $0.jsonPointer) < ($1.record.uri, $1.jsonPointer)
        }
        self.payloadService = payloadService
        self.onOpenRecord = onOpenRecord
    }

    private var isPublicBlob: Bool {
        if case .publicRepository = blob.locator.scope {
            return true
        }
        return false
    }

    private var isActiveDownloadOnly: Bool {
        BlobPayloadService.isKnownDownloadOnlyFormat(mimeType: blob.mimeType)
    }

    private var effectiveVerification: BlobVerificationState {
        inventory == nil ? (verifiedState ?? blob.verification) : blob.verification
    }

    private var effectiveByteCount: Int64? {
        if let inventory { return inventory.verifiedSize(for: blob.locator) }
        return verifiedByteCount
    }

    private var effectiveVerificationLabel: String {
        switch effectiveVerification {
        case .notVerified:
            "Not Verified"
        case .hashVerified:
            "Hash Verified"
        case .failed:
            "Verification Failed"
        }
    }

    public var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                inlinePreviewStage
                fileHeader
                if let session, session.filteredInspectorFile == blob.locator {
                    HStack {
                        Text(session.searchQuery.matches(blob: blob) ? "File matches again" : "Hidden by verification filter")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Reveal") { session.revealInspectorFile(blob) }
                            .controlSize(.small)
                            .help("Show this file in the list by removing the verification filter")
                    }
                }
                actionBar

                if let feedback = downloadFeedback?.resolved(in: transferQueue) {
                    downloadFeedbackBanner(feedback)
                }

                if isLoadingPreview || previewResult != nil || errorMessage != nil || statusMessage != nil {
                    hairlineDivider
                    previewStatusSection
                }

                hairlineDivider
                inspectorSection("Details") {
                    metadataRow("MIME Type", blob.displayMIMEType)
                    tabularRow("Declared Size", BlobTableItem(blob: blob).declaredSizeLabel)
                    if let verifiedByteCount = effectiveByteCount {
                        tabularRow(
                            "Verified Size",
                            ByteCountFormatter.string(fromByteCount: verifiedByteCount, countStyle: .file)
                        )
                    }
                    tabularRow("References", "\(references.count)")
                    tabularRow("Availability", availabilityLabel)
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("Verification")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        verificationBadge
                    }
                    if case .hashVerified(let sha256) = effectiveVerification {
                        copyableMetadataRow("SHA-256", sha256, fieldKey: "sha256", lines: 2)
                        note("Downloaded bytes matched the CIDv1 SHA-256 digest.")
                    } else if case .failed(let reason) = effectiveVerification {
                        note("Verification failed: \(reason)")
                    } else {
                        note("Metadata is derived from public records. File bytes have not been downloaded or verified.")
                    }
                }

                hairlineDivider
                inspectorSection("Identity & Access") {
                    copyableMetadataRow("CID", blob.locator.cid, fieldKey: "cid", lines: 3)
                    copyableMetadataRow("Owner DID", blob.ownerDID, fieldKey: "did", lines: 2)
                    if case .publicRepository(_, let pdsURL) = blob.locator.scope {
                        metadataRow("PDS", pdsURL.absoluteString, lines: 2)
                    }
                    tabularRow("Classification", isPublicBlob ? "Public Repository" : blob.dataPlaneLabel)
                    note(
                        isPublicBlob
                            ? "Listed by a public AT Protocol repository and fetched anonymously without credentials."
                            : "Belongs to a permissioned Space and never falls back to anonymous public sync endpoints."
                    )
                }

                hairlineDivider
                referenceSection
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DriveTheme.workspaceCanvas)
        .background {
            Color.clear.quickLookPreview($standalonePreviewURL)
        }
        .onDisappear { resetTransientState() }
        .onChange(of: blob.id) { _, _ in
            resetTransientState()
            referenceStart = 0
        }
        .onChange(of: references) { referenceStart = 0 }
        .onChange(of: effectiveVerification) { _, state in
            if case .failed = state {
                standalonePreviewURL = nil
                previewImage = nil
                previewResult = nil
                verifiedByteCount = nil
                statusMessage = nil
            } else if case .hashVerified = state {
                errorMessage = nil
            }
        }
    }

    @ViewBuilder
    private var inlinePreviewStage: some View {
        let stage = ZStack(alignment: .topTrailing) {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(DriveTheme.elevatedControlFill)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 112, maxHeight: 220)
                .overlay {
                    if let previewImage {
                        Image(nsImage: previewImage)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: .infinity, maxHeight: 204)
                            .clipShape(RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous))
                            .padding(8)
                    } else if PublicBlobThumbnailCache.supportsThumbnail(for: blob) {
                        PublicBlobThumbnailView(
                            blob: blob,
                            payloadService: payloadService,
                            maxHeight: 204,
                            symbolFont: .system(size: 36, weight: .regular)
                        )
                        .padding(8)
                    } else {
                        Image(systemName: blob.fileSymbolName)
                            .font(.system(size: 36, weight: .regular))
                            .foregroundStyle(.secondary)
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
                )

            if case .hashVerified = effectiveVerification {
                Image(systemName: "checkmark.shield.fill")
                    .font(.callout)
                    .foregroundStyle(DriveTheme.encryptedGreen)
                    .padding(8)
                    .help("CIDv1 SHA-256 verified")
            }
        }

        if isPublicBlob {
            stage
                .draggable(PublicBlobDragItem(blob: blob, payloadService: payloadService))
                .help("Drag to Finder to export verified file")
        } else {
            stage
        }
    }

    private var hairlineDivider: some View {
        Rectangle()
            .fill(DriveTheme.hairlineDivider)
            .frame(height: 1)
            .accessibilityHidden(true)
    }

    private func downloadFeedbackBanner(_ feedback: BlobDownloadFeedback) -> some View {
        let tint: Color = switch feedback {
        case .saved: DriveTheme.encryptedGreen
        case .failed: DriveTheme.destructiveRed
        case .tracking, .saving: DriveTheme.systemAccent
        case .cancelled, .cleared: .secondary
        }
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: feedback.symbol)
                .font(.callout)
                .foregroundStyle(tint)
            Text(feedback.message)
                .font(.caption)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(
            DriveTheme.subtleSurfaceFill,
            in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.card, style: .continuous)
                .strokeBorder(tint.opacity(0.28), lineWidth: 1)
        )
    }

    private var fileHeader: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(blob.suggestedFilename)
                .font(.headline)
                .lineLimit(3)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                Text(blob.displayMIMEType)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let size = effectiveByteCount {
                    Text("·")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                } else if blob.declaredSize != nil {
                    Text("·")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Text(BlobTableItem(blob: blob).declaredSizeLabel)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var actionBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    previewBlob()
                } label: {
                    Label(isLoadingPreview ? "Verifying…" : "Preview", systemImage: "eye")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!isPublicBlob || isLoadingPreview || isActiveDownloadOnly)
                .help("Verify this file and preview it inline or in Quick Look")

                Button {
                    downloadBlob()
                } label: {
                    Label("Download…", systemImage: "arrow.down.circle")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!isPublicBlob || isDownloading)

                Button {
                    copyValue(blob.locator.cid, fieldKey: "cid")
                } label: {
                    Label(copiedField == "cid" ? "Copied" : "Copy CID", systemImage: copiedField == "cid" ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if isActiveDownloadOnly {
                note("Non-previewable or active formats are download-only and cannot be previewed directly.")
            }
        }
    }

    private var previewStatusSection: some View {
        inspectorSection("Preview & Integrity") {
            if isLoadingPreview {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Fetching and verifying CIDv1 SHA-256…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            if let previewResult {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.shield.fill")
                        .foregroundStyle(.green)
                    Text("CIDv1 SHA-256 verified")
                        .font(.caption.weight(.medium))
                }

                HStack(spacing: 8) {
                    Button {
                        standalonePreviewURL = previewResult.fileURL
                    } label: {
                        Label("Quick Look", systemImage: "eye")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Menu {
                        Button("Open Externally", systemImage: "arrow.up.forward.app") {
                            NSWorkspace.shared.open(previewResult.fileURL)
                        }
                        Button("Reveal in Finder", systemImage: "folder") {
                            NSWorkspace.shared.activateFileViewerSelecting([previewResult.fileURL])
                        }
                    } label: {
                        Label("More", systemImage: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            }

            if let statusMessage {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.caption)
                    Text(statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let errorMessage {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .font(.caption)
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder
    private var verificationBadge: some View {
        switch effectiveVerification {
        case .hashVerified:
            Label("Hash Verified", systemImage: "checkmark.shield.fill")
                .font(.caption.weight(.medium))
                .foregroundStyle(.green)
        case .failed:
            Label("Verification Failed", systemImage: "exclamationmark.triangle.fill")
                .font(.caption.weight(.medium))
                .foregroundStyle(.red)
        case .notVerified:
            Text("Not Verified")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private var availabilityLabel: String {
        switch blob.availability {
        case .unknown: "Unknown (not checked)"
        case .available: "Available"
        case .missing: "Missing"
        }
    }

    private func previewBlob() {
        guard isPublicBlob, !isActiveDownloadOnly, !isLoadingPreview else { return }
        let id: UUID
        if let session {
            guard inventory != nil,
                  let next = session.publicFilePreview.beginInspector(blob, in: session) else { return }
            id = next
        } else {
            id = UUID()
        }
        let locator = blob.locator
        let mimeType = blob.mimeType
        let service = BlobFileActions(service: payloadService, inventory: inventory)
        let request = inspectionID

        let check = session?.beginInspectorCheck(for: locator)
        previewID = id
        errorMessage = nil
        statusMessage = nil

        previewTask?.cancel()
        previewTask = Task {
            defer {
                session?.finishInspectorCheck(check, in: inventory)
                if inspectionID == request, previewID == id {
                    previewID = nil
                    previewTask = nil
                }
            }
            do {
                let result = try await service.materializePreview(
                    for: locator,
                    mimeType: mimeType
                )
                guard inspectionID == request, previewID == id, isLoadingPreview else { return }
                let effectiveMIME = result.contentType ?? mimeType
                let loadedImage: NSImage?
                if BlobPayloadService.isInlinePreviewableImage(mimeType: effectiveMIME) {
                    let decoded = await Self.decodeInlinePreviewImage(from: result.fileURL)
                    guard inspectionID == request, previewID == id, isLoadingPreview else { return }
                    loadedImage = decoded.map {
                        NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height))
                    }
                } else {
                    loadedImage = nil
                }
                if let session, let inventory {
                    guard session.publicFilePreview.finish(
                        id, file: result.fileURL, in: session, store: inventory, inline: loadedImage != nil
                    ) else { return }
                } else if loadedImage == nil {
                    standalonePreviewURL = result.fileURL
                }
                previewResult = result
                verifiedState = result.verification.state
                verifiedByteCount = result.verification.byteCount
                previewImage = loadedImage
                if loadedImage != nil {
                    statusMessage = "Loaded verified inline preview."
                }
            } catch {
                guard inspectionID == request, previewID == id else { return }
                if let session, let inventory {
                    guard session.publicFilePreview.finish(id, file: nil, in: session, store: inventory) else { return }
                }
                let message = error.localizedDescription
                errorMessage = message
                if case BlobPayloadError.cidDigestMismatch = error {
                    verifiedState = .failed(reason: message)
                }
            }
        }
    }

    nonisolated static let inlinePreviewMaxPixelSize = 1024

    nonisolated static func decodeInlinePreviewImage(
        from fileURL: URL,
        maxPixelSize: Int = inlinePreviewMaxPixelSize,
        thumbnailDecoder: @escaping @Sendable (URL, Int) -> CGImage? = BlobInspectorView.createBoundedThumbnail(from:maxPixelSize:)
    ) async -> CGImage? {
        guard maxPixelSize > 0, !Task.isCancelled else { return nil }
        let decodeTask = Task.detached(priority: .userInitiated) { () -> CGImage? in
            guard !Task.isCancelled else { return nil }
            guard let thumbnail = thumbnailDecoder(fileURL, maxPixelSize) else {
                return nil
            }
            guard !Task.isCancelled,
                  thumbnail.width > 0,
                  thumbnail.height > 0,
                  max(thumbnail.width, thumbnail.height) <= maxPixelSize else {
                return nil
            }
            return thumbnail
        }
        return await withTaskCancellationHandler {
            await decodeTask.value
        } onCancel: {
            decodeTask.cancel()
        }
    }

    nonisolated static func createBoundedThumbnail(
        from fileURL: URL,
        maxPixelSize: Int
    ) -> CGImage? {
        guard maxPixelSize > 0 else { return nil }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, options) else { return nil }
        let parameters = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ] as [CFString: Any] as CFDictionary
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, parameters),
              thumbnail.width > 0,
              thumbnail.height > 0,
              max(thumbnail.width, thumbnail.height) <= maxPixelSize else {
            return nil
        }
        return thumbnail
    }

    private func downloadBlob() {
        guard isPublicBlob, !isDownloading else { return }
        let locator = blob.locator
        let suggestedFilename = blob.suggestedFilename
        let mimeType = blob.mimeType
        let service = BlobFileActions(service: payloadService, inventory: inventory)
        let queue = transferQueue
        let request = inspectionID

        let check = session?.beginInspectorCheck(for: locator)
        Task {
            defer { session?.finishInspectorCheck(check, in: inventory) }
            guard let destinationURL = await BlobSavePanelHelper.presentSavePanel(
                suggestedFilename: suggestedFilename,
                mimeType: mimeType
            ) else {
                return
            }

            guard inspectionID == request else { return }
            isDownloading = true
            downloadFeedback = .saving
            defer {
                if inspectionID == request {
                    isDownloading = false
                }
            }

            if let queue {
                let verificationCapture = BlobVerificationCapture()
                let jobID = service.enqueueDownload(locator, title: suggestedFilename, to: destinationURL, in: queue) {
                    await verificationCapture.set($0)
                }
                let tracking = BlobDownloadFeedback.tracking(jobID)
                downloadFeedback = tracking
                let finishedJob = await queue.waitForJob(id: jobID)
                guard inspectionID == request else { return }
                let result = tracking.resolved(for: finishedJob)
                downloadFeedback = result
                switch result {
                case .saved:
                    if let captured = await verificationCapture.get() {
                        guard inspectionID == request else { return }
                        verifiedState = captured.state
                        verifiedByteCount = captured.byteCount
                    }
                case .failed(let message) where message.localizedStandardContains("CID verification failed"):
                    verifiedState = .failed(reason: message)
                default: break
                }
            } else {
                do {
                    let result = try await service.downloadBlob(locator, to: destinationURL)
                    guard inspectionID == request else { return }
                    verifiedState = result.verification.state
                    verifiedByteCount = result.verification.byteCount
                    downloadFeedback = .saved(destinationURL.lastPathComponent)
                } catch {
                    guard inspectionID == request else { return }
                    let message = error.localizedDescription
                    downloadFeedback = error is CancellationError ? .cancelled : .failed(message)
                    if case BlobPayloadError.cidDigestMismatch = error {
                        verifiedState = .failed(reason: message)
                    }
                }
            }
        }
    }

    private func copyValue(_ value: String, fieldKey: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        copiedField = fieldKey
        let request = inspectionID
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if inspectionID == request && copiedField == fieldKey {
                copiedField = nil
            }
        }
    }

    private func resetTransientState() {
        inspectionID = UUID()
        previewTask?.cancel()
        previewTask = nil
        if let previewID, session?.publicFilePreview.pendingInspector == previewID {
            session?.publicFilePreview.dismissInspector()
        }
        standalonePreviewURL = nil
        previewID = nil
        isDownloading = false
        downloadFeedback = nil
        previewResult = nil
        previewImage = nil
        verifiedState = nil
        verifiedByteCount = nil
        statusMessage = nil
        errorMessage = nil
        copiedField = nil
    }

    private func inspectorSection<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            VStack(alignment: .leading, spacing: 10) {
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func tabularRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Text(value)
                .font(.callout)
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
    }

    private func copyableMetadataRow(
        _ label: String,
        _ value: String,
        fieldKey: String,
        lines: Int = 2
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button {
                    copyValue(value, fieldKey: fieldKey)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: copiedField == fieldKey ? "checkmark" : "doc.on.doc")
                            .font(.caption2)
                        if copiedField == fieldKey {
                            Text("Copied")
                                .font(.caption2.weight(.medium))
                        }
                    }
                    .foregroundStyle(copiedField == fieldKey ? DriveTheme.encryptedGreen : Color.secondary)
                }
                .buttonStyle(.plain)
                .help("Copy \(label)")
                .accessibilityLabel("Copy \(label)")
            }
            Text(value)
                .font(.system(.caption, design: .monospaced))
                .lineLimit(lines)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func metadataRow(
        _ label: String,
        _ value: String,
        monospaced: Bool = true,
        lines: Int = 2
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(monospaced ? .system(.caption, design: .monospaced) : .callout)
                .lineLimit(lines)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var referenceSection: some View {
        let page = BlobReferencePage(references, complete: blob.referenceIndexComplete, start: referenceStart)
        return inspectorSection("Record References") {
            HStack(spacing: 6) {
                note(page.summary)
                if page.previous != nil || page.next != nil {
                    Button {
                        if let start = page.previous { referenceStart = start }
                    } label: {
                        Label("Previous references", systemImage: "chevron.left")
                    }
                    .disabled(page.previous == nil)
                    .help("Previous references")
                    Button {
                        if let start = page.next { referenceStart = start }
                    } label: {
                        Label("Next references", systemImage: "chevron.right")
                    }
                    .disabled(page.next == nil)
                    .help("Next references")
                }
            }
            .labelStyle(.iconOnly)
            ForEach(page.rows.indices, id: \.self) { index in
                if index != page.rows.startIndex { Divider() }
                referenceRow(page.rows[index])
            }
        }
    }

    private func referenceRow(_ occurrence: BlobReferenceOccurrence) -> some View {
        let title = BlobReferencePage.title(for: occurrence.record)
        let details = "\(occurrence.record.uri)\nJSON Pointer: \(occurrence.jsonPointer)"
        return Group {
            if let onOpenRecord {
                Button {
                    onOpenRecord(occurrence.record)
                } label: {
                    HStack {
                        referenceLabel(title, pointer: occurrence.jsonPointer)
                        Label("Open", systemImage: "arrow.up.forward")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.tint)
                            .fixedSize()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: "Open \(title)"))
                .accessibilityValue(Text(verbatim: details))
            } else {
                referenceLabel(title, pointer: occurrence.jsonPointer)
            }
        }
        .help(Text(verbatim: details))
        .contextMenu {
            Button("Copy Record URI", systemImage: "link") { copyValue(occurrence.record.uri, fieldKey: "ref-uri-\(occurrence.record.uri)") }
            Button("Copy JSON Pointer", systemImage: "point.topleft.down.to.point.bottomright.curvepath") {
                copyValue(occurrence.jsonPointer, fieldKey: "ref-ptr-\(occurrence.jsonPointer)")
            }
        }
    }

    private func referenceLabel(_ title: String, pointer: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: title)
                .font(.body.weight(.medium))
                .lineLimit(2)
                .truncationMode(.middle)
            Text(verbatim: pointer.isEmpty ? "Record root" : pointer)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension BlobDownloadFeedback {
    func resolved(for job: TransferJobRecord?) -> Self {
        guard case .tracking = self else { return self }
        guard let job else { return .cleared }
        switch job.state {
        case .completed:
            guard let file = job.destinationURL else { return .cleared }
            return .saved(file.lastPathComponent)
        case .cancelled: return .cancelled
        case .failed: return .failed(job.errorMessage ?? "Try again.")
        case .interrupted: return .failed(job.errorMessage ?? "The transfer was interrupted.")
        default: return self
        }
    }
}
