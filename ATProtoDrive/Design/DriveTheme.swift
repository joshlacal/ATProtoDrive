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

    /// Semantic secondary control background (`controlBackgroundColor`) for solid, Reduce-Transparency-safe chrome.
    public static var controlSurface: Color {
        #if canImport(AppKit)
        Color(nsColor: .controlBackgroundColor)
        #else
        Color.secondary.opacity(0.08)
        #endif
    }

    /// Calibrated header/toolbar chrome fill that honors Light/Dark polarity and Reduce Transparency.
    public static func chromeFill(
        colorScheme: ColorScheme,
        reduceTransparency: Bool = false
    ) -> Color {
        if reduceTransparency {
            return controlSurface
        }
        return colorScheme == .dark
            ? Color.white.opacity(0.04)
            : Color.black.opacity(0.03)
    }

    /// Calibrated subtle footer/status-bar chrome fill.
    public static func footerFill(
        colorScheme: ColorScheme,
        reduceTransparency: Bool = false
    ) -> Color {
        if reduceTransparency {
            return controlSurface
        }
        return colorScheme == .dark
            ? Color.white.opacity(0.035)
            : Color.black.opacity(0.025)
    }

    /// Calibrated recessed surface for code blocks, recovery/URI boxes, filter capsules, and preview frames.
    public static func recessedFill(
        colorScheme: ColorScheme,
        reduceTransparency: Bool = false
    ) -> Color {
        if reduceTransparency {
            return controlSurface
        }
        return colorScheme == .dark
            ? Color.white.opacity(0.065)
            : Color.black.opacity(0.045)
    }

    /// Unfocused selection highlight matching macOS AppKit `unemphasizedSelectedContentBackgroundColor`.
    public static func inactiveSelectionFill(colorScheme: ColorScheme) -> Color {
        #if canImport(AppKit)
        Color(nsColor: .unemphasizedSelectedContentBackgroundColor)
        #else
        colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.10)
        #endif
    }

    /// Hairline divider color boosted when macOS Increase Contrast is active.
    public static func hairlineColor(contrast: ColorSchemeContrast) -> Color {
        if contrast == .increased {
            return Color.primary.opacity(0.32)
        }
        return hairlineDivider
    }

    /// Focus ring stroke color per `DESIGN.md` (`2pt` accent ring, boosted in Increased Contrast).
    public static func focusRingColor(contrast: ColorSchemeContrast) -> Color {
        contrast == .increased ? systemAccent : systemAccent.opacity(0.82)
    }

    /// Semantic surface tint for status/warning/error banners calibrated for Light & Dark legibility.
    public static func bannerFill(
        for tint: Color,
        colorScheme: ColorScheme,
        contrast: ColorSchemeContrast = .standard,
        reduceTransparency: Bool = false
    ) -> Color {
        if reduceTransparency {
            return controlSurface
        }
        let base: Double = colorScheme == .dark ? 0.14 : 0.10
        return tint.opacity(contrast == .increased ? base + 0.08 : base)
    }

    /// Semantic pill background tint calibrated for Light & Dark legibility.
    public static func badgeFill(
        for tint: Color,
        colorScheme: ColorScheme,
        contrast: ColorSchemeContrast = .standard
    ) -> Color {
        let base: Double = colorScheme == .dark ? 0.18 : 0.12
        return tint.opacity(contrast == .increased ? base + 0.08 : base)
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

    // MARK: - Polarity-Calibrated Diff Tokens

    public enum Diff {
        public static func addedInk(colorScheme: ColorScheme) -> Color {
            #if canImport(AppKit)
            colorScheme == .dark
                ? Color(nsColor: .systemGreen)
                : Color(red: 0.08, green: 0.46, blue: 0.18)
            #else
            Color.green
            #endif
        }

        public static func removedInk(colorScheme: ColorScheme) -> Color {
            #if canImport(AppKit)
            colorScheme == .dark
                ? Color(nsColor: .systemRed)
                : Color(red: 0.72, green: 0.11, blue: 0.14)
            #else
            Color.red
            #endif
        }

        public static func changedInk(colorScheme: ColorScheme) -> Color {
            #if canImport(AppKit)
            colorScheme == .dark
                ? Color(nsColor: .systemOrange)
                : Color(red: 0.68, green: 0.36, blue: 0.0)
            #else
            Color.orange
            #endif
        }

        public static func addedFill(colorScheme: ColorScheme, contrast: ColorSchemeContrast = .standard) -> Color {
            let alpha: Double = colorScheme == .dark ? 0.15 : 0.11
            return encryptedGreen.opacity(contrast == .increased ? alpha + 0.08 : alpha)
        }

        public static func removedFill(colorScheme: ColorScheme, contrast: ColorSchemeContrast = .standard) -> Color {
            let alpha: Double = colorScheme == .dark ? 0.16 : 0.11
            return destructiveRed.opacity(contrast == .increased ? alpha + 0.08 : alpha)
        }

        public static func addedGutterFill(colorScheme: ColorScheme, contrast: ColorSchemeContrast = .standard) -> Color {
            let alpha: Double = colorScheme == .dark ? 0.24 : 0.18
            return encryptedGreen.opacity(contrast == .increased ? alpha + 0.08 : alpha)
        }

        public static func removedGutterFill(colorScheme: ColorScheme, contrast: ColorSchemeContrast = .standard) -> Color {
            let alpha: Double = colorScheme == .dark ? 0.25 : 0.18
            return destructiveRed.opacity(contrast == .increased ? alpha + 0.08 : alpha)
        }

        public static func gutterSurface(colorScheme: ColorScheme, reduceTransparency: Bool = false) -> Color {
            if reduceTransparency {
                return DriveTheme.controlSurface
            }
            return colorScheme == .dark
                ? Color.white.opacity(0.03)
                : Color.black.opacity(0.025)
        }

        public static func emptySlotFill(colorScheme: ColorScheme) -> Color {
            colorScheme == .dark
                ? Color.white.opacity(0.025)
                : Color.black.opacity(0.03)
        }
    }

    // MARK: - Polarity-Calibrated Syntax Tokens

    public enum Syntax {
        public static func string(colorScheme: ColorScheme) -> Color {
            colorScheme == .dark
                ? Color.cyan
                : Color(red: 0.0, green: 0.44, blue: 0.56)
        }

        public static func number(colorScheme: ColorScheme) -> Color {
            colorScheme == .dark
                ? Color.orange
                : Color(red: 0.68, green: 0.34, blue: 0.0)
        }

        public static func boolean(colorScheme: ColorScheme) -> Color {
            colorScheme == .dark
                ? Color(red: 0.78, green: 0.55, blue: 0.98)
                : Color(red: 0.45, green: 0.16, blue: 0.68)
        }
    }

    // MARK: - Typography Helpers

    public enum Typography {
        public static let monoBody: Font = .system(.body, design: .monospaced)
        public static let monoCallout: Font = .system(.callout, design: .monospaced)
        public static let monoCaption: Font = .system(.caption, design: .monospaced)
        public static let monoCaption2: Font = .system(.caption2, design: .monospaced)
    }

    // MARK: - Motion Helpers (Reduce Motion Safe)

    public enum Motion {
        public static func quick(reduceMotion: Bool) -> Animation? {
            reduceMotion ? nil : .easeOut(duration: 0.14)
        }

        public static func standard(reduceMotion: Bool) -> Animation? {
            reduceMotion ? nil : .easeInOut(duration: 0.20)
        }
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

// MARK: - Reusable Structural Primitives

/// Crisp `1pt` semantic hairline divider aligned with macOS Finder/AppKit chrome.
public struct DriveHairline: View {
    public enum Axis: Sendable {
        case horizontal
        case vertical
    }

    let axis: Axis
    @Environment(\.colorSchemeContrast) private var contrast

    public init(_ axis: Axis = .horizontal) {
        self.axis = axis
    }

    public var body: some View {
        Rectangle()
            .fill(DriveTheme.hairlineColor(contrast: contrast))
            .frame(
                width: axis == .vertical ? 1 : nil,
                height: axis == .horizontal ? 1 : nil
            )
            .accessibilityHidden(true)
    }
}

/// Compact native macOS status badge pill supporting Light/Dark polarity and Increased Contrast.
public struct DriveStatusPill: View {
    let text: String
    let systemImage: String?
    let tint: Color
    let showDot: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    public init(
        _ text: String,
        systemImage: String? = nil,
        tint: Color = .secondary,
        showDot: Bool = false
    ) {
        self.text = text
        self.systemImage = systemImage
        self.tint = tint
        self.showDot = showDot
    }

    public var body: some View {
        HStack(spacing: 4) {
            if showDot {
                Circle()
                    .fill(tint)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
            } else if let systemImage {
                Image(systemName: systemImage)
                    .font(.caption2.weight(.semibold))
            }
            Text(text)
                .font(.caption.weight(.medium))
                .monospacedDigit()
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(
            DriveTheme.badgeFill(for: tint, colorScheme: colorScheme, contrast: contrast),
            in: Capsule()
        )
        .overlay(
            Capsule()
                .strokeBorder(
                    tint.opacity(contrast == .increased ? 0.55 : 0.22),
                    lineWidth: 1
                )
        )
        .fixedSize()
    }
}

/// Quiet keyboard shortcut hint badge (`Esc`, `⌘F`, `← →`) styled for macOS footers.
public struct DriveKeycapHint: View {
    let keys: String
    let label: String

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    public init(_ keys: String, label: String) {
        self.keys = keys
        self.label = label
    }

    public var body: some View {
        HStack(spacing: 4) {
            Text(keys)
                .font(.system(.caption2, design: .monospaced).weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(
                    DriveTheme.recessedFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency),
                    in: RoundedRectangle(cornerRadius: 3)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 3)
                        .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 0.75)
                )
            Text(label)
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .fixedSize()
    }
}

/// Applies the `DESIGN.md` `2pt` system accent focus ring when active, honoring Reduce Motion & Increased Contrast.
public struct DriveFocusRingModifier: ViewModifier {
    let isFocused: Bool
    let cornerRadius: CGFloat

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public func body(content: Content) -> some View {
        content
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius)
                    .strokeBorder(
                        isFocused
                            ? DriveTheme.focusRingColor(contrast: contrast)
                            : DriveTheme.hairlineColor(contrast: contrast),
                        lineWidth: isFocused ? 2 : 1
                    )
                    .animation(DriveTheme.Motion.quick(reduceMotion: reduceMotion), value: isFocused)
            )
    }
}

