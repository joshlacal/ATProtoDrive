import AppKit
import SwiftUI
import DriveCore

/// Represents the active anchored stage inside the center workspace pane.
@MainActor
enum DriveWorkspaceStage: Equatable {
    case document(DriveTextDraft)
    case quickPreview(DriveItem)

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.document(let a), .document(let b)):
            return ObjectIdentifier(a) == ObjectIdentifier(b)
        case (.quickPreview(let a), .quickPreview(let b)):
            return a.id == b.id && a.current == b.current
        default:
            return false
        }
    }

    var draft: DriveTextDraft? {
        if case .document(let draft) = self { return draft }
        return nil
    }

    var quickPreviewItem: DriveItem? {
        if case .quickPreview(let item) = self { return item }
        return nil
    }

    var itemID: UUID? {
        switch self {
        case .document(let draft): draft.item?.id
        case .quickPreview(let item): item.id
        }
    }

    var isDirty: Bool {
        draft?.changed == true
    }

    var isQuickPreview: Bool {
        if case .quickPreview = self { return true }
        return false
    }
}

/// Crisp 1px vertical hairline divider with an invisible 7pt drag handle for resizing the split rail.
struct DriveSplitDivider: View {
    @Binding var railWidth: CGFloat
    let minRailWidth: CGFloat
    let maxRailWidth: CGFloat
    private let defaultRailWidth: CGFloat = 256
    @State private var dragStartWidth: CGFloat?
    @State private var isHovering = false
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isActive: Bool {
        isHovering || dragStartWidth != nil
    }

