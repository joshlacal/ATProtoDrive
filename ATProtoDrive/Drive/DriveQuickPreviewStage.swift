import AppKit
import DriveCore
import ImageIO
import PDFKit
import QuickLookUI
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Preview Routing & Zoom State Helpers

enum DriveQuickPreviewKind: Equatable, Sendable {
    case folder
    case image
    case pdf
    case text(isMarkdown: Bool, isJSON: Bool)
    case quickLook

    private static let imageExtensions: Set<String> = [
        "avif", "bmp", "gif", "heic", "heif", "icns", "ico",
        "jp2", "jpeg", "jpg", "png", "tif", "tiff", "webp"
    ]
    private static let codeAndTextExtensions: Set<String> = [
        "c", "cc", "cpp", "css", "csv", "go", "h", "hpp", "html", "ini",
        "java", "js", "json", "jsx", "kt", "log", "markdown", "md", "py",
        "rb", "rs", "sh", "sql", "swift", "toml", "ts", "tsx", "txt",
        "xml", "yaml", "yml", "zsh"
    ]

    static func classify(item: DriveItem) -> Self {
        if item.isFolder { return .folder }
        let ext = item.fileExtension.lowercased()
        if imageExtensions.contains(ext) { return .image }
        if ext == "pdf" { return .pdf }
        if ext == "md" || ext == "markdown" { return .text(isMarkdown: true, isJSON: false) }
        if ext == "json" { return .text(isMarkdown: false, isJSON: true) }
        if item.canEditText || codeAndTextExtensions.contains(ext) {
            return .text(isMarkdown: false, isJSON: false)
        }
        return .quickLook
    }

    var allowsSpaceToClose: Bool {
        switch self {
        case .folder, .image, .pdf, .text: true
        case .quickLook: false
        }
    }
}

struct DrivePreviewZoom: Equatable, Sendable {
    enum Mode: Equatable, Sendable {
        case fit
        case custom(CGFloat)
    }

    static let minScale: CGFloat = 0.25
    static let maxScale: CGFloat = 8.0
    static let steps: [CGFloat] = [0.25, 0.5, 0.75, 1.0, 1.5, 2.0, 3.0, 4.0, 6.0, 8.0]

    var mode: Mode = .fit

    var scale: CGFloat? {
        if case .custom(let value) = mode { return value }
        return nil
    }

    var isFit: Bool {
        mode == .fit
    }

    var label: String {
        switch mode {
        case .fit:
            return "Fit"
        case .custom(let value):
            return "\(Int((value * 100).rounded()))%"
        }
    }

    mutating func zoomIn(from currentEffectiveScale: CGFloat = 1.0) {
        let base = scale ?? currentEffectiveScale
        if let next = Self.steps.first(where: { $0 > base + 0.01 }) {
            mode = .custom(next)
        } else {
            mode = .custom(Self.maxScale)
        }
    }

    mutating func zoomOut(from currentEffectiveScale: CGFloat = 1.0) {
        let base = scale ?? currentEffectiveScale
        if let prev = Self.steps.last(where: { $0 < base - 0.01 }) {
            mode = .custom(prev)
        } else {
            mode = .custom(Self.minScale)
        }
    }

    mutating func toggleFitOrActualSize() {
        if case .custom(let value) = mode, abs(value - 1.0) < 0.01 {
            mode = .fit
        } else {
            mode = .custom(1.0)
        }
    }

    mutating func setCustom(_ proposed: CGFloat) {
        mode = .custom(min(max(proposed, Self.minScale), Self.maxScale))
    }

    mutating func resetToFit() {
        mode = .fit
    }
}

// MARK: - AppKit Preview Representables

/// AppKit QLPreviewView wrapper hosted inside the inline Quick-Preview Stage.
struct DriveQLPreviewRepresentable: NSViewRepresentable {
    let url: URL?
    let autostarts: Bool

    init(url: URL?, autostarts: Bool = false) {
        self.url = url
        self.autostarts = autostarts
    }

    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal) ?? QLPreviewView()
        view.autostarts = autostarts
        view.previewItem = url as NSURL?
        return view
    }

    func updateNSView(_ nsView: QLPreviewView, context: Context) {
        if nsView.autostarts != autostarts {
            nsView.autostarts = autostarts
        }
        let current = nsView.previewItem?.previewItemURL
        if current != url {
            nsView.previewItem = url as NSURL?
        }
    }

    static func dismantleNSView(_ nsView: QLPreviewView, coordinator: ()) {
        nsView.previewItem = nil
        nsView.close()
    }
}

private struct DrivePDFPreviewRepresentable: NSViewRepresentable {
    let document: PDFDocument
    @Binding var currentPageIndex: Int
    @Binding var zoom: DrivePreviewZoom
    let navigationRequest: Int
    let requestedPageIndex: Int?

