import Foundation
import Testing
@testable import ATProtoDrive

@Suite("Unified collision resolution")
struct DriveCollisionTests {
    @Test func preflightDetectsNormalizedMoveAndIntraBatchCollisions() throws {
        var catalog = DriveCatalog()
        let q4 = try catalog.createFolder(named: "Q4", parent: nil)
        let folderA = try catalog.createFolder(named: "FolderA", parent: nil)
        let folderB = try catalog.createFolder(named: "FolderB", parent: nil)

        let v1 = DriveVersion(size: 100, blocks: nil)
        let existingReport = DriveItem(parent: q4, name: "Report.pdf", kind: .file, versions: [v1, DriveVersion(size: 120, blocks: nil)])
        let incomingReport = DriveItem(parent: folderA, name: "report.pdf", kind: .file, versions: [DriveVersion(size: 200, blocks: nil)])
        let notesA = DriveItem(parent: folderA, name: "Notes.md", kind: .file, versions: [v1])
        let notesB = DriveItem(parent: folderB, name: "NOTES.MD", kind: .file, versions: [v1])
        let uniqueFile = DriveItem(parent: folderA, name: "Budget.xlsx", kind: .file, versions: [v1])
        for item in [existingReport, incomingReport, notesA, notesB, uniqueFile] {
            try catalog.insert(item)
        }

        let plan = DriveCollisionPlan.forMove(
            ids: [incomingReport.id, notesA.id, notesB.id, uniqueFile.id],
            into: q4,
            in: catalog,
            rootName: "My Drive"
        )
        #expect(plan.hasCollisions)
        #expect(plan.collisions.count == 2)
        #expect(plan.collisions.allSatisfy { $0.destinationFolderName == "Q4" })
        #expect(plan.collisions.allSatisfy { $0.destinationBreadcrumb == "My Drive › Q4" })

        let reportCollision = try #require(plan.collisions.first { $0.sourceKey == .catalogItem(incomingReport.id) })
        #expect(reportCollision.kind == .fileToFile)
        #expect(reportCollision.existing.versionCount == 2)

        let notesCollision = try #require(plan.collisions.first { $0.kind == .fileToFile && $0.sourceKey != .catalogItem(incomingReport.id) })
        #expect(notesCollision.incoming.name.lowercased() == "notes.md")
    }

    @Test func preflightZeroCollisionFastPathReturnsEmptyPlan() throws {
        var catalog = DriveCatalog()
        let q4 = try catalog.createFolder(named: "Q4", parent: nil)
        let incoming = DriveItem(parent: nil, name: "Unique.pdf", kind: .file, versions: [DriveVersion(size: 42, blocks: nil)])
        try catalog.insert(incoming)

        let plan = DriveCollisionPlan.forMove(ids: [incoming.id], into: q4, in: catalog, rootName: "On My Mac")
        #expect(!plan.hasCollisions)
        #expect(plan.collisions.isEmpty)
    }

