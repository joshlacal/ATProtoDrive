import SwiftUI
#if canImport(AppKit)
import AppKit
#endif

/// Centralized semantic styling tokens mapped directly to `DESIGN.md`.
///
/// Adapts natively to macOS Light and Dark appearances without hardcoded RGB
/// literals or third-party dependencies so previews, unit tests, and Finder
/// File Provider extensions can share a single source of truth.
public enum DriveTheme {
    // MARK: - Surfaces & Structural Chrome

    /// Primary content canvas (`#1c1c1e` in Dark Mode / native `windowBackgroundColor`).
    public static var workspaceCanvas: Color {
        #if canImport(AppKit)
        Color(nsColor: .windowBackgroundColor)
        #else
        Color.primary.opacity(0.03)
        #endif
    }

    /// Translucent left navigation rail material (`#252527` in Dark Mode).
    public static var sidebarMaterial: Material {
        .regularMaterial
    }

    /// Quiet recessed fill for capsule search inputs, segmented toggles, and controls.
    public static var elevatedControlFill: AnyShapeStyle {
        AnyShapeStyle(.quaternary.opacity(0.65))
    }

    /// Resting surface tint for unselected grid tiles (`Color.secondary.opacity(0.06)`).
    public static var subtleSurfaceFill: Color {
        Color.secondary.opacity(0.06)
    }

    /// Subtle hover fill for compact interactive rows.
    public static var hoverFill: Color {
        Color.secondary.opacity(0.10)
    }

    /// Crisp `1px` structural hairline divider color (`separatorColor`).
    public static var hairlineDivider: Color {
        #if canImport(AppKit)
        Color(nsColor: .separatorColor)
        #else
        Color.secondary.opacity(0.25)
        #endif
    }

    /// Native control and text-input surface (`textBackgroundColor`).
    public static var inputSurface: Color {
        #if canImport(AppKit)
        Color(nsColor: .textBackgroundColor)
        #else
        Color.secondary.opacity(0.10)
        #endif
    }

    // MARK: - Accent & Interactive Roles

    /// Semantic system accent blue (`Color.accentColor`).
    public static var systemAccent: Color {
        Color.accentColor
    }

    /// Soft semantic accent fill for selected grid tiles and drop targets (`14%` opacity).
    public static var selectionFill: Color {
        Color.accentColor.opacity(0.14)
    }

    /// Folder drop highlight fill (`12%` opacity).
    public static var dropTargetFill: Color {
        Color.accentColor.opacity(0.12)
    }

    /// Marquee selection overlay fill (`16%` opacity).
    public static var marqueeFill: Color {
        Color.accentColor.opacity(0.16)
    }

    /// Semantic high-contrast foreground for text and icons over a solid `systemAccent` fill.
    public static var onAccentForeground: Color {
        #if canImport(AppKit)
        Color(nsColor: .alternateSelectedControlTextColor)
        #else
        Color.primary
        #endif
    }

    /// Secondary foreground for subtle glyphs and metadata over a solid `systemAccent` fill.
    public static var onAccentSecondaryForeground: Color {
        onAccentForeground.opacity(0.85)
    }

    /// Signature filled folder icon gradient (`.cyan.gradient`).
    public static var folderCyanGradient: AnyGradient {
        Color.cyan.gradient
    }

    /// Encrypted `.atdlock` archive and Labyrinth vault shield gradient (`.indigo.gradient`).
    public static var vaultIndigoGradient: AnyGradient {
        Color.indigo.gradient
    }

    // MARK: - Functional States

    /// Active Labyrinth end-to-end encryption and verified status (`.green`).
    public static var encryptedGreen: Color {
        Color.green
    }

    /// Starred item badge color (`.yellow`).
    public static var starGold: Color {
        Color.yellow
    }

    /// Rollback repair, dropped items, and version conflict warning color (`.orange`).
    public static var conflictAmber: Color {
        Color.orange
    }

    /// Vault unlock failures and destructive delete confirmation color (`.red`).
    public static var destructiveRed: Color {
        Color.red
    }

    // MARK: - Spatial Rhythm (4pt / 8pt Grid)

    public enum Spacing {
        public static let xs: CGFloat = 4
        public static let sm: CGFloat = 8
        public static let md: CGFloat = 12
        public static let lg: CGFloat = 16
        public static let toolbarHorizontal: CGFloat = 18
        public static let toolbarVertical: CGFloat = 14
    }

    public enum Radius {
        public static let control: CGFloat = 6
        public static let card: CGFloat = 8
        public static let tile: CGFloat = 12
    }
}
