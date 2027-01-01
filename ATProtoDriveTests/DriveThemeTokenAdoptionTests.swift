import Foundation
import SwiftUI
import Testing
@testable import ATProtoDrive
#if canImport(AppKit)
import AppKit
#endif

@Suite("DriveTheme contrast and transparency token adoption")
struct DriveThemeTokenAdoptionTests {
    private static let migratedWorkspaceRelativePaths: [String] = [
        "ATProtoDrive/Transfers/ActivityView.swift",
        "ATProtoDrive/Drive/DriveRecoveryView.swift",
        "ATProtoDrive/Drive/DriveWorkspaceLensViews.swift",
        "ATProtoDrive/Drive/TeamDrivesAccountView.swift",
        "ATProtoDrive/Drive/DriveFinderUpdateSheet.swift",
        "ATProtoDrive/Drive/DriveArchiveSheet.swift",
        "ATProtoDrive/Drive/DriveRepairView.swift",
        "ATProtoDrive/Backups/BackupsView.swift",
        "ATProtoDrive/Drive/DriveAccountView.swift",
        "ATProtoDrive/AccountViews/ServerAndAccountView.swift",
    ]

    #if canImport(AppKit)
    private static func alphaComponent(of color: Color, appearanceName: NSAppearance.Name) -> CGFloat {
        let appearance = NSAppearance(named: appearanceName)
        var alpha: CGFloat = 0
        appearance?.performAsCurrentDrawingAppearance {
            let resolved = NSColor(color).usingColorSpace(.sRGB) ?? NSColor(color)
            alpha = resolved.alphaComponent
        }
        return alpha
    }
    #endif

    @Test func chromeFooterAndRecessedFillsHonorReduceTransparency() {
        #expect(DriveTheme.chromeFill(colorScheme: .light, reduceTransparency: true) == DriveTheme.controlSurface)
        #expect(DriveTheme.chromeFill(colorScheme: .dark, reduceTransparency: true) == DriveTheme.controlSurface)
        #expect(DriveTheme.footerFill(colorScheme: .light, reduceTransparency: true) == DriveTheme.controlSurface)
        #expect(DriveTheme.footerFill(colorScheme: .dark, reduceTransparency: true) == DriveTheme.controlSurface)
        #expect(DriveTheme.recessedFill(colorScheme: .light, reduceTransparency: true) == DriveTheme.controlSurface)
        #expect(DriveTheme.recessedFill(colorScheme: .dark, reduceTransparency: true) == DriveTheme.controlSurface)
        #expect(DriveTheme.chromeFill(colorScheme: .light, reduceTransparency: false) != DriveTheme.chromeFill(colorScheme: .dark, reduceTransparency: false))
        #expect(DriveTheme.footerFill(colorScheme: .light, reduceTransparency: false) != DriveTheme.footerFill(colorScheme: .dark, reduceTransparency: false))
        #expect(DriveTheme.recessedFill(colorScheme: .light, reduceTransparency: false) != DriveTheme.recessedFill(colorScheme: .dark, reduceTransparency: false))
    }