/// Semantic chrome surface role for `driveChromeBackground(_:)`.
public enum DriveChromeRole: Sendable {
    case header
    case footer
}

/// Applies a calibrated semantic banner fill and optional contrast-boosted tinted border,
/// honoring Light/Dark polarity, Increase Contrast, and Reduce Transparency.
public struct DriveBannerSurfaceModifier: ViewModifier {
    let tint: Color
    let cornerRadius: CGFloat
    let bordered: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    public init(
        tint: Color,
        cornerRadius: CGFloat = DriveTheme.Radius.card,
        bordered: Bool = true
    ) {
        self.tint = tint
        self.cornerRadius = cornerRadius
        self.bordered = bordered
    }

    public func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius)
        content
            .background(
                DriveTheme.bannerFill(
                    for: tint,
                    colorScheme: colorScheme,
                    contrast: contrast,
                    reduceTransparency: reduceTransparency
                ),
                in: shape
            )
            .overlay {
                if bordered {
                    shape.strokeBorder(
                        tint.opacity(contrast == .increased ? 0.55 : 0.28),
                        lineWidth: 1
                    )
                }
            }
    }
}

/// Applies a calibrated recessed surface fill and optional contrast-aware hairline border,
/// honoring Light/Dark polarity, Increase Contrast, and Reduce Transparency.
public struct DriveRecessedSurfaceModifier: ViewModifier {
    let cornerRadius: CGFloat
    let bordered: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    public init(
        cornerRadius: CGFloat = DriveTheme.Radius.card,
        bordered: Bool = true
    ) {
        self.cornerRadius = cornerRadius
        self.bordered = bordered
    }