    var body: some View {
        ZStack {
            Rectangle()
                .fill(isActive ? DriveTheme.systemAccent.opacity(0.65) : DriveTheme.hairlineColor(contrast: contrast))
                .frame(width: isActive ? 2 : 1)
                .animation(DriveTheme.Motion.quick(reduceMotion: reduceMotion), value: isActive)
                .accessibilityHidden(true)
            Color.clear
                .frame(width: 7)
                .contentShape(.rect)
                .onHover { hovering in
                    guard hovering != isHovering else { return }
                    isHovering = hovering
                    if hovering {
                        NSCursor.resizeLeftRight.push()
                    } else {
                        NSCursor.pop()
                    }
                }
                .onTapGesture(count: 2) {
                    let clampedDefault = min(max(defaultRailWidth, minRailWidth), max(minRailWidth, maxRailWidth))
                    withAnimation(DriveTheme.Motion.quick(reduceMotion: reduceMotion)) {
                        railWidth = clampedDefault
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { value in
                            if dragStartWidth == nil { dragStartWidth = railWidth }
                            let base = dragStartWidth ?? railWidth
                            let proposed = base + value.translation.width
                            railWidth = min(max(proposed, minRailWidth), max(minRailWidth, maxRailWidth))
                        }
                        .onEnded { _ in
                            dragStartWidth = nil
                        }
                )
        }
        .frame(width: 1)
        .onDisappear {
            if isHovering {
                NSCursor.pop()
                isHovering = false
            }
            dragStartWidth = nil
        }
    }
}

/// Compact single-column inset file list shown alongside the anchored Document Studio or Quick-Preview Stage.
struct DriveCompactFileRail<ContextMenuContent: View>: View {
    @Bindable var model: DriveBrowser
    let items: [DriveItem]
    let onSelect: (DriveItem) -> Void
    let onOpen: (DriveItem) -> Void
    let onSpace: (DriveItem) -> Void
    @ViewBuilder let contextActions: (Set<UUID>) -> ContextMenuContent
    @FocusState private var railFocused: Bool
    @State private var hoveredID: UUID?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(items) { item in
                        let isSelected = model.selection.contains(item.id)
                        let isHovered = hoveredID == item.id
                        let isFocusedSelection = isSelected && railFocused
                        let isDirtyStageItem = model.stage?.itemID == item.id && model.stage?.isDirty == true

                        HStack(spacing: 8) {
                            DriveIcon(item: item, size: 17)
                            Text(item.name)
                                .font(.body)
                                .fontWeight(isSelected ? .medium : .regular)
                                .foregroundStyle(isFocusedSelection ? DriveTheme.onAccentForeground : Color.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 4)
                            if isDirtyStageItem {
                                Circle()
                                    .fill(isFocusedSelection ? DriveTheme.onAccentForeground : DriveTheme.conflictAmber)
                                    .frame(width: 6, height: 6)
                                    .help("Unsaved changes in Document Studio")
                                    .accessibilityLabel("Unsaved changes")
                            }
                            if item.starred {
                                Image(systemName: "star.fill")
                                    .font(.caption2)
                                    .foregroundStyle(isFocusedSelection ? DriveTheme.onAccentSecondaryForeground : DriveTheme.starGold)
                                    .accessibilityLabel("Starred")
                            }
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 30)
                        .background(
                            rowFill(isSelected: isSelected, isFocusedSelection: isFocusedSelection, isHovered: isHovered),
                            in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
                        )
                        .padding(.horizontal, 6)
                        .contentShape(.rect)
                        .onHover { hovering in
                            if hovering {
                                hoveredID = item.id
                            } else if hoveredID == item.id {
                                hoveredID = nil
                            }
                        }
                        .onTapGesture(count: 2) {
                            onOpen(item)
                        }
                        .onTapGesture {
                            railFocused = true
                            onSelect(item)
                        }
                        .contextMenu {
                            contextActions(isSelected ? model.selection : [item.id])
                        }
                        .help(item.isFolder ? item.name : "\(item.name) · \(item.displaySize)")
                        .id(item.id)
                    }
                }
                .padding(.vertical, 6)
            }
            .focusable()
            .focused($railFocused)
            .onChange(of: model.selected?.id) { _, id in
                if let id {
                    withAnimation(DriveTheme.Motion.quick(reduceMotion: reduceMotion)) {
                        proxy.scrollTo(id)
                    }
                }
            }
            .onKeyPress(.upArrow) {
                stepSelection(by: -1, scroll: proxy)
            }
            .onKeyPress(.downArrow) {
                stepSelection(by: 1, scroll: proxy)
            }
            .onKeyPress(.home) {
                selectBoundary(first: true, scroll: proxy)
            }
            .onKeyPress(.end) {
                selectBoundary(first: false, scroll: proxy)
            }
            .onKeyPress(.return) {
                guard let selected = model.selected else { return .ignored }
                onOpen(selected)
                return .handled
            }
            .onKeyPress(.space) {
                guard let selected = model.selected, model.query.section != .trash else { return .ignored }
                guard (!selected.isFolder && selected.fileExtension == DriveArchive.fileExtension)
                    || model.canQuickLook(selected) else { return .ignored }
                onSpace(selected)
                return .handled
            }
        }
        .background(DriveTheme.workspaceCanvas)
    }

    private func rowFill(isSelected: Bool, isFocusedSelection: Bool, isHovered: Bool) -> AnyShapeStyle {
        if isFocusedSelection {
            return AnyShapeStyle(DriveTheme.systemAccent)
        }
        if isSelected {
            return AnyShapeStyle(DriveTheme.inactiveSelectionFill(colorScheme: colorScheme))
        }
        if isHovered {
            return AnyShapeStyle(DriveTheme.hoverFill)
        }
        return AnyShapeStyle(Color.clear)
    }

    private func stepSelection(by delta: Int, scroll: ScrollViewProxy) -> KeyPress.Result {
        guard !items.isEmpty else { return .ignored }
        let currentIndex = model.selected.flatMap { current in items.firstIndex(where: { $0.id == current.id }) }
        let nextIndex: Int
        if let currentIndex {
            nextIndex = min(max(0, currentIndex + delta), items.count - 1)
        } else {
            nextIndex = delta > 0 ? 0 : items.count - 1
        }
        let target = items[nextIndex]
        onSelect(target)
        scroll.scrollTo(target.id)
        return .handled
    }

    private func selectBoundary(first: Bool, scroll: ScrollViewProxy) -> KeyPress.Result {
        guard let target = first ? items.first : items.last else { return .ignored }
        onSelect(target)
        scroll.scrollTo(target.id)
        return .handled
    }
}