    @Test func bannerAndBadgeFillsRespondToContrastPolarityAndReduceTransparency() {
        let tints: [Color] = [
            DriveTheme.conflictAmber,
            DriveTheme.destructiveRed,
            DriveTheme.encryptedGreen,
            DriveTheme.systemAccent,
        ]
        for tint in tints {
            #expect(
                DriveTheme.bannerFill(for: tint, colorScheme: .light, contrast: .standard, reduceTransparency: true)
                    == DriveTheme.controlSurface
            )
            #expect(
                DriveTheme.bannerFill(for: tint, colorScheme: .dark, contrast: .increased, reduceTransparency: true)
                    == DriveTheme.controlSurface
            )
            #expect(
                DriveTheme.bannerFill(for: tint, colorScheme: .light, contrast: .increased, reduceTransparency: false)
                    != DriveTheme.bannerFill(for: tint, colorScheme: .light, contrast: .standard, reduceTransparency: false)
            )
            #expect(
                DriveTheme.bannerFill(for: tint, colorScheme: .dark, contrast: .increased, reduceTransparency: false)
                    != DriveTheme.bannerFill(for: tint, colorScheme: .dark, contrast: .standard, reduceTransparency: false)
            )
            #expect(
                DriveTheme.badgeFill(for: tint, colorScheme: .light, contrast: .increased)
                    != DriveTheme.badgeFill(for: tint, colorScheme: .light, contrast: .standard)
            )
            #expect(
                DriveTheme.badgeFill(for: tint, colorScheme: .dark, contrast: .increased)
                    != DriveTheme.badgeFill(for: tint, colorScheme: .dark, contrast: .standard)
            )
        }

        #if canImport(AppKit)
        let lightStandardBanner = Self.alphaComponent(
            of: DriveTheme.bannerFill(for: DriveTheme.conflictAmber, colorScheme: .light, contrast: .standard, reduceTransparency: false),
            appearanceName: .aqua
        )
        let lightIncreasedBanner = Self.alphaComponent(
            of: DriveTheme.bannerFill(for: DriveTheme.conflictAmber, colorScheme: .light, contrast: .increased, reduceTransparency: false),
            appearanceName: .aqua
        )
        #expect(lightIncreasedBanner > lightStandardBanner)

        let darkStandardBadge = Self.alphaComponent(
            of: DriveTheme.badgeFill(for: DriveTheme.encryptedGreen, colorScheme: .dark, contrast: .standard),
            appearanceName: .darkAqua
        )
        let darkIncreasedBadge = Self.alphaComponent(
            of: DriveTheme.badgeFill(for: DriveTheme.encryptedGreen, colorScheme: .dark, contrast: .increased),
            appearanceName: .darkAqua
        )
        #expect(darkIncreasedBadge > darkStandardBadge)
        #endif
    }

    @Test func hairlineFocusRingAndDiffFillsRespondToContrast() {
        #expect(DriveTheme.hairlineColor(contrast: .standard) == DriveTheme.hairlineDivider)
        #expect(DriveTheme.hairlineColor(contrast: .increased) != DriveTheme.hairlineDivider)
        #expect(DriveTheme.focusRingColor(contrast: .increased) == DriveTheme.systemAccent)
        #expect(DriveTheme.focusRingColor(contrast: .standard) != DriveTheme.focusRingColor(contrast: .increased))
        #expect(
            DriveTheme.Diff.addedFill(colorScheme: .light, contrast: .increased)
                != DriveTheme.Diff.addedFill(colorScheme: .light, contrast: .standard)
        )
        #expect(
            DriveTheme.Diff.removedFill(colorScheme: .dark, contrast: .increased)
                != DriveTheme.Diff.removedFill(colorScheme: .dark, contrast: .standard)
        )
    }

    @MainActor @Test func surfaceModifiersConstructCleanly() {
        let banner = Text("Banner")
            .driveBannerSurface(tint: DriveTheme.conflictAmber)
        let unborderedBanner = Text("Strip")
            .driveBannerSurface(tint: DriveTheme.destructiveRed, cornerRadius: 0, bordered: false)
        let recessed = Text("Recessed")
            .driveRecessedSurface()
        let header = Text("Header")
            .driveChromeBackground(.header)
        let footer = Text("Footer")
            .driveChromeBackground(.footer)

        _ = (banner, unborderedBanner, recessed, header, footer)
    }

    @Test func migratedWorkspaceViewsAvoidRawMaterialsAndHardcodedOpacityFills() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        let forbiddenPatterns: [(name: String, regex: String)] = [
            ("raw .background(.bar)", #"\.background\(\.bar\)"#),
            ("unboosted DriveTheme.hairlineDivider", #"DriveTheme\.hairlineDivider\b"#),
            ("hardcoded 0.08-0.14 tint opacity fill", #"\.opacity\(0\.(0[89]|1[0-4])\)"#),
            ("raw .quaternary.opacity fill", #"\.quaternary\.opacity\("#),
            ("hardcoded DriveTheme.inputSurface.opacity fill", #"DriveTheme\.inputSurface\.opacity\("#),
        ]

        var violations: [String] = []
        for relativePath in Self.migratedWorkspaceRelativePaths {
            let fileURL = repoRoot.appendingPathComponent(relativePath)
            let source = try String(contentsOf: fileURL, encoding: .utf8)
            let lines = source.components(separatedBy: .newlines)

            for (index, line) in lines.enumerated() {
                for pattern in forbiddenPatterns {
                    if line.range(of: pattern.regex, options: .regularExpression) != nil {
                        violations.append("\(relativePath):\(index + 1) matches \(pattern.name): \(line.trimmingCharacters(in: .whitespaces))")
                    }
                }
            }
        }

        #expect(violations.isEmpty, "Found DriveTheme token regressions:\n\(violations.joined(separator: "\n"))")
    }
}