    @Test func moveReplaceKeepBothSkipAndSingleDeltaUndo() throws {
        var catalog = DriveCatalog()
        let dest = try catalog.createFolder(named: "Q4", parent: nil)
        let src = try catalog.createFolder(named: "Inbox", parent: nil)

        let existingA = DriveItem(parent: dest, name: "Report.pdf", kind: .file, versions: [DriveVersion(size: 10, blocks: nil)])
        let existingB = DriveItem(parent: dest, name: "Deck.key", kind: .file, versions: [DriveVersion(size: 20, blocks: nil)])
        let existingC = DriveItem(parent: dest, name: "Draft.md", kind: .file, versions: [DriveVersion(size: 30, blocks: nil)])
        let moveA = DriveItem(parent: src, name: "Report.pdf", kind: .file, versions: [DriveVersion(size: 50, blocks: nil)])
        let moveB = DriveItem(parent: src, name: "Deck.key", kind: .file, versions: [DriveVersion(size: 60, blocks: nil)])
        let moveC = DriveItem(parent: src, name: "Draft.md", kind: .file, versions: [DriveVersion(size: 70, blocks: nil)])
        let moveClean = DriveItem(parent: src, name: "Summary.txt", kind: .file, versions: [DriveVersion(size: 80, blocks: nil)])
        for item in [existingA, existingB, existingC, moveA, moveB, moveC, moveClean] {
            try catalog.insert(item)
        }

        let before = catalog
        let selection: Set<UUID> = [moveA.id, moveB.id, moveC.id, moveClean.id]
        let resolutions: [UUID: DriveCollisionResolution] = [
            moveA.id: .replaceAsNewVersion,
            moveB.id: .keepBoth,
            moveC.id: .skip
        ]
        _ = try catalog.move(selection, into: dest, resolutions: resolutions)

        // Replace as New Version appends a version without creating a (2) sibling.
        let updatedA = try #require(catalog.items[existingA.id])
        #expect(updatedA.versions.count == 2)
        #expect(updatedA.current?.size == 50)
        #expect(catalog.items[moveA.id] == nil)

        // Keep Both moves with a unique (2) name.
        let movedB = try #require(catalog.items[moveB.id])
        #expect(movedB.parent == dest)
        #expect(movedB.name == "Deck (2).key")

        // Skip leaves the source item untouched in Inbox.
        let skippedC = try #require(catalog.items[moveC.id])
        #expect(skippedC.parent == src)
        #expect(skippedC.name == "Draft.md")

        // Non-colliding item moved cleanly.
        #expect(catalog.items[moveClean.id]?.parent == dest)

        // Single DriveCatalogDelta reverses the entire resolved batch in one step.
        let delta = DriveCatalogDelta(from: before, to: catalog)
        try catalog.apply(delta, reversing: true)
        #expect(catalog == before)
    }

    @Test func moveMergeFoldersRecursivelyMergesChildrenAndPreservesHistory() throws {
        var catalog = DriveCatalog()
        let dest = try catalog.createFolder(named: "Destination", parent: nil)
        let existingFolder = try catalog.createFolder(named: "Assets", parent: dest)
        let existingSub = try catalog.createFolder(named: "Icons", parent: existingFolder)
        let existingLogo = DriveItem(parent: existingSub, name: "logo.png", kind: .file, versions: [DriveVersion(size: 100, blocks: nil)])
        try catalog.insert(existingLogo)

        let incomingFolder = try catalog.createFolder(named: "Assets", parent: nil)
        let incomingSub = try catalog.createFolder(named: "Icons", parent: incomingFolder)
        let incomingLogo = DriveItem(parent: incomingSub, name: "logo.png", kind: .file, versions: [DriveVersion(size: 250, blocks: nil)])
        let incomingBanner = DriveItem(parent: incomingFolder, name: "banner.png", kind: .file, versions: [DriveVersion(size: 300, blocks: nil)])
        for item in [incomingLogo, incomingBanner] {
            try catalog.insert(item)
        }

        let before = catalog
        _ = try catalog.move([incomingFolder], into: dest, resolutions: [incomingFolder: .mergeFolders])

        #expect(catalog.items[incomingFolder] == nil)
        #expect(catalog.items[incomingSub] == nil)
        #expect(catalog.items[incomingBanner.id]?.parent == existingFolder)
        let mergedLogo = try #require(catalog.items[existingLogo.id])
        #expect(mergedLogo.versions.count == 2)
        #expect(mergedLogo.current?.size == 250)

        let delta = DriveCatalogDelta(from: before, to: catalog)
        try catalog.apply(delta, reversing: true)
        #expect(catalog == before)
    }

    @Test func pasteAndRestoreResolveCollisionsAndUndoCleanly() throws {
        var catalog = DriveCatalog()
        let folder = try catalog.createFolder(named: "Docs", parent: nil)
        let existing = DriveItem(parent: folder, name: "Spec.md", kind: .file, versions: [DriveVersion(size: 12, blocks: nil)])
        let source = DriveItem(parent: nil, name: "Spec.md", kind: .file, versions: [DriveVersion(size: 99, blocks: nil)])
        try catalog.insert(existing)
        try catalog.insert(source)

        let beforePaste = catalog
        let pastePlan = DriveCollisionPlan.forPaste(ids: [source.id], into: folder, in: catalog, rootName: "My Drive")
        #expect(pastePlan.collisions.count == 1)
        _ = try catalog.pasteCopies(of: [source.id], into: folder, resolutions: [source.id: .replaceAsNewVersion])
        #expect(catalog.items[existing.id]?.versions.count == 2)
        #expect(catalog.items[source.id]?.parent == nil)
        let pasteDelta = DriveCatalogDelta(from: beforePaste, to: catalog)
        try catalog.apply(pasteDelta, reversing: true)
        #expect(catalog == beforePaste)

        // Trash restore collision resolution vs untouched File Provider restoreFromTrash.
        var trashed = DriveItem(parent: folder, name: "Spec.md", kind: .file, versions: [DriveVersion(size: 77, blocks: nil)])
        trashed.trashedAt = Date()
        try catalog.insert(trashed)

        // File Provider restoreFromTrash must still throw duplicateName unchanged.
        #expect(throws: DriveError.duplicateName) {
            try catalog.restoreFromTrash(trashed.id, to: folder)
        }