    public func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius)
        content
            .background(
                DriveTheme.recessedFill(
                    colorScheme: colorScheme,
                    reduceTransparency: reduceTransparency
                ),
                in: shape
            )
            .overlay {
                if bordered {
                    shape.strokeBorder(
                        DriveTheme.hairlineColor(contrast: contrast),
                        lineWidth: 1
                    )
                }
            }
    }
}

/// Applies calibrated header or footer chrome background fill, honoring Light/Dark polarity and Reduce Transparency.
public struct DriveChromeBackgroundModifier: ViewModifier {
    let role: DriveChromeRole

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    public init(role: DriveChromeRole = .header) {
        self.role = role
    }

    public func body(content: Content) -> some View {
        content
            .background(
                role == .header
                    ? DriveTheme.chromeFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency)
                    : DriveTheme.footerFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency)
            )
    }
}

public extension View {
    func driveFocusRing(_ isFocused: Bool, cornerRadius: CGFloat = DriveTheme.Radius.control) -> some View {
        modifier(DriveFocusRingModifier(isFocused: isFocused, cornerRadius: cornerRadius))
    }

    func driveBannerSurface(
        tint: Color,
        cornerRadius: CGFloat = DriveTheme.Radius.card,
        bordered: Bool = true
    ) -> some View {
        modifier(DriveBannerSurfaceModifier(tint: tint, cornerRadius: cornerRadius, bordered: bordered))
    }

    func driveRecessedSurface(
        cornerRadius: CGFloat = DriveTheme.Radius.card,
        bordered: Bool = true
    ) -> some View {
        modifier(DriveRecessedSurfaceModifier(cornerRadius: cornerRadius, bordered: bordered))
    }

    func driveChromeBackground(_ role: DriveChromeRole = .header) -> some View {
        modifier(DriveChromeBackgroundModifier(role: role))
    }

    func driveMonospacedDigits() -> some View {
        monospacedDigit()
    }
}
