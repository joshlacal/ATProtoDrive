import FileProvider
import Foundation
import os
import Testing
import UniformTypeIdentifiers
@testable import ATProtoDrive
@testable import DriveCore

@Suite("Unified Drive quarantine and preview-trust policy")
struct DriveTrustPolicyTests {
    private static func makeTeamDriveMetadata() -> TeamDriveMetadata {
        let suffix = UUID().uuidString.lowercased()
        let groupDID = "did:plc:team-\(suffix)"
        return TeamDriveMetadata(
            spaceURI: "at://\(groupDID)/app.spaces.space/main",
            groupDID: groupDID,
            groupHandle: "team-\(suffix).test",
            groupDisplayName: "Design Team",
            driveName: "Shared Assets",
            roleGrants: [],
            publicRead: false,
            unlisted: false
        )
    }

    @MainActor
    private static func waitUntil(
        timeout: Duration = .seconds(5),
        condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: - Origin Classification & Allowlist

    @Test("classifies local/personal vs cross-boundary origins consistently")
    func originClassificationPolicy() {
        #expect(!DriveTrustOrigin.localPersonal.isCrossBoundary)
        #expect(!DriveTrustOrigin.localPersonal.requiresQuarantine)
        #expect(!DriveTrustOrigin.localPersonal.enforcesPassivePreviewAllowlist)
        #expect(DriveTrustOrigin.localPersonal.allowsPreviewAutostart)

        #expect(!DriveTrustOrigin.personalCloud.isCrossBoundary)
        #expect(!DriveTrustOrigin.personalCloud.requiresQuarantine)
        #expect(!DriveTrustOrigin.personalCloud.enforcesPassivePreviewAllowlist)
        #expect(DriveTrustOrigin.personalCloud.allowsPreviewAutostart)

        let crossBoundary: [DriveTrustOrigin] = [
            .teamSharedDrive,
            .sharedCopy,
            .archive,
            .remoteConflict,
            .cloudFileProvider
        ]
        for origin in crossBoundary {
            #expect(origin.isCrossBoundary)
            #expect(origin.requiresQuarantine)
            #expect(origin.enforcesPassivePreviewAllowlist)
            #expect(!origin.allowsPreviewAutostart)
        }
    }

    @Test("passive-format allowlist allows safe passive formats and blocks active or disguised formats")
    func passivePreviewAllowlistAndContentInspection() {
        let allowedNames = [
            "photo.png", "scan.jpg", "photo.jpeg", "anim.gif", "hero.webp",
            "print.tiff", "bitmap.bmp", "capture.heic", "modern.avif",
            "contract.pdf", "readme.txt", "notes.log",
            "clip.mp3", "voice.wav", "audio.ogg", "podcast.m4a",
            "demo.mp4", "screen.mov", "stream.webm"
        ]
        for name in allowedNames {
            #expect(DrivePreviewTrustPolicy.isSafePreviewFileName(name), "Expected \(name) to be allowlisted")
        }

        let blockedNames = [
            "index.html", "page.htm", "doc.xhtml", "vector.svg", "icon.svgz",
            "saved.webarchive", "payload.sh", "run.zsh", "install.command",
            "script.py", "app.js", "module.mjs", "macro.scpt", "config.plist",
            "installer.pkg", "volume.dmg", "App.app", "shortcut.webloc",
            "noextension", "archive.zip", "binary.exe"
        ]
        for name in blockedNames {
            #expect(!DrivePreviewTrustPolicy.isSafePreviewFileName(name), "Expected \(name) to be blocked")
        }

        // Content inspection rejects disguised active payloads even under a safe extension.
        #expect(DrivePreviewTrustPolicy.isSafePreviewContent(Data("plain text notes".utf8), fileName: "notes.txt"))
        #expect(!DrivePreviewTrustPolicy.isSafePreviewContent(Data("<!DOCTYPE html><html><script>alert(1)</script></html>".utf8), fileName: "disguised.txt"))
        #expect(!DrivePreviewTrustPolicy.isSafePreviewContent(Data("  <svg onload=alert(1)></svg>".utf8), fileName: "disguised.txt"))
        #expect(!DrivePreviewTrustPolicy.isSafePreviewContent(Data("#!/bin/sh\necho pwned\n".utf8), fileName: "disguised.txt"))
        #expect(!DrivePreviewTrustPolicy.isSafePreviewContent(Data([0xCF, 0xFA, 0xED, 0xFE, 0x00, 0x00]), fileName: "binary.png"))
        #expect(!DrivePreviewTrustPolicy.isSafePreviewContent(Data("bplist00\u{00}".utf8), fileName: "archive.txt"))

        // Plain UTF-8 in-app SwiftUI text previews allow .md/.json/.csv/.swift/etc. without widening Quick Look.
        let inAppTextOnlyNames = [
            "README.md", "notes.markdown", "config.json", "table.csv",
            "App.swift", "settings.yaml", "ci.yml", "Cargo.toml", "lib.rs"
        ]
        for name in inAppTextOnlyNames {
            #expect(
                DrivePreviewTrustPolicy.isSafeInAppTextPreviewFileName(name),
                "Expected \(name) to be allowed for plain UTF-8 in-app SwiftUI text preview"
            )
            #expect(
                !DrivePreviewTrustPolicy.isSafePreviewFileName(name),
                "Expected \(name) to remain outside the strict Quick Look passive allowlist"
            )
        }
        for name in blockedNames {
            #expect(
                !DrivePreviewTrustPolicy.isSafeInAppTextPreviewFileName(name),
                "Expected active/binary format \(name) to remain blocked for in-app text preview"
            )
        }
        #expect(DrivePreviewTrustPolicy.isValidUTF8TextPrefix(Data("# Heading\nHello 🌍".utf8)))
        #expect(DrivePreviewTrustPolicy.isValidUTF8TextPrefix(Data("Hello 🌍".utf8), maxBytes: 8))
        #expect(!DrivePreviewTrustPolicy.isValidUTF8TextPrefix(Data("null\u{00}byte".utf8)))
        #expect(!DrivePreviewTrustPolicy.isValidUTF8TextPrefix(Data([0xFF, 0xFE, 0x00, 0x01])))
    }

    @Test("DriveQLPreviewRepresentable defaults autostarts to false")
    func quickLookRepresentableAutostartsDefault() {
        let representable = DriveQLPreviewRepresentable(url: nil)
        #expect(!representable.autostarts)

        let untrusted = DriveQLPreviewRepresentable(
            url: nil,
            autostarts: DriveTrustOrigin.teamSharedDrive.allowsPreviewAutostart
        )
        #expect(!untrusted.autostarts)

        let local = DriveQLPreviewRepresentable(
            url: nil,
            autostarts: DriveTrustOrigin.localPersonal.allowsPreviewAutostart
        )
        #expect(local.autostarts)
    }

    // MARK: - DriveFiles.export & DriveFiles.exportPromise

    @Test("DriveFiles.export applies verified quarantine to every regular file in a folder tree for cross-boundary origins")
    func exportAppliesQuarantineAcrossNestedTree() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        var catalog = DriveCatalog()
        let folderID = try catalog.createFolder(named: "SharedFolder", parent: nil)
        let first = try await DriveFiles.text("hello team", named: "Notes.txt", parent: folderID, catalog: catalog, storage: dir.disk)
        let second = try await DriveFiles.text("<script>alert(1)</script>", named: "Index.html", parent: folderID, catalog: first.catalog, storage: dir.disk)

        let exportRoot = dir.root.appendingPathComponent("Export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: exportRoot, withIntermediateDirectories: true)

        let appliedPaths = OSAllocatedUnfairLock(initialState: Set<String>())
        let exported = try await DriveFiles.export(
            second.catalog,
            from: dir.disk,
            to: exportRoot,
            trustOrigin: .teamSharedDrive,
            applyQuarantine: { url in
                try DriveQuarantine.applyAttribute(to: url)
                appliedPaths.withLock { $0.insert(url.lastPathComponent) }
            }
        )

        #expect(appliedPaths.withLock { $0 } == Set(["SharedFolder", "Notes.txt", "Index.html"]))
        let notesURL = exported.appendingPathComponent("Notes.txt")
        let htmlURL = exported.appendingPathComponent("Index.html")
        #expect(DriveQuarantine.hasAttribute(at: notesURL))
        #expect(DriveQuarantine.hasAttribute(at: htmlURL))
    }

    @Test("DriveFiles.export and exportPromise fail closed and leave no artifacts when quarantine fails")
    func exportFailsClosedOnQuarantineFailure() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let saved = try await DriveFiles.text("payload", named: "Report.txt", parent: nil, catalog: DriveCatalog(), storage: dir.disk)
        let exportRoot = dir.root.appendingPathComponent("FailClosed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: exportRoot, withIntermediateDirectories: true)

        let failingQuarantine: DriveQuarantine.Applier = { url in
            throw DriveError.quarantineFailed(path: url.path, reason: "injected failure")
        }

        await #expect(throws: DriveError.self) {
            _ = try await DriveFiles.export(
                saved.catalog,
                from: dir.disk,
                to: exportRoot,
                trustOrigin: .sharedCopy,
                applyQuarantine: failingQuarantine
            )
        }
        let remainingAfterExport = try FileManager.default.contentsOfDirectory(atPath: exportRoot.path)
        #expect(remainingAfterExport.isEmpty)

        let promiseDest = exportRoot.appendingPathComponent("Report.txt")
        await #expect(throws: DriveError.self) {
            try await DriveFiles.exportPromise(
                saved.catalog,
                from: dir.disk,
                to: promiseDest,
                trustOrigin: .teamSharedDrive,
                applyQuarantine: failingQuarantine
            )
        }
        #expect(!FileManager.default.fileExists(atPath: promiseDest.path))
        let remainingAfterPromise = try FileManager.default.contentsOfDirectory(atPath: exportRoot.path)
        #expect(remainingAfterPromise.isEmpty)
    }

    // MARK: - DriveArchive.extract & DriveArchive.extractPreviewFile

    @Test("DriveArchive.extract quarantines extracted files and fails closed on quarantine failure")
    func archiveExtractQuarantinesAndFailsClosed() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let saved = try await DriveFiles.text("archived note", named: "Note.txt", parent: nil, catalog: DriveCatalog(), storage: dir.disk)
        let code = try LabyrinthFrames.generateCode()
        let archive = try await DriveArchive.export(.drive(saved.catalog, dir.disk), code: code, to: dir.root)
        let summary = try await DriveArchive.inspect(archive, code: code)

        let okDest = dir.root.appendingPathComponent("ArchiveOK-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: okDest, withIntermediateDirectories: true)
        let extracted = try await DriveArchive.extract(archive, code: code, verified: summary, to: okDest)
        #expect(DriveQuarantine.hasAttribute(at: extracted))

        let failDest = dir.root.appendingPathComponent("ArchiveFail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: failDest, withIntermediateDirectories: true)
        await #expect(throws: DriveError.self) {
            _ = try await DriveArchive.extract(
                archive,
                code: code,
                verified: summary,
                to: failDest,
                applyQuarantine: { url in
                    throw DriveError.quarantineFailed(path: url.path, reason: "injected failure")
                }
            )
        }
        let leftover = try FileManager.default.contentsOfDirectory(atPath: failDest.path)
        #expect(leftover.isEmpty)
    }

    @Test("DriveArchive.extractPreviewFile blocks active or disguised formats and quarantines safe previews fail-closed")
    func archivePreviewEnforcesAllowlistAndQuarantine() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let safe = try await DriveFiles.text("safe content", named: "Safe.txt", parent: nil, catalog: DriveCatalog(), storage: dir.disk)
        let safeID = try #require(safe.selection.first)
        let html = try await DriveFiles.text("<html><script>alert(1)</script></html>", named: "Page.html", parent: nil, catalog: safe.catalog, storage: dir.disk)
        let htmlID = try #require(html.selection.first)
        let disguised = try await DriveFiles.text("<!DOCTYPE html><script>alert(1)</script>", named: "Disguised.txt", parent: nil, catalog: html.catalog, storage: dir.disk)
        let disguisedID = try #require(disguised.selection.first)

        let code = try LabyrinthFrames.generateCode()
        let archive = try await DriveArchive.export(.drive(disguised.catalog, dir.disk), code: code, to: dir.root)
        let summary = try await DriveArchive.inspect(archive, code: code)

        // Safe passive file succeeds with verified quarantine.
        let preview = try await DriveArchive.extractPreviewFile(archive, code: code, verified: summary, itemID: safeID)
        defer { try? FileManager.default.removeItem(at: preview.directory) }
        #expect(DriveQuarantine.hasAttribute(at: preview.file))

        // Active HTML format is blocked before Quick Look.
        await #expect(throws: DriveError.previewFormatNotAllowed(fileName: "Page.html", format: ".html")) {
            _ = try await DriveArchive.extractPreviewFile(archive, code: code, verified: summary, itemID: htmlID)
        }

        // Disguised HTML inside .txt is blocked by content inspection and cleaned up.
        await #expect(throws: DriveError.previewFormatNotAllowed(fileName: "Disguised.txt", format: ".txt")) {
            _ = try await DriveArchive.extractPreviewFile(archive, code: code, verified: summary, itemID: disguisedID)
        }

        // Quarantine failure fails closed and deletes the temporary preview file.
        let recordedPath = OSAllocatedUnfairLock<URL?>(initialState: nil)
        await #expect(throws: DriveError.self) {
            _ = try await DriveArchive.extractPreviewFile(
                archive,
                code: code,
                verified: summary,
                itemID: safeID,
                applyQuarantine: { url in
                    recordedPath.withLock { $0 = url }
                    throw DriveError.quarantineFailed(path: url.path, reason: "injected failure")
                }
            )
        }
        if let failedURL = recordedPath.withLock({ $0 }) {
            #expect(!FileManager.default.fileExists(atPath: failedURL.path))
        }
    }

    // MARK: - DriveBrowser Inline, Version, and Conflict Previews

    @MainActor
    @Test("Team Shared Drive and Shared Copy block active inline previews and quarantine safe passive previews")
    func teamDriveAndSharedCopyInlinePreviewPolicy() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let library = DriveLibrary(root: dir.root, isSample: true)
        let safeStep = try await DriveFiles.text("team notes", named: "Notes.txt", parent: nil, catalog: DriveCatalog(), storage: library.disk)
        let safeID = try #require(safeStep.selection.first)
        let htmlStep = try await DriveFiles.text("<html><body>active</body></html>", named: "Attack.html", parent: nil, catalog: safeStep.catalog, storage: library.disk)
        let htmlID = try #require(htmlStep.selection.first)
        let svgStep = try await DriveFiles.text("<svg onload=\"alert(1)\"></svg>", named: "Graphic.svg", parent: nil, catalog: htmlStep.catalog, storage: library.disk)
        let svgID = try #require(svgStep.selection.first)
        let scriptStep = try await DriveFiles.text("#!/bin/sh\nid\n", named: "Run.sh", parent: nil, catalog: svgStep.catalog, storage: library.disk)
        let scriptID = try #require(scriptStep.selection.first)

        let teamBrowser = DriveBrowser(
            storage: library.disk,
            library: library,
            queue: .inMemory(),
            teamDrive: Self.makeTeamDriveMetadata(),
            locksRoot: dir.root.appendingPathComponent("Locks"),
            syncStateRoot: dir.root.appendingPathComponent("SyncState"),
            vaultKeyStore: InMemoryDriveVaultKeyStore()
        )
        defer { teamBrowser.clearPreview() }
        await teamBrowser.load(synchronize: false)
        #expect(teamBrowser.trustOrigin == .teamSharedDrive)

        // Active formats never set `preview` or create a preview directory; they expose `blockedPreviewNotice`.
        for blockedID in [htmlID, svgID, scriptID] {
            let item = try #require(teamBrowser.catalog.items[blockedID])
            teamBrowser.selection = [blockedID]
            teamBrowser.openInlinePreview(for: item)
            #expect(teamBrowser.preview == nil)
            #expect(teamBrowser.previewDirectory == nil)
            let notice = try #require(teamBrowser.blockedPreviewNotice)
            #expect(notice.fileName == item.name)
            #expect(notice.origin == .teamSharedDrive)
        }

        // Safe passive format previews with verified quarantine.
        let safeItem = try #require(teamBrowser.catalog.items[safeID])
        teamBrowser.selection = [safeID]
        teamBrowser.openInlinePreview(for: safeItem)
        try await Self.waitUntil { teamBrowser.preview != nil || teamBrowser.problem != nil }
        let previewURL = try #require(teamBrowser.preview)
        #expect(teamBrowser.blockedPreviewNotice == nil)
        #expect(DriveQuarantine.hasAttribute(at: previewURL))

        // Shared Copy (readOnly) enforces the same trust boundary.
        let sharedCopyBrowser = DriveBrowser(
            storage: library.disk,
            library: library,
            queue: .inMemory(),
            readOnly: true,
            locksRoot: dir.root.appendingPathComponent("Locks"),
            syncStateRoot: dir.root.appendingPathComponent("SyncState"),
            vaultKeyStore: InMemoryDriveVaultKeyStore()
        )
        defer { sharedCopyBrowser.clearPreview() }
        await sharedCopyBrowser.load(synchronize: false)
        #expect(sharedCopyBrowser.trustOrigin == .sharedCopy)

        let htmlItem = try #require(sharedCopyBrowser.catalog.items[htmlID])
        sharedCopyBrowser.selection = [htmlID]
        sharedCopyBrowser.openInlinePreview(for: htmlItem)
        #expect(sharedCopyBrowser.preview == nil)
        #expect(sharedCopyBrowser.blockedPreviewNotice?.origin == .sharedCopy)
    }

    @MainActor
    @Test("Team Shared Drive and Shared Copy allow plain UTF-8 in-app SwiftUI text previews while blocking Quick Look Pop Out")
    func teamDriveAllowsInAppUTF8TextPreviewButBlocksQuickLookPopOut() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let library = DriveLibrary(root: dir.root, isSample: true)
        let mdStep = try await DriveFiles.text("# Release Notes\nAll checks passed.", named: "README.md", parent: nil, catalog: DriveCatalog(), storage: library.disk)
        let mdID = try #require(mdStep.selection.first)
        let jsonStep = try await DriveFiles.text("{\"ok\": true}\n", named: "Config.json", parent: nil, catalog: mdStep.catalog, storage: library.disk)
        let jsonID = try #require(jsonStep.selection.first)
        let csvStep = try await DriveFiles.text("name,count\nalpha,1\n", named: "Metrics.csv", parent: nil, catalog: jsonStep.catalog, storage: library.disk)
        let csvID = try #require(csvStep.selection.first)
        let swiftStep = try await DriveFiles.text("struct Greeter { let name: String }\n", named: "Greeter.swift", parent: nil, catalog: csvStep.catalog, storage: library.disk)
        let swiftID = try #require(swiftStep.selection.first)
        let binarySwiftStep = try await DriveFiles.text("not text\u{0000}binary", named: "Disguised.swift", parent: nil, catalog: swiftStep.catalog, storage: library.disk)
        let binarySwiftID = try #require(binarySwiftStep.selection.first)

        let teamBrowser = DriveBrowser(
            storage: library.disk,
            library: library,
            queue: .inMemory(),
            teamDrive: Self.makeTeamDriveMetadata(),
            locksRoot: dir.root.appendingPathComponent("Locks"),
            syncStateRoot: dir.root.appendingPathComponent("SyncState"),
            vaultKeyStore: InMemoryDriveVaultKeyStore()
        )
        defer { teamBrowser.clearPreview() }
        await teamBrowser.load(synchronize: false)
        #expect(teamBrowser.trustOrigin == .teamSharedDrive)

        for allowedID in [mdID, jsonID, csvID, swiftID] {
            let item = try #require(teamBrowser.catalog.items[allowedID])
            teamBrowser.selection = [allowedID]
            teamBrowser.openInlinePreview(for: item)
            try await Self.waitUntil {
                teamBrowser.preview?.lastPathComponent == item.name || teamBrowser.blockedPreviewNotice != nil
            }
            let previewURL = try #require(teamBrowser.preview)
            #expect(previewURL.lastPathComponent == item.name)
            #expect(teamBrowser.blockedPreviewNotice == nil)
            #expect(DriveQuarantine.hasAttribute(at: previewURL))
            #expect(!teamBrowser.orderedPopOutPreviewItems(including: previewURL).contains(previewURL))

            // Quick Look Pop Out remains governed by the strict passive allowlist.
            await teamBrowser.preparePopOutPreview()
            #expect(teamBrowser.popOutPreview == nil)
            #expect(!teamBrowser.quickLookPopOut(item))
            #expect(teamBrowser.popOutPreview == nil)
        }

        // Binary/NUL bytes disguised under a text extension are rejected post-export and fail closed.
        let disguisedItem = try #require(teamBrowser.catalog.items[binarySwiftID])
        teamBrowser.selection = [binarySwiftID]
        teamBrowser.openInlinePreview(for: disguisedItem)
        try await Self.waitUntil { teamBrowser.blockedPreviewNotice != nil }
        #expect(teamBrowser.preview == nil)
        #expect(teamBrowser.blockedPreviewNotice?.fileName == "Disguised.swift")
        #expect(teamBrowser.blockedPreviewNotice?.origin == .teamSharedDrive)
    }

    @MainActor
    @Test("DriveDragExporter enforces quarantine and fail-closed cleanup for cross-boundary drag exports")
    func dragExporterEnforcesQuarantineAndFailClosedCleanup() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let library = DriveLibrary(root: dir.root, isSample: true)
        var catalog = DriveCatalog()
        let folderID = try catalog.createFolder(named: "SharedBundle", parent: nil)
        let first = try await DriveFiles.text("team doc", named: "Plan.md", parent: folderID, catalog: catalog, storage: library.disk)
        _ = try await DriveFiles.text("<html>active</html>", named: "Preview.html", parent: folderID, catalog: first.catalog, storage: library.disk)
        let fileID = try #require(first.selection.first)

        let teamBrowser = DriveBrowser(
            storage: library.disk,
            library: library,
            queue: .inMemory(),
            teamDrive: Self.makeTeamDriveMetadata(),
            locksRoot: dir.root.appendingPathComponent("Locks"),
            syncStateRoot: dir.root.appendingPathComponent("SyncState"),
            vaultKeyStore: InMemoryDriveVaultKeyStore()
        )
        await teamBrowser.load(synchronize: false)
        #expect(teamBrowser.trustOrigin == .teamSharedDrive)

        let exportRoot = dir.root.appendingPathComponent("DragExports-\(UUID().uuidString)", isDirectory: true)
        let coordinator = DriveDragCoordinator()

        // 1. Single-file drag from Team Shared Drive applies verified quarantine.
        let singleDrag = coordinator.makeDrag(from: teamBrowser, itemID: fileID)
        let singleURL = try await DriveDragExporter.export(
            drag: singleDrag,
            coordinator: coordinator,
            rootDirectory: exportRoot,
            cleanupDelay: nil
        )
        #expect(DriveQuarantine.hasAttribute(at: singleURL))

        // 2. Folder drag from Team Shared Drive quarantines every nested regular file.
        let appliedNames = OSAllocatedUnfairLock(initialState: Set<String>())
        let folderDrag = coordinator.makeDrag(from: teamBrowser, itemID: folderID)
        let folderURL = try await DriveDragExporter.export(
            drag: folderDrag,
            coordinator: coordinator,
            rootDirectory: exportRoot,
            cleanupDelay: nil,
            applyQuarantine: { url in
                try DriveQuarantine.applyAttribute(to: url)
                appliedNames.withLock { $0.insert(url.lastPathComponent) }
            }
        )
        #expect(appliedNames.withLock { $0 } == Set(["SharedBundle", "Plan.md", "Preview.html"]))
        #expect(DriveQuarantine.hasAttribute(at: folderURL.appendingPathComponent("Plan.md")))
        #expect(DriveQuarantine.hasAttribute(at: folderURL.appendingPathComponent("Preview.html")))

        // 3. Quarantine failure fails closed and removes the temporary export directory.
        let failRoot = dir.root.appendingPathComponent("DragFailClosed-\(UUID().uuidString)", isDirectory: true)
        let sharedCopyBrowser = DriveBrowser(
            storage: library.disk,
            library: library,
            queue: .inMemory(),
            readOnly: true,
            locksRoot: dir.root.appendingPathComponent("Locks"),
            syncStateRoot: dir.root.appendingPathComponent("SyncState"),
            vaultKeyStore: InMemoryDriveVaultKeyStore()
        )
        await sharedCopyBrowser.load(synchronize: false)
        #expect(sharedCopyBrowser.trustOrigin == .sharedCopy)
        sharedCopyBrowser.quarantineApplier = { url in
            throw DriveError.quarantineFailed(path: url.path, reason: "injected drag failure")
        }

        let failingDrag = coordinator.makeDrag(from: sharedCopyBrowser, itemID: fileID)
        await #expect(throws: DriveError.self) {
            _ = try await DriveDragExporter.export(
                drag: failingDrag,
                coordinator: coordinator,
                rootDirectory: failRoot,
                cleanupDelay: nil
            )
        }
        let leftover = try FileManager.default.contentsOfDirectory(atPath: failRoot.path)
        #expect(leftover.isEmpty)
        #expect(coordinator.activeSessionCount == 0)
    }

    @MainActor
    @Test("prepareConflictPreview enforces allowlist and fail-closed quarantine for remote conflicts")
    func remoteConflictPreviewEnforcesAllowlistAndQuarantine() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let library = DriveLibrary(root: dir.root, isSample: true)
        let safeStep = try await DriveFiles.text("remote safe text", named: "Conflict.txt", parent: nil, catalog: DriveCatalog(), storage: library.disk)
        let safeID = try #require(safeStep.selection.first)
        let activeStep = try await DriveFiles.text("<html>remote active</html>", named: "Conflict.html", parent: nil, catalog: safeStep.catalog, storage: library.disk)
        let activeID = try #require(activeStep.selection.first)

        let browser = DriveBrowser(
            storage: library.disk,
            library: library,
            queue: .inMemory(),
            locksRoot: dir.root.appendingPathComponent("Locks"),
            syncStateRoot: dir.root.appendingPathComponent("SyncState"),
            vaultKeyStore: InMemoryDriveVaultKeyStore()
        )
        await browser.load(synchronize: false)

        let activeItem = try #require(browser.catalog.items[activeID])
        await #expect(throws: DriveError.previewFormatNotAllowed(fileName: "Conflict.html", format: ".html")) {
            _ = try await browser.prepareConflictPreview(for: activeItem, isLocal: false)
        }

        let safeItem = try #require(browser.catalog.items[safeID])
        let prepared = try await browser.prepareConflictPreview(for: safeItem, isLocal: false)
        defer { try? FileManager.default.removeItem(at: prepared.directory) }
        #expect(DriveQuarantine.hasAttribute(at: prepared.file))

        // Quarantine failure deletes temporary directory and throws.
        let failedURLBox = OSAllocatedUnfairLock<URL?>(initialState: nil)
        browser.quarantineApplier = { url in
            failedURLBox.withLock { $0 = url }
            throw DriveError.quarantineFailed(path: url.path, reason: "injected conflict failure")
        }
        await #expect(throws: DriveError.self) {
            _ = try await browser.prepareConflictPreview(for: safeItem, isLocal: false)
        }
        if let failedURL = failedURLBox.withLock({ $0 }) {
            #expect(!FileManager.default.fileExists(atPath: failedURL.path))
        }
    }

    // MARK: - DriveFileProviderEngine.fetchContents

    @Test("DriveFileProviderEngine.fetchContents quarantines Team Shared Drive and cloud files and fails closed on error")
    func fileProviderFetchContentsQuarantinesAndFailsClosed() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let teamSuffix = UUID().uuidString.lowercased()
        let accountDID = "did:plc:member-\(teamSuffix)"
        let teamSpaceURI = "at://did:plc:team-\(teamSuffix)/app.spaces.space/main"
        let ownerKey = TeamDriveMetadata.replicaKey(for: teamSpaceURI)
        let remoteSeed = DiskDriveStorage(root: dir.root.appendingPathComponent("RemoteSeed"))
        let seeded = try await DriveFiles.text(
            "collaborator file",
            named: "Deck.pdf",
            parent: nil,
            catalog: DriveCatalog(),
            storage: remoteSeed
        )
        let replica = DriveReplica(root: dir.root.appendingPathComponent("Offline"), account: ownerKey)
        _ = try await replica.sync(with: remoteSeed, owner: ownerKey, enable: true)
        let itemID = try #require(seeded.selection.first)
        let identifier = NSFileProviderItemIdentifier(itemID.uuidString.lowercased())

        let stateRoot = dir.root.appendingPathComponent("SyncState")
        let configStore = DriveSharedConfigStore(root: stateRoot)
        let stateStore = DriveDomainStateStore(domainID: "team-\(teamSuffix)", root: stateRoot)
        let vaultStore = InMemoryDriveVaultKeyStore()

        let engine = DriveFileProviderEngine(
            domainID: "team-\(teamSuffix)",
            displayName: "Design Team",
            backend: .cloud(
                accountDID: accountDID,
                replica: replica,
                remoteProvider: { throw DriveError.offline },
                remoteLockURL: dir.root.appendingPathComponent("remote.lock")
            ),
            stateStore: stateStore,
            configStore: configStore,
            vaultStore: vaultStore
        )
        #expect(engine.trustOrigin == .teamSharedDrive)

        let fetchDir = dir.root.appendingPathComponent("FetchOK-\(UUID().uuidString)", isDirectory: true)
        let fetched = try await engine.fetchContents(for: identifier, destinationDirectory: fetchDir)
        #expect(FileManager.default.fileExists(atPath: fetched.url.path))
        #expect(DriveQuarantine.hasAttribute(at: fetched.url))

        // Injected quarantine failure must remove the temporary fetched file and throw.
        let failFetchDir = dir.root.appendingPathComponent("FetchFail-\(UUID().uuidString)", isDirectory: true)
        let failingEngine = DriveFileProviderEngine(
            domainID: "team-\(teamSuffix)",
            displayName: "Design Team",
            backend: .cloud(
                accountDID: accountDID,
                replica: replica,
                remoteProvider: { throw DriveError.offline },
                remoteLockURL: dir.root.appendingPathComponent("remote.lock")
            ),
            stateStore: stateStore,
            configStore: configStore,
            vaultStore: vaultStore,
            applyQuarantine: { url in
                throw DriveError.quarantineFailed(path: url.path, reason: "injected fp failure")
            }
        )

        await #expect(throws: DriveError.self) {
            _ = try await failingEngine.fetchContents(for: identifier, destinationDirectory: failFetchDir)
        }
        let leftover = try FileManager.default.contentsOfDirectory(atPath: failFetchDir.path)
        #expect(leftover.isEmpty)
    }
}