        let beforeRestore = catalog
        let restorePlan = DriveCollisionPlan.forRestore(ids: [trashed.id], in: catalog, rootName: "My Drive")
        #expect(restorePlan.collisions.count == 1)
        #expect(restorePlan.collisions[0].destinationFolderName == "Docs")
        _ = try catalog.restore([trashed.id], resolutions: [trashed.id: .replaceAsNewVersion])
        #expect(catalog.items[trashed.id] == nil)
        #expect(catalog.items[existing.id]?.versions.count == 2)
        #expect(catalog.items[existing.id]?.current?.size == 77)

        let restoreDelta = DriveCatalogDelta(from: beforeRestore, to: catalog)
        try catalog.apply(restoreDelta, reversing: true)
        #expect(catalog == beforeRestore)
    }

    @Test func typeMismatchDisablesReplaceAndMergeAndProvidesExplanation() throws {
        var catalog = DriveCatalog()
        let dest = try catalog.createFolder(named: "Q4", parent: nil)
        let existingFolder = try catalog.createFolder(named: "Notes", parent: dest)
        let existingFile = DriveItem(parent: dest, name: "Archive", kind: .file, versions: [DriveVersion(size: 10, blocks: nil)])
        let incomingFile = DriveItem(parent: nil, name: "Notes", kind: .file, versions: [DriveVersion(size: 20, blocks: nil)])
        let incomingFolder = try catalog.createFolder(named: "Archive", parent: nil)
        for item in [existingFile, incomingFile] {
            try catalog.insert(item)
        }
        _ = existingFolder

        let plan = DriveCollisionPlan.forMove(ids: [incomingFile.id, incomingFolder], into: dest, in: catalog, rootName: "My Drive")
        #expect(plan.collisions.count == 2)

        let fileOverFolder = try #require(plan.collisions.first { $0.sourceKey == .catalogItem(incomingFile.id) })
        #expect(fileOverFolder.kind == .fileOverFolder)
        #expect(fileOverFolder.kind.allowedResolutions == [.keepBoth, .skip])
        #expect(fileOverFolder.kind.primaryResolution == nil)
        #expect(fileOverFolder.kind.mismatchExplanation != nil)

        let folderOverFile = try #require(plan.collisions.first { $0.sourceKey == .catalogItem(incomingFolder) })
        #expect(folderOverFile.kind == .folderOverFile)
        #expect(folderOverFile.kind.allowedResolutions == [.keepBoth, .skip])
        #expect(folderOverFile.kind.primaryResolution == nil)
        #expect(folderOverFile.kind.mismatchExplanation != nil)
    }

    @Test func stepperApplyToAllResolvesCompatibleRemainingConflicts() throws {
        let now = Date()
        let fileSide = DriveCollisionSide(
            name: "Report.pdf",
            isFolder: false,
            isSharedFolder: false,
            fileExtension: "pdf",
            size: 1024,
            modified: now,
            versionCount: 2,
            childCount: nil,
            sourcePath: nil,
            catalogItem: nil
        )
        let folderSide = DriveCollisionSide(
            name: "Assets",
            isFolder: true,
            isSharedFolder: false,
            fileExtension: "",
            size: nil,
            modified: now,
            versionCount: nil,
            childCount: 3,
            sourcePath: nil,
            catalogItem: nil
        )
        let c1 = DriveCollisionItem(
            sourceKey: .importURL(0),
            existingItemID: nil,
            destinationFolderID: nil,
            destinationFolderName: "Q4",
            destinationBreadcrumb: "My Drive › Q4",
            kind: .fileToFile,
            incoming: fileSide,
            existing: fileSide
        )
        let c2 = DriveCollisionItem(
            sourceKey: .importURL(1),
            existingItemID: nil,
            destinationFolderID: nil,
            destinationFolderName: "Q4",
            destinationBreadcrumb: "My Drive › Q4",
            kind: .folderToFolder,
            incoming: folderSide,
            existing: folderSide
        )
        let c3 = DriveCollisionItem(
            sourceKey: .importURL(2),
            existingItemID: nil,
            destinationFolderID: nil,
            destinationFolderName: "Q4",
            destinationBreadcrumb: "My Drive › Q4",
            kind: .fileToFile,
            incoming: fileSide,
            existing: fileSide
        )

        var stepper = DriveCollisionStepper(collisions: [c1, c2, c3])
        // Apply Replace as New Version to all compatible file conflicts (c1 and c3); pauses on folder conflict c2.
        let partial = stepper.choose(.replaceAsNewVersion, applyToAll: true)
        #expect(partial == nil)
        #expect(stepper.decisions[c1.id] == .replaceAsNewVersion)
        #expect(stepper.decisions[c3.id] == .replaceAsNewVersion)
        #expect(stepper.currentCollision?.id == c2.id)

        let completed = try #require(stepper.choose(.mergeFolders, applyToAll: false))
        #expect(completed[c2.id] == .mergeFolders)
        #expect(completed.count == 3)
    }

    @Test func finderImportAppliesReplaceKeepBothMergeAndSkipResolutions() async throws {
        let sourceDir = try DriveTestDirectory()
        let diskDir = try DriveTestDirectory()
        defer { sourceDir.cleanUp(); diskDir.cleanUp() }

        let initial = try await DriveFiles.text("v1", named: "Report.pdf", parent: nil, catalog: DriveCatalog(), storage: diskDir.disk)
        let reportID = try #require(initial.selection.first)
        var base = initial.catalog
        let existingFolder = try base.createFolder(named: "Docs", parent: nil)
        let nested = try await DriveFiles.text("old-note", named: "Note.txt", parent: existingFolder, catalog: base, storage: diskDir.disk)
        let nestedNoteID = try #require(nested.selection.first)
        let skippedExisting = try await DriveFiles.text("keep-me", named: "Skip.txt", parent: nil, catalog: nested.catalog, storage: diskDir.disk)
        let skipID = try #require(skippedExisting.selection.first)

        let incomingReport = try sourceDir.file("Report.pdf", bytes: Data("v2-updated".utf8))
        let incomingSkip = try sourceDir.file("Skip.txt", bytes: Data("ignored".utf8))
        let incomingDocs = sourceDir.root.appendingPathComponent("Docs")
        _ = try sourceDir.file("Docs/Note.txt", bytes: Data("new-note".utf8))
        _ = try sourceDir.file("Docs/Extra.txt", bytes: Data("extra".utf8))

        let urls = [incomingReport, incomingSkip, incomingDocs]
        let scope = DriveScopedURLAccess(urls: urls)
        defer { scope.release() }
        let plan = DriveCollisionPlan.forImport(
            urls: urls,
            into: nil,
            starImported: false,
            scope: scope,
            in: skippedExisting.catalog,
            rootName: "On My Mac"
        )
        #expect(plan.collisions.count == 3)

        let importResolutions: [Int: DriveCollisionResolution] = [
            0: .replaceAsNewVersion,
            1: .skip,
            2: .mergeFolders
        ]
        let imported = try await DriveFiles.importItems(
            urls,
            into: nil,
            catalog: skippedExisting.catalog,
            storage: diskDir.disk,
            resolutions: importResolutions
        )

        let updatedReport = try #require(imported.catalog.items[reportID])
        #expect(updatedReport.versions.count == 2)
        #expect(try await DriveFiles.read(try #require(updatedReport.current), from: diskDir.disk, maximum: 64) == Data("v2-updated".utf8))

        let untouchedSkip = try #require(imported.catalog.items[skipID])
        #expect(untouchedSkip.versions.count == 1)

        let mergedNote = try #require(imported.catalog.items[nestedNoteID])
        #expect(mergedNote.versions.count == 2)
        #expect(try await DriveFiles.read(try #require(mergedNote.current), from: diskDir.disk, maximum: 64) == Data("new-note".utf8))
        #expect(imported.catalog.items.values.contains { $0.parent == existingFolder && $0.name == "Extra.txt" })
    }
}