    @MainActor
    final class Coordinator: NSObject {
        weak var pdfView: PDFView?
        nonisolated(unsafe) var observer: NSObjectProtocol?
        var lastNavigationRequest = 0
        var lastZoom: DrivePreviewZoom = .init()
        var onPageChanged: @MainActor (Int) -> Void

        init(onPageChanged: @escaping @MainActor (Int) -> Void) {
            self.onPageChanged = onPageChanged
        }

        deinit {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
            }
        }

        func installObserver(on view: PDFView) {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
                self.observer = nil
            }
            pdfView = view
            observer = NotificationCenter.default.addObserver(
                forName: .PDFViewPageChanged,
                object: view,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let pdfView = self.pdfView,
                          let page = pdfView.currentPage,
                          let doc = pdfView.document else { return }
                    let idx = doc.index(for: page)
                    if idx != NSNotFound {
                        self.onPageChanged(idx)
                    }
                }
            }
        }

        func detach() {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
                self.observer = nil
            }
            pdfView?.document = nil
            pdfView = nil
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator { index in
            if currentPageIndex != index {
                currentPageIndex = index
            }
        }
    }

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.displayMode = .singlePageContinuous
        view.displaysPageBreaks = true
        view.displayDirection = .vertical
        view.backgroundColor = .clear
        view.autoScales = true
        view.document = document
        context.coordinator.installObserver(on: view)
        return view
    }

    func updateNSView(_ nsView: PDFView, context: Context) {
        if nsView.document !== document {
            nsView.document = document
            nsView.autoScales = true
        }
        if context.coordinator.lastZoom != zoom {
            context.coordinator.lastZoom = zoom
            switch zoom.mode {
            case .fit:
                nsView.autoScales = true
            case .custom(let factor):
                nsView.autoScales = false
                nsView.scaleFactor = min(max(factor, nsView.minScaleFactor), nsView.maxScaleFactor)
            }
        }
        if context.coordinator.lastNavigationRequest != navigationRequest {
            context.coordinator.lastNavigationRequest = navigationRequest
            if let requestedPageIndex,
               let doc = nsView.document,
               requestedPageIndex >= 0,
               requestedPageIndex < doc.pageCount,
               let page = doc.page(at: requestedPageIndex) {
                nsView.go(to: page)
            }
        }
    }

    static func dismantleNSView(_ nsView: PDFView, coordinator: Coordinator) {
        coordinator.detach()
    }
}

// MARK: - Decoded Inline Preview Payloads

private struct DecodedImagePreview: Sendable {
    let image: CGImage
    let pixelWidth: Int
    let pixelHeight: Int
    let hasAlpha: Bool
}

/// Transfers a freshly parsed `PDFDocument` from background decoding to `@MainActor`
/// with exclusive ownership and no further off-main mutations after return.
struct DecodedPDFPreview: @unchecked Sendable {
    let document: PDFDocument
    let pageCount: Int
}

struct DecodedTextPreview: Sendable, Equatable {
    let text: String
    let lines: [String]
    let lineCount: Int
    let truncated: Bool
    let markdownBlocks: [DriveRenderedMarkdownBlock]?
    let formattedJSON: String?
}

enum DriveQuickPreviewText {
    static let maxPreviewBytes = 512 * 1024

