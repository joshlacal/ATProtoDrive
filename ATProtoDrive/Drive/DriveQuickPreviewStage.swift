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

            if !item.isFolder {
                Button("Pop Out", systemImage: "arrow.up.forward.square") {
                    if let url = model.preview {
                        model.popOutPreview = url
                    }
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
            let children = model.catalog.items.values.filter { $0.parent == item.id && $0.trashedAt == nil }
            ContentUnavailableView {
                Label(item.name, systemImage: "folder.fill")
                    .foregroundStyle(.cyan.gradient)
            } description: {
                Text(children.count == 1 ? "1 item inside this folder" : "\(children.count.formatted()) items inside this folder")
                    .monospacedDigit()
            } actions: {
                Button("Open Folder") { onOpenFolder(item) }
                    .buttonStyle(.borderedProminent)
            }
        } else if let url = model.preview {
            DriveQLPreviewRepresentable(url: url)
                .id(url)
                .padding(8)
        } else if model.busy == "Preparing preview" {
            ProgressView("Preparing preview…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView {
                Label("Preview unavailable", systemImage: "eye.slash")
            } description: {
                Text(model.problem ?? "This file could not be rendered inline.")
            } actions: {
                Button("Try Again") {
                    model.openInlinePreview(for: item)
                }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Text(item.typeLabel)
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
