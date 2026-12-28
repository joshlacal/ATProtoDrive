import AppKit
import QuickLookUI
import SwiftUI

/// AppKit QLPreviewView wrapper hosted inside the inline Quick-Preview Stage.
struct DriveQLPreviewRepresentable: NSViewRepresentable {
    let url: URL?

    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal) ?? QLPreviewView()
        view.autostarts = true
        view.previewItem = url as NSURL?
        return view
    }

    func updateNSView(_ nsView: QLPreviewView, context: Context) {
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

/// Anchored inline preview stage for images, PDFs, media, and other non-text files.
struct DriveQuickPreviewStage: View {
    @Bindable var model: DriveBrowser
    let item: DriveItem
    @Binding var isExpanded: Bool
    let onOpenFolder: (DriveItem) -> Void
    let onClose: () -> Void
    @State private var showMovePopover = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onExitCommand {
            onClose()
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            DriveIcon(item: item, size: 18)
            Text(item.name)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(item.name)

            Spacer(minLength: 8)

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
                .disabled(model.preview == nil)
                .help("Open in system Quick Look")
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
        .background(.quaternary.opacity(0.25))
    }

    @ViewBuilder
    private var content: some View {
        if item.isFolder {
            let childCount = model.catalogIndex.counts(in: item.id).total
            ContentUnavailableView {
                Label(item.name, systemImage: "folder.fill")
                    .foregroundStyle(.cyan.gradient)
            } description: {
                Text(childCount == 1 ? "1 item inside this folder" : "\(childCount.formatted()) items inside this folder")
                    .monospacedDigit()
            } actions: {
                Button("Open Folder") { onOpenFolder(item) }
                    .buttonStyle(.borderedProminent)
            }
        } else if item.fileExtension == DriveArchive.fileExtension {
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
        } else {
            switch model.previewState {
            case .ready(let url):
                DriveQLPreviewRepresentable(url: url)
                    .id(url)
                    .padding(8)
            case .loading(_, let bytesCompleted, let totalBytes):
                VStack(spacing: 12) {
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
                        ProgressView()
                    }
                    Text("Preparing preview…")
                        .font(.headline)
                    Button("Cancel") {
                        model.cancelPreview()
                    }
                    .controlSize(.small)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let message):
                ContentUnavailableView {
                    Label("Preview unavailable", systemImage: "eye.slash")
                } description: {
                    Text(message)
                } actions: {
                    Button("Try Again") {
                        model.openInlinePreview(for: item)
                    }
                }
            case .idle:
                if let url = model.preview {
                    DriveQLPreviewRepresentable(url: url)
                        .id(url)
                        .padding(8)
                } else {
                    ContentUnavailableView {
                        Label("Preview cancelled", systemImage: "eye.slash")
                    } description: {
                        Text("Load this file to preview it inline.")
                    } actions: {
                        Button("Load Preview") {
                            model.openInlinePreview(for: item)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Text(model.catalogIndex.typeLabel(for: item))
                .lineLimit(1)
            if !item.isFolder {
                Text("·")
                Text(item.displaySize)
                    .monospacedDigit()
            }
            Spacer(minLength: 0)
            if !item.isFolder {
                Text("Modified \(item.modified.formatted(date: .abbreviated, time: .shortened))")
                    .monospacedDigit()
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .frame(height: 26)
        .background(.quaternary.opacity(0.25))
    }
}