    /// Decodes a bounded UTF-8 prefix without splitting multi-byte scalar sequences at `maxBytes`.
    nonisolated static func decodeUTF8Prefix(
        _ chunk: Data,
        maxBytes: Int = maxPreviewBytes
    ) -> (text: String, truncated: Bool)? {
        let truncated = chunk.count > maxBytes
        var endOffset = truncated ? maxBytes : chunk.count

        if truncated && endOffset > 0 {
            let base = chunk.startIndex
            let lastByte = chunk[base + endOffset - 1]
            if lastByte >= 0x80 {
                // Walk back over at most 3 UTF-8 continuation bytes (10xxxxxx) to locate the lead byte.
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
        guard let text = String(data: Data(usable), encoding: .utf8) else { return nil }
        // Reject binary data containing NUL bytes.
        if text.utf8.contains(0) { return nil }
        return (text, truncated)
    }

    nonisolated static func decode(
        data: Data,
        maxBytes: Int = maxPreviewBytes,
        isMarkdown: Bool,
        isJSON: Bool
    ) -> DecodedTextPreview? {
        guard let (text, truncated) = decodeUTF8Prefix(data, maxBytes: maxBytes) else { return nil }
        let markdownBlocks = isMarkdown ? DriveMarkdownParser.parseRendered(text) : nil
        let formattedJSON: String?
        if isJSON, !truncated, case .formatted(let pretty) = DriveJSONFormatter.parse(text, mode: .formatted) {
            formattedJSON = pretty
        } else {
            formattedJSON = nil
        }
        let lines: [String]
        let lineCount: Int
        if isMarkdown {
            lines = []
            lineCount = max(1, text.utf8.reduce(into: 1) { count, byte in
                if byte == 0x0A { count += 1 }
            })
        } else {
            let sourceText = formattedJSON ?? text
            lines = sourceText.components(separatedBy: .newlines)
            lineCount = max(1, lines.count)
        }
        return DecodedTextPreview(
            text: text,
            lines: lines,
            lineCount: lineCount,
            truncated: truncated,
            markdownBlocks: markdownBlocks,
            formattedJSON: formattedJSON
        )
    }
}

private enum PreparedPreviewContent {
    case loading
    case image(DecodedImagePreview)
    case pdf(DecodedPDFPreview)
    case text(DecodedTextPreview)
    case quickLook(URL)
    case blocked(DrivePreviewTrustPolicy.PreviewBlockedNotice)
}

// MARK: - Inline Quick-Preview Stage

/// Anchored inline preview stage for images, PDFs, media, text, and other files.
struct DriveQuickPreviewStage: View {
    @Bindable var model: DriveBrowser
    let item: DriveItem
    @Binding var isExpanded: Bool
    let onOpenFolder: (DriveItem) -> Void
    let onClose: () -> Void

    @State private var showMovePopover = false
    @State private var zoom = DrivePreviewZoom()
    @State private var pinchBaseScale: CGFloat?
    @State private var prepared: PreparedPreviewContent = .loading
    @State private var pdfPageIndex = 0
    @State private var pdfNavigationRequest = 0
    @State private var pdfRequestedPage: Int?
    @State private var copiedPreviewText = false
    @State private var copyFeedbackToken = 0

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var previewKind: DriveQuickPreviewKind {
        DriveQuickPreviewKind.classify(item: item)
    }

    private var isOversizedForInlinePreview: Bool {
        guard !item.isFolder, let size = item.current?.size else { return false }
        return size > DriveFormat.maximumQuickLookBytes
    }

    private var supportsZoomControls: Bool {
        switch prepared {
        case .image, .pdf: true
        default: false
        }
    }

    private var canPopOutToQuickLook: Bool {
        guard model.preview != nil, model.blockedPreviewNotice == nil else { return false }
        if case .blocked = prepared { return false }
        if model.trustOrigin.enforcesPassivePreviewAllowlist {
            return DrivePreviewTrustPolicy.isSafePreviewFileName(item.name, contentType: item.contentType)
        }
        return true
    }

    private struct PreviewLoadKey: Equatable {
        let itemID: UUID
        let versionID: UUID?
        let url: URL?
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            DriveHairline(.horizontal)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            DriveHairline(.horizontal)
            footer
        }
        .background(DriveTheme.workspaceCanvas)
        .onExitCommand {
            onClose()
        }
        .onKeyPress(.space) {
            guard !showMovePopover else { return .ignored }
            guard previewKind.allowsSpaceToClose else { return .ignored }
            if case .quickLook = prepared { return .ignored }
            onClose()
            return .handled
        }
        .task(id: copyFeedbackToken) {
            guard copyFeedbackToken > 0 else { return }
            copiedPreviewText = true
            do { try await Task.sleep(for: .seconds(1.8)) } catch { return }
            guard !Task.isCancelled else { return }
            copiedPreviewText = false
        }
        .task(id: PreviewLoadKey(itemID: item.id, versionID: item.current?.id, url: model.preview)) {
            zoom.resetToFit()
            pdfPageIndex = 0
            pdfRequestedPage = nil
            copiedPreviewText = false
            await prepareContent(for: model.preview)
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 10) {
            DriveIcon(item: item, size: 18)
            Text(item.name)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(item.name)

            if isOversizedForInlinePreview {
                DriveStatusPill("Large file", systemImage: "externaldrive", tint: DriveTheme.conflictAmber)
            }

            Spacer(minLength: 8)

            if case .pdf(let decoded) = prepared, decoded.pageCount > 1 {
                pdfPageControls(pageCount: decoded.pageCount)
            }

            if supportsZoomControls {
                zoomControls
            }

            if case .text(let decoded) = prepared {
                Button {
                    _ = PasteboardHelper.copyString(decoded.text)
                    copyFeedbackToken &+= 1
                } label: {
                    Label(copiedPreviewText ? "Copied" : "Copy", systemImage: copiedPreviewText ? "checkmark" : "doc.on.doc")
                }
                .controlSize(.small)
                .help("Copy preview text to clipboard")
            }

            if !item.isFolder && item.canEditText && !model.readOnly {
                Button("Edit", systemImage: "square.and.pencil") {
                    model.requestEdit(item)
                }
                .controlSize(.small)
                .help("Open in Document Studio")
            }

            if !model.readOnly && model.query.section != .trash {
                Button("Move to…", systemImage: "folder") {
                    showMovePopover = true
                }
                .controlSize(.small)
                .help("Move to another folder")
                .popover(isPresented: $showMovePopover, arrowEdge: .bottom) {
                    DriveMoveTreePopover(model: model, selection: [item.id]) {
                        showMovePopover = false
                    }
                }
            }

            if !item.isFolder && item.fileExtension != DriveArchive.fileExtension {
                Button("Pop Out", systemImage: "arrow.up.forward.square") {
                    Task { await model.preparePopOutPreview() }
                }
                .controlSize(.small)
                .disabled(!canPopOutToQuickLook)
                .help(
                    canPopOutToQuickLook
                        ? "Open in system Quick Look"
                        : "Quick Look Pop Out is disabled for this file type from \(model.trustOrigin.sourceDescription)"
                )
            }

            Button {
                isExpanded.toggle()
            } label: {
                Image(systemName: isExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
            }
            .buttonStyle(.borderless)
            .help(isExpanded ? "Show File List" : "Expand Stage")
            .accessibilityLabel(isExpanded ? "Show File List" : "Expand Stage")

            Button {
                onClose()
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .help("Close Preview (Esc)")
            .accessibilityLabel("Close Preview")
        }
        .padding(.horizontal, 14)
        .frame(height: 42)
        .background(DriveTheme.chromeFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))
    }

    private var zoomControls: some View {
        HStack(spacing: 2) {
            Button {
                withAnimation(DriveTheme.Motion.quick(reduceMotion: reduceMotion)) {
                    zoom.zoomOut()
                }
            } label: {
                Image(systemName: "minus.magnifyingglass")
            }
            .buttonStyle(.borderless)
            .frame(width: 24, height: 22)
            .keyboardShortcut("-", modifiers: .command)
            .help("Zoom Out (⌘−)")
            .accessibilityLabel("Zoom Out")

            Button {
                withAnimation(DriveTheme.Motion.quick(reduceMotion: reduceMotion)) {
                    zoom.toggleFitOrActualSize()
                }
            } label: {
                Text(zoom.label)
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                    .frame(minWidth: 38)
            }
            .buttonStyle(.borderless)
            .keyboardShortcut("0", modifiers: .command)
            .help(zoom.isFit ? "Show Actual Size (⌘0)" : "Fit to Window (⌘0)")

            Button {
                withAnimation(DriveTheme.Motion.quick(reduceMotion: reduceMotion)) {
                    zoom.zoomIn()
                }
            } label: {
                Image(systemName: "plus.magnifyingglass")
            }
            .buttonStyle(.borderless)
            .frame(width: 24, height: 22)
            .keyboardShortcut("=", modifiers: .command)
            .help("Zoom In (⌘+)")
            .accessibilityLabel("Zoom In")
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .background(
            DriveTheme.recessedFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency),
            in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
                .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
        )
    }

    private func pdfPageControls(pageCount: Int) -> some View {
        HStack(spacing: 4) {
            Button {
                goToPDFPage(max(0, pdfPageIndex - 1))
            } label: {
                Image(systemName: "chevron.left")
            }
            .buttonStyle(.borderless)
            .disabled(pdfPageIndex <= 0)
            .help("Previous Page")
            .accessibilityLabel("Previous Page")

            Text("\(pdfPageIndex + 1) / \(pageCount)")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .fixedSize()

            Button {
                goToPDFPage(min(pageCount - 1, pdfPageIndex + 1))
            } label: {
                Image(systemName: "chevron.right")
            }
            .buttonStyle(.borderless)
            .disabled(pdfPageIndex >= pageCount - 1)
            .help("Next Page")
            .accessibilityLabel("Next Page")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(
            DriveTheme.recessedFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency),
            in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
                .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
        )
    }

    private func goToPDFPage(_ index: Int) {
        pdfPageIndex = index
        pdfRequestedPage = index
        pdfNavigationRequest &+= 1
    }

    // MARK: - Main Content

    @ViewBuilder
    private var content: some View {
        if item.isFolder {
            folderPreview
        } else if item.fileExtension == DriveArchive.fileExtension {
            archivePreview
        } else if let blocked = model.blockedPreviewNotice {
            blockedPreview(blocked)
        } else {
            switch model.previewState {
            case .ready(let url):
                readyPreview(url: url)
            case .loading(_, let bytesCompleted, let totalBytes):
                loadingPreview(bytesCompleted: bytesCompleted, totalBytes: totalBytes)
            case .failed(let message):
                unavailablePreview(message: message)
            case .idle:
                if let url = model.preview {
                    readyPreview(url: url)
                } else if isOversizedForInlinePreview || model.previewProblem != nil {
                    unavailablePreview(message: model.previewProblem)
                } else {
                    cancelledPreview
                }
            }
        }
    }

    private func readyPreview(url: URL) -> some View {
        ZStack {
            switch prepared {
            case .loading:
                loadingPreview(bytesCompleted: 0, totalBytes: nil)
            case .image(let decoded):
                imagePreview(decoded)
                    .transition(reduceMotion ? .identity : .opacity)
            case .pdf(let decoded):
                DrivePDFPreviewRepresentable(
                    document: decoded.document,
                    currentPageIndex: $pdfPageIndex,
                    zoom: $zoom,
                    navigationRequest: pdfNavigationRequest,
                    requestedPageIndex: pdfRequestedPage
                )
                .padding(10)
                .transition(reduceMotion ? .identity : .opacity)
            case .text(let decoded):
                textPreview(decoded)
                    .transition(reduceMotion ? .identity : .opacity)
            case .quickLook(let qlURL):
                DriveQLPreviewRepresentable(
                    url: qlURL,
                    autostarts: model.trustOrigin.allowsPreviewAutostart
                )
                    .id(qlURL)
                    .clipShape(RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                    .overlay(
                        RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                            .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
                    )
                    .padding(12)
                    .transition(reduceMotion ? .identity : .opacity)
            case .blocked(let notice):
                blockedPreview(notice)
                    .transition(reduceMotion ? .identity : .opacity)
            }
        }
        .animation(DriveTheme.Motion.quick(reduceMotion: reduceMotion), value: contentTransitionTag(url: url))
    }

    private func blockedPreview(_ blocked: DrivePreviewTrustPolicy.PreviewBlockedNotice) -> some View {
        ContentUnavailableView {
            Label(blocked.title, systemImage: "shield.lefthalf.filled")
        } description: {
            Text(blocked.message)
                .frame(maxWidth: 420)
        } actions: {
            Button("Save to Finder…", systemImage: "arrow.down.doc") {
                if let directory = DrivePanels.directory("Save Here") {
                    model.export(ids: [item.id], to: directory)
                }
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private var archivePreview: some View {
        ContentUnavailableView {
            Label(item.name, systemImage: "lock.doc.fill")
                .foregroundStyle(.indigo.gradient)
        } description: {
            Text("Encrypted ATProtoDrive backups cannot be previewed in Quick Look. Verify or restore this archive to inspect its contents.")
        } actions: {
            Button("Verify or Restore Backup…") {
                model.dialog = .openBackup(item)
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private var cancelledPreview: some View {
        ContentUnavailableView {
            Label("Preview Cancelled", systemImage: "eye.slash")
        } description: {
            Text("Load this file to preview it inline.")
        } actions: {
            Button("Load Preview") {
                model.openInlinePreview(for: item)
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private func contentTransitionTag(url: URL) -> String {
        switch prepared {
        case .loading: "loading-\(url.path)"
        case .image: "image-\(url.path)"
        case .pdf: "pdf-\(url.path)"
        case .text: "text-\(url.path)"
        case .quickLook: "ql-\(url.path)"
        case .blocked: "blocked-\(url.path)"
        }
    }

    private var folderPreview: some View {
        let childCount = model.catalogIndex.counts(in: item.id).total
        return ContentUnavailableView {
            Label(item.name, systemImage: "folder.fill")
                .foregroundStyle(DriveTheme.folderCyanGradient)
        } description: {
            Text(childCount == 1 ? "1 item inside this folder" : "\(childCount.formatted()) items inside this folder")
                .monospacedDigit()
        } actions: {
            Button("Open Folder") { onOpenFolder(item) }
                .buttonStyle(.borderedProminent)
        }
    }

    private func loadingPreview(bytesCompleted: Int64, totalBytes: Int64?) -> some View {
        VStack(spacing: 12) {
            DriveIcon(item: item, size: 48)
                .opacity(0.85)
            Text(item.name)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 320)
            if let total = totalBytes, total > 0 {
                ProgressView(value: Double(min(bytesCompleted, total)), total: Double(total))
                    .frame(maxWidth: 260)
                Text(
                    "\(ByteCountFormatter.string(fromByteCount: bytesCompleted, countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))"
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            } else {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Preparing preview…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    if !item.isFolder {
                        Text("·")
                            .foregroundStyle(.tertiary)
                        Text(item.displaySize)
                            .font(.callout)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if model.isPreparingPreview {
                Button("Cancel") {
                    model.cancelPreview()
                }
                .controlSize(.small)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func unavailablePreview(message: String?) -> some View {
        VStack(spacing: 14) {
            DriveIcon(item: item, size: 54)
            VStack(spacing: 6) {
                Text(isOversizedForInlinePreview ? "File Too Large for Inline Preview" : "Preview Unavailable")
                    .font(.headline)
                Text(fallbackDescription(message: message))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 400)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !item.isFolder {
                HStack(spacing: 8) {
                    DriveStatusPill(model.catalogIndex.typeLabel(for: item))
                    DriveStatusPill(item.displaySize)
                }
            }
            HStack(spacing: 10) {
                if !isOversizedForInlinePreview {
                    Button("Try Again") {
                        model.openInlinePreview(for: item)
                    }
                    .buttonStyle(.bordered)
                }
                if let version = item.current {
                    Button("Save to Finder…", systemImage: "square.and.arrow.down") {
                        if let destination = DrivePanels.directory("Save File") {
                            model.exportVersion(version, of: item, to: destination)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.busy != nil)
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func fallbackDescription(message: String?) -> String {
        if isOversizedForInlinePreview {
            let ceiling = ByteCountFormatter.string(fromByteCount: DriveFormat.maximumQuickLookBytes, countStyle: .file)
            return "Inline Quick Preview supports files up to \(ceiling). Save a copy to Finder to open “\(item.name)” in its native app."
        }
        return message ?? model.previewProblem ?? "This file format could not be rendered inline. Save a copy to Finder to inspect it externally."
    }

    // MARK: - Image Preview Stage

    private func imagePreview(_ decoded: DecodedImagePreview) -> some View {
        GeometryReader { geo in
            let imageWidth = CGFloat(decoded.image.width)
            let imageHeight = CGFloat(decoded.image.height)
            let contentImage = Image(decorative: decoded.image, scale: 1)
                .resizable()
                .interpolation(.high)

            Group {
                if let scale = zoom.scale {
                    let targetWidth = max(1, imageWidth * scale)
                    let targetHeight = max(1, imageHeight * scale)
                    ScrollView([.horizontal, .vertical]) {
                        ZStack {
                            if decoded.hasAlpha {
                                DriveTransparencyCheckerboard()
                                    .frame(width: targetWidth, height: targetHeight)
                            }
                            contentImage
                                .frame(width: targetWidth, height: targetHeight)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: DriveTheme.Radius.control))
                        .overlay(
                            RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
                                .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
                        )
                        .frame(
                            minWidth: max(geo.size.width - 24, targetWidth),
                            minHeight: max(geo.size.height - 24, targetHeight)
                        )
                        .padding(12)
                    }
                } else {
                    ZStack {
                        contentImage
                            .scaledToFit()
                            .background {
                                if decoded.hasAlpha {
                                    DriveTransparencyCheckerboard()
                                }
                            }
                            .clipShape(RoundedRectangle(cornerRadius: DriveTheme.Radius.control))
                            .overlay(
                                RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
                                    .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
                            )
                            .padding(16)
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                }
            }
            .contentShape(.rect)
            .onTapGesture(count: 2) {
                withAnimation(DriveTheme.Motion.quick(reduceMotion: reduceMotion)) {
                    zoom.toggleFitOrActualSize()
                }
            }
            .gesture(
                MagnifyGesture()
                    .onChanged { value in
                        let base = pinchBaseScale ?? zoom.scale ?? 1.0
                        pinchBaseScale = base
                        zoom.setCustom(base * value.magnification)
                    }
                    .onEnded { _ in
                        pinchBaseScale = nil
                    }
            )
        }
    }

    // MARK: - Code / Markdown / JSON Quick Preview

    private func textPreview(_ decoded: DecodedTextPreview) -> some View {
        VStack(spacing: 0) {
            if decoded.truncated {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle")
                        .foregroundStyle(DriveTheme.conflictAmber)
                    Text("Showing the first 512 KiB of this file for fast inline preview.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(
                    DriveTheme.bannerFill(
                        for: DriveTheme.conflictAmber,
                        colorScheme: colorScheme,
                        contrast: contrast,
                        reduceTransparency: reduceTransparency
                    )
                )
                DriveHairline(.horizontal)
            }

            if let blocks = decoded.markdownBlocks {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(blocks.indices, id: \.self) { index in
                            quickPreviewMarkdownBlock(blocks[index])
                        }
                    }
                    .frame(maxWidth: 700, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 20)
                }
                .environment(\.openURL, OpenURLAction { url in
                    DriveMarkdownLinkPolicy.isAllowed(url) ? .systemAction : .discarded
                })
            } else {
                let lines = decoded.lines
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(lines.indices, id: \.self) { index in
                            HStack(alignment: .firstTextBaseline, spacing: 0) {
                                Text("\(index + 1)")
                                    .font(DriveTheme.Typography.monoCaption)
                                    .monospacedDigit()
                                    .foregroundStyle(.tertiary)
                                    .frame(width: 44, alignment: .trailing)
                                    .padding(.trailing, 10)
                                    .padding(.vertical, 2)
                                    .background(DriveTheme.Diff.gutterSurface(colorScheme: colorScheme, reduceTransparency: reduceTransparency))
                                DriveHairline(.vertical)
                                Text(verbatim: lines[index].isEmpty ? " " : lines[index])
                                    .font(DriveTheme.Typography.monoCallout)
                                    .foregroundStyle(.primary)
                                    .textSelection(.enabled)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .padding(.vertical, 8)
                }
                .background(DriveTheme.inputSurface)
            }
        }
    }

    @ViewBuilder
    private func quickPreviewMarkdownBlock(_ block: DriveRenderedMarkdownBlock) -> some View {
        switch block {
        case .heading(let level, let content):
            VStack(alignment: .leading, spacing: 6) {
                Text(content)
                    .font(level == 1 ? .title.bold() : (level == 2 ? .title3.weight(.semibold) : .headline))
                    .foregroundStyle(.primary)
                if level == 1 { DriveHairline(.horizontal) }
            }
            .padding(.top, level == 1 ? 2 : 6)
        case .paragraph(let content):
            Text(content)
                .font(.body)
                .lineSpacing(4)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
        case .bulletList(let items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(items.indices, id: \.self) { idx in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("•").foregroundStyle(.secondary)
                        Text(items[idx])
                            .font(.body)
                            .lineSpacing(3)
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                    }
                }
            }
            .padding(.leading, 6)
        case .orderedList(let items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(items.indices, id: \.self) { idx in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(idx + 1).")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        Text(items[idx])
                            .font(.body)
                            .lineSpacing(3)
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                    }
                }
            }
            .padding(.leading, 6)
        case .codeBlock(let language, let code):
            VStack(alignment: .leading, spacing: 6) {
                if let language {
                    Text(language)
                        .font(DriveTheme.Typography.monoCaption2)
                        .foregroundStyle(.secondary)
                }
                ScrollView(.horizontal, showsIndicators: true) {
                    Text(verbatim: code)
                        .font(DriveTheme.Typography.monoCallout)
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                DriveTheme.recessedFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency),
                in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                    .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
            )
        case .blockquote(let content):
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(DriveTheme.systemAccent.opacity(0.6))
                    .frame(width: 3)
                Text(content)
                    .font(.body)
                    .lineSpacing(3)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            .padding(.vertical, 2)
        case .thematicBreak:
            DriveHairline(.horizontal)
                .padding(.vertical, 4)
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 10) {
            Text(model.catalogIndex.typeLabel(for: item))
                .lineLimit(1)
            if !item.isFolder {
                Text("·").foregroundStyle(.tertiary)
                Text(item.displaySize)
                    .monospacedDigit()
            }
            if let extraMetric = footerExtraMetric {
                Text("·").foregroundStyle(.tertiary)
                Text(extraMetric)
                    .monospacedDigit()
            }
            Spacer(minLength: 0)
            if !item.isFolder {
                Text("Modified \(item.modified.formatted(date: .abbreviated, time: .shortened))")
                    .monospacedDigit()
            }
            DriveKeycapHint("Esc", label: "Close")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .frame(height: 28)
        .background(DriveTheme.footerFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))
    }

    private var footerExtraMetric: String? {
        switch prepared {
        case .image(let decoded):
            return "\(decoded.pixelWidth.formatted()) × \(decoded.pixelHeight.formatted()) px"
        case .pdf(let decoded):
            let count = decoded.pageCount
            return count == 1 ? "1 page" : "\(count.formatted()) pages"
        case .text(let decoded):
            return decoded.lineCount == 1 ? "1 line" : "\(decoded.lineCount.formatted()) lines"
        case .loading, .quickLook, .blocked:
            return nil
        }
    }

    // MARK: - Off-Main-Thread Preparation

    private func prepareContent(for url: URL?) async {
        guard let url, !item.isFolder else {
            prepared = .loading
            return
        }
        let kind = previewKind
        let origin = model.trustOrigin
        let fileName = item.name
        let contentType = item.contentType
        switch kind {
        case .folder:
            prepared = .loading
        case .quickLook:
            prepared = await quickLookOrBlocked(
                url: url,
                fileName: fileName,
                contentType: contentType,
                origin: origin
            )
        case .image:
            prepared = .loading
            let decoded = await Task.detached(priority: .userInitiated) {
                Self.decodeImage(at: url)
            }.value
            guard !Task.isCancelled else { return }
            if let decoded {
                prepared = .image(decoded)
            } else {
                prepared = await quickLookOrBlocked(
                    url: url,
                    fileName: fileName,
                    contentType: contentType,
                    origin: origin
                )
            }
        case .pdf:
            prepared = .loading
            let decoded = await Task.detached(priority: .userInitiated) {
                Self.decodePDF(at: url)
            }.value
            guard !Task.isCancelled else { return }
            if let decoded {
                prepared = .pdf(decoded)
            } else {
                prepared = await quickLookOrBlocked(
                    url: url,
                    fileName: fileName,
                    contentType: contentType,
                    origin: origin
                )
            }
        case .text(let isMarkdown, let isJSON):
            prepared = .loading
            let decoded = await Task.detached(priority: .userInitiated) {
                Self.decodeText(at: url, isMarkdown: isMarkdown, isJSON: isJSON)
            }.value
            guard !Task.isCancelled else { return }
            if let decoded {
                prepared = .text(decoded)
            } else {
                prepared = await quickLookOrBlocked(
                    url: url,
                    fileName: fileName,
                    contentType: contentType,
                    origin: origin
                )
            }
        }
    }

    private func quickLookOrBlocked(
        url: URL,
        fileName: String,
        contentType: UTType,
        origin: DriveTrustOrigin
    ) async -> PreparedPreviewContent {
        guard origin.enforcesPassivePreviewAllowlist else {
            return .quickLook(url)
        }
        let allowed = await Task.detached(priority: .userInitiated) {
            DrivePreviewTrustPolicy.isSafePreviewFile(
                at: url,
                fileName: fileName,
                contentType: contentType
            )
        }.value
        guard !Task.isCancelled else { return .loading }
        if allowed {
            return .quickLook(url)
        }
        return .blocked(
            DrivePreviewTrustPolicy.blockedNotice(
                for: fileName,
                contentType: contentType,
                origin: origin
            )
        )
    }

    nonisolated private static func decodeImage(at url: URL) -> DecodedImagePreview? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options) else { return nil }
        // Let Quick Look animate multi-frame GIF/APNG/WebP files smoothly.
        if CGImageSourceGetCount(source) > 1 { return nil }

        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let rawWidth = (properties?[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let rawHeight = (properties?[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let orientation = (properties?[kCGImagePropertyOrientation] as? Int) ?? 1
        let swapsAxes = (5...8).contains(orientation)
        let originalWidth = swapsAxes ? rawHeight : rawWidth
        let originalHeight = swapsAxes ? rawWidth : rawHeight
        let hasAlpha = (properties?[kCGImagePropertyHasAlpha] as? Bool) ?? false

        let maxDisplaySide = 4096
        let decodeParams = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDisplaySide,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ] as [CFString: Any] as CFDictionary

        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, decodeParams) else { return nil }
        return DecodedImagePreview(
            image: cgImage,
            pixelWidth: originalWidth > 0 ? originalWidth : cgImage.width,
            pixelHeight: originalHeight > 0 ? originalHeight : cgImage.height,
            hasAlpha: hasAlpha
        )
    }

    nonisolated static func decodePDF(at url: URL) -> DecodedPDFPreview? {
        guard let pdfData = try? Data(contentsOf: url, options: .mappedIfSafe),
              let doc = PDFDocument(data: pdfData),
              !doc.isLocked,
              doc.pageCount > 0 else {
            return nil
        }
        return DecodedPDFPreview(document: doc, pageCount: doc.pageCount)
    }

    nonisolated private static func decodeText(at url: URL, isMarkdown: Bool, isJSON: Bool) -> DecodedTextPreview? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let chunk = try? handle.read(upToCount: DriveQuickPreviewText.maxPreviewBytes + 1) else { return nil }
        return DriveQuickPreviewText.decode(
            data: chunk,
            maxBytes: DriveQuickPreviewText.maxPreviewBytes,
            isMarkdown: isMarkdown,
            isJSON: isJSON
        )
    }
}

/// Subtle neutral checkerboard rendered behind alpha-channel images so light/dark icons stay legible.
private struct DriveTransparencyCheckerboard: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Canvas { context, size in
            let tile: CGFloat = 10
            let light = colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.04)
            let dark = colorScheme == .dark ? Color.white.opacity(0.03) : Color.black.opacity(0.09)
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(light))
            let cols = Int(ceil(size.width / tile))
            let rows = Int(ceil(size.height / tile))
            for row in 0..<rows {
                for col in 0..<cols where (row + col).isMultiple(of: 2) {
                    let rect = CGRect(x: CGFloat(col) * tile, y: CGFloat(row) * tile, width: tile, height: tile)
                    context.fill(Path(rect), with: .color(dark))
                }
            }
        }
        .accessibilityHidden(true)
    }
}
