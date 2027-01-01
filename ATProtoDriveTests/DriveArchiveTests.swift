import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import ATProtoDrive

extension DriveArchiveFixture {
    /// Widely known fixture code. Only for public, synthetic test data.
    static let publicCode = "20LC ZD9E E37Z W3DN TV6M E8H6 TKNT D46N C9P1 2TJQ"
}

@Suite("Portable Labyrinth backups")
struct DriveArchiveTests {
    @Test func copyFeedbackTracksOnlyTheLatestSyntheticClipboardGeneration() {
        var feedback = DriveCodeCopyFeedback()
        #expect(DriveCodeCopyFeedback.lifetime == 60)
        feedback.record(nil)
        #expect(!feedback.hasCopied)
        #expect(feedback.generation == nil)

        feedback.record(10)
        feedback.refresh(observing: 10, current: 10)
        #expect(feedback.generation == 10)
        feedback.record(12)
        feedback.refresh(observing: 10, current: 12)
        #expect(feedback.generation == 12)

        // The clipboard changes on both expiry and replacement by another copy.
        feedback.refresh(observing: 12, current: 13)
        #expect(feedback.generation == nil)
        #expect(feedback.hasCopied)
        feedback.record(14)
        feedback.record(nil)
        #expect(feedback.generation == nil)
        #expect(!feedback.hasCopied)
    }

    /// Public, synthetic compatibility vector written by a standalone Rust
    /// caller of the bridge. Future writers or Labyrinth upgrades must keep
    /// reading this version, even if both sides of a round trip change together.
    @Test func opensIndependentV1Fixture() async throws {
        let harness = try DriveTestDirectory()
        defer { harness.cleanUp() }
        let code = DriveArchiveFixture.publicCode
        let data = try #require(DriveArchiveFixture.ciphertext)
        let url = try harness.file("Public-v1.atdlock", bytes: data)
        let verified = try await DriveArchive.inspect(url, code: code)
        #expect(verified.count == 1)
        let result = try await DriveArchive.extract(url, code: code, verified: verified, to: harness.root)
        #expect(result.lastPathComponent == "Read me.txt")
        #expect(try Data(contentsOf: result) == Data("These are the contents of the public ATProtoDrive v1 test fixture.\n".utf8))
    }

    @Test func practiceUsesOnlyTheBundledFileAndTheGuideIsAvailableOffline() async throws {
        let sample = try #require(DriveRecoveryResources.practice)
        let code = try #require(DriveRecoveryResources.practiceCode(for: sample))
        #expect(code == DriveArchiveFixture.publicCode)
        #expect(DriveRecoveryResources.practiceCode(for: nil) == nil)
        let harness = try DriveTestDirectory()
        defer { harness.cleanUp() }
        let copy = try harness.file(sample.lastPathComponent, bytes: Data(contentsOf: sample))
        #expect(DriveRecoveryResources.practiceCode(for: copy) == nil)
        let summary = try await DriveArchive.inspect(sample, code: code)
        let catalog = try #require(summary.catalog)
        #expect(summary.count == 8)
        #expect(catalog.items.values.filter { catalog.isTrashed($0) }.count == 2)
        #expect(catalog.items.values.first { $0.name == "Notes.txt" }?.versions.count == 2)
        let output = try await DriveArchive.extract(sample, code: code, verified: summary, to: harness.root)
        let note = try String(contentsOf: output.appendingPathComponent("Notes.txt"), encoding: .utf8)
        #expect(note == "Updated")
        let guide = try #require(DriveRecoveryResources.guide)
        let document = try #require(CGPDFDocument(guide as CFURL))
        #expect(document.numberOfPages == 5)
    }

    private actor Stages {
        var phases = [DriveArchive.Phase]()
        func record(_ phase: DriveArchive.Phase) { phases.append(phase) }
    }

    @Test func recoveryCodeLabelMatchesSavedFilesAndProgressIncludesFullReadback() async throws {
        let input = try DriveTestDirectory(), output = try DriveTestDirectory()
        defer { input.cleanUp(); output.cleanUp() }
        let source = try input.file("Private notes.txt", bytes: Data("not for the server".utf8))
        let code = try LabyrinthFrames.generateCode()
        let name = DriveArchive.Name()
        #expect(name.filename.hasSuffix(".atdlock"))
        #expect(!name.filename.contains("Private notes"))
        #expect(!name.filename.contains(code))
        let sequence = Stages()
        let url = try await DriveArchive.export(.finder([source]), code: code, to: input.root, name: name,
                                                phase: { await sequence.record($0) })
        #expect(url.lastPathComponent == name.filename)
        let info = try await DriveArchive.inspect(url, code: code)
        _ = try await DriveArchive.extract(url, code: code, verified: info, to: output.root,
                                           phase: { await sequence.record($0) })
        _ = try await DriveArchive.restore(url, code: code, to: output.disk, repositories: output.root,
                                           verified: info, phase: { await sequence.record($0) })
        #expect(await sequence.phases == [.scanning, .encrypting, .verifying, .verifying, .extracting, .verifying, .restoring])
        let target = DriveTestSpace().drive()
        let upload = Stages()
        let remote = try await DriveArchive.exportToDrive(.finder([source]), code: code, target: target, name: name,
                                                          phase: { await upload.record($0) })
        #expect(remote == name.filename)
        #expect(await upload.phases == [.scanning, .encrypting, .verifying, .uploading])
        await #expect(throws: DriveError.duplicateName) {
            try await DriveArchive.exportToDrive(.finder([source]), code: code, target: target, name: name)
        }
        #expect(try await target.load().items.count == 1)
    }

    @Test func finderOpensOnlyLocalEncryptedFiles() throws {
        let file = URL(filePath: "/tmp/Backup.ATDLOCK")
        #expect(DriveArchive.OpenFile(file)?.url == file)
        #expect(DriveArchive.OpenFile(URL(filePath: "/tmp/Other.car")) == nil)
        #expect(DriveArchive.OpenFile(try #require(URL(string: "https://example.com/Backup.atdlock"))) == nil)
    }

    @Test func fullRestoreOnCleanDiskPreservesAllVersionsAndTrash() async throws {
        let a = try DriveTestDirectory()
        let b = try DriveTestDirectory()
        defer { a.cleanUp(); b.cleanUp() }
        let first = try await DriveFiles.text("first edition", named: "Secret.txt", parent: nil, catalog: DriveCatalog(), storage: a.disk)
        let id = try #require(first.selection.first)
        let replacement = try a.file("second", bytes: Data(repeating: 0x15, count: DriveFormat.blockSize + 12))
        var changes = try await DriveFiles.importItems([replacement], into: nil, catalog: first.catalog,
                                                       storage: a.disk, replacing: id).catalog
        let folder = try changes.createFolder(named: "Only here", parent: nil)
        try changes.star([id], value: true)
        try changes.trash([folder])
        let source = try await a.disk.save(changes)
        let code = try LabyrinthFrames.generateCode()
        #expect(code.split(separator: " ").count == 10)
        let file = try await DriveArchive.export(.drive(source, a.disk), code: code, to: a.root)
        let data = try Data(contentsOf: file)
        for secret in [code, "Secret.txt", "Only here", "first edition", id.uuidString] {
            #expect(data.range(of: Data(secret.utf8)) == nil)
        }
        let summary = try await DriveArchive.inspect(file, code: code)
        #expect(summary.count == 2)
        #expect(summary.bytes == DriveFormat.blockSize + 12)
        let restored = try await DriveArchive.restore(file, code: code, to: b.disk, repositories: b.root)
        guard case .drive(let result) = restored else { Issue.record("Expected Drive library"); return }
        let loaded = try await b.disk.load()
        #expect(result.catalog == loaded)
        let text = try #require(loaded.items.values.first { $0.name == "Secret.txt" })
        #expect(text.starred && text.versions.count == 2)
        #expect(loaded.items.values.contains { $0.name == "Only here" && $0.trashedAt != nil })
        #expect(try await DriveFiles.read(text.versions[0], from: b.disk, maximum: 1024) == Data("first edition".utf8))
        #expect(try await DriveFiles.read(text.versions[1], from: b.disk, maximum: 1_000_000) == Data(contentsOf: replacement))
        _ = try await DriveArchive.restore(file, code: code, to: b.disk, repositories: b.root)
        let merged = try await b.disk.load()
        #expect(merged.items.count == 4)
        #expect(merged.items.values.contains { $0.name == "Secret (2).txt" })
        #expect(merged.items[text.id] == text)
    }

    @Test func wrongCodeBadHeaderCorruptionTruncationAndTrailingDataCannotPublish() async throws {
        let source = try DriveTestDirectory()
        let target = try DriveTestDirectory()
        defer { source.cleanUp(); target.cleanUp() }
        let result = try await DriveFiles.text("payload", named: "notes.txt", parent: nil, catalog: DriveCatalog(), storage: source.disk)
        let code = try LabyrinthFrames.generateCode()
        let file = try await DriveArchive.export(.drive(result.catalog, source.disk), code: code, to: source.root)
        let other = try LabyrinthFrames.generateCode()
        await #expect(throws: DriveError.invalidArchive) {
            try await DriveArchive.restore(file, code: other, to: target.disk, repositories: target.root)
        }
        let original = try Data(contentsOf: file)
        var damaged = [Data(original.dropLast()), Data(original.dropLast(85)), original + Data([0])]
        for index in [0, 10, 24, 28, original.count / 2, original.count - 1] {
            var bad = original
            bad[index] ^= 0xff
            damaged.append(bad)
        }
        for data in damaged {
            let url = try source.file("damaged.atdlock", bytes: data)
            await #expect(throws: (any Error).self) {
                try await DriveArchive.restore(url, code: code, to: target.disk, repositories: target.root)
            }
        }
        #expect(try await target.disk.load() == DriveCatalog())
        #expect(try FileManager.default.contentsOfDirectory(atPath: target.root.path).isEmpty)
    }

    @Test func swapOfEqualSizedFramesIsRejectedAndEmptyDriveIsValid() async throws {
        let a = try DriveTestDirectory()
        defer { a.cleanUp() }
        let code = try LabyrinthFrames.generateCode()
        let empty = try await DriveArchive.export(.drive(DriveCatalog(), a.disk), code: code, to: a.root)
        #expect(try await DriveArchive.inspect(empty, code: code).bytes == 0)
        let data = Data(repeating: 0x41, count: DriveFormat.blockSize) + Data(repeating: 0x42, count: DriveFormat.blockSize)
        let input = try a.file("two-parts", bytes: data)
        let saved = try await DriveFiles.importItems([input], into: nil, catalog: DriveCatalog(), storage: a.disk)
        let archive = try await DriveArchive.export(.drive(saved.catalog, a.disk), code: code, to: a.root)
        var contents = try Data(contentsOf: archive)
        var start = 24
        for _ in 0..<2 {
            let size = contents[start..<start+4].reduce(0) { ($0 << 8) | Int($1) }
            start += 4 + size
        }
        let frameSize = DriveFormat.blockSize + LabyrinthFrames.overhead + 4
        let first = contents.subdata(in: start..<start + frameSize)
        let second = contents.subdata(in: start + frameSize..<start + 2 * frameSize)
        contents.replaceSubrange(start..<start + 2 * frameSize, with: second + first)
        let bad = try a.file("reordered.atdlock", bytes: contents)
        await #expect(throws: DriveError.invalidArchive) { try await DriveArchive.inspect(bad, code: code) }
    }

    @Test func failedExportLeavesNoPartialArchive() async throws {
        let a = try DriveTestDirectory()
        defer { a.cleanUp() }
        await #expect(throws: DriveError.invalidCode) {
            try await DriveArchive.export(.drive(DriveCatalog(), a.disk), code: "not a recovery code", to: a.root)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: a.root.path).isEmpty)
    }
    @Test func encryptedSpaceUploadRestoresOnANewMacWithoutOriginalAccount() async throws {
        let source = try DriveTestDirectory()
        let destination = try DriveTestDirectory()
        defer { source.cleanUp(); destination.cleanUp() }
        let project = try source.file("private folder/private.txt", bytes: Data("offline copy".utf8))
        let saved = try await DriveFiles.importItems([project.deletingLastPathComponent()], into: nil, catalog: DriveCatalog(), storage: source.disk)
        let space = DriveTestSpace()
        let code = try LabyrinthFrames.generateCode()
        let name = try await DriveArchive.exportToDrive(.drive(saved.catalog, source.disk), code: code, target: space.drive())
        #expect(name.hasSuffix(".atdlock"))
        let view = try await space.drive().load()
        #expect(view.items.count == 1)
        let item = try #require(view.items.values.first)
        #expect(item.name == name)
        let version = try #require(item.current)
        let attachment = DriveArchive.Attachment(name: item.name, version: version, storage: space.drive())
        let encrypted = try await attachment.materialize(in: destination.root)
        let bytes = try Data(contentsOf: encrypted)
        #expect(bytes.range(of: Data("private folder".utf8)) == nil)
        #expect(bytes.range(of: Data("offline copy".utf8)) == nil)
        _ = try await DriveArchive.restore(encrypted, code: code, to: destination.disk, repositories: destination.root)
        let recovered = try await destination.disk.load()
        let restoredFile = try #require(recovered.items.values.first { $0.name == "private.txt" })
        #expect(recovered.ancestors(of: restoredFile).first?.name == "private folder")
        let restoredVersion = try #require(restoredFile.current)
        #expect(try await DriveFiles.read(restoredVersion, from: destination.disk, maximum: 1000) == Data("offline copy".utf8))
    }

    @Test func selectedBackupRetainsHistoryAndExcludesUnselectedNamesAndDeletedChildren() async throws {
        let source = try DriveTestDirectory(), recovered = try DriveTestDirectory()
        defer { source.cleanUp(); recovered.cleanUp() }
        var catalog = DriveCatalog()
        let parent = try catalog.createFolder(named: "Private project", parent: nil)
        let folder = try catalog.createFolder(named: "Field notes", parent: parent)
        let empty = try catalog.createFolder(named: "Empty", parent: folder)
        let first = try await DriveFiles.text("first", named: "Notes.txt", parent: folder, catalog: catalog, storage: source.disk)
        let id = try #require(first.selection.first)
        let second = try await DriveFiles.text("second", named: "Notes.txt", parent: folder, catalog: first.catalog,
                                               storage: source.disk, replacing: id)
        let removed = try await DriveFiles.text("deleted", named: "Secrets.txt", parent: folder, catalog: second.catalog, storage: source.disk)
        let removedID = try #require(removed.selection.first)
        let sibling = try await DriveFiles.text("unselected", named: "Budget.txt", parent: parent, catalog: removed.catalog, storage: source.disk)
        let siblingID = try #require(sibling.selection.first)
        var draft = sibling.catalog
        try draft.trash([removedID])
        try draft.star([id], value: true)
        let original = try await source.disk.save(draft)
        let selected = try await DriveArchive.selectedItems([folder, id], in: original)
        let code = try LabyrinthFrames.generateCode()
        let url = try await DriveArchive.export(.drive(selected, source.disk), code: code, to: source.root)
        let summary = try await DriveArchive.inspect(url, code: code)
        let contents = try #require(summary.catalog)
        #expect(Set(contents.items.keys) == [folder, id, empty])
        #expect(contents.items[folder]?.parent == nil)
        #expect(contents.items[id]?.starred == true)
        #expect(contents.items[id]?.versions.count == 2)
        #expect(contents.items[id]?.parent == folder)
        _ = try await DriveArchive.restore(url, code: code, to: recovered.disk, repositories: recovered.root, verified: summary)
        let restored = try await recovered.disk.load()
        let note = try #require(restored.items.values.first(where: { $0.name == "Notes.txt" }))
        #expect(try await DriveFiles.read(note.versions[0], from: recovered.disk, maximum: 10) == Data("first".utf8))
        #expect(try await DriveFiles.read(note.versions[1], from: recovered.disk, maximum: 10) == Data("second".utf8))
        for excluded in [removedID, siblingID] {
            let version = try #require(original.items[excluded]?.current)
            #expect(await !recovered.disk.contains(version))
        }
        await #expect(throws: DriveError.noSelection) { try await DriveArchive.selectedItems([], in: original) }
        await #expect(throws: DriveError.missing) { try await DriveArchive.selectedItems([folder, removedID], in: original) }
        #expect(try await source.disk.load() == original)
    }

    @Test func verifiedSelectionRestoresParentsAndHistoryWithoutWritingOtherContents() async throws {
        let a = try DriveTestDirectory(), b = try DriveTestDirectory()
        defer { a.cleanUp(); b.cleanUp() }
        var start = DriveCatalog()
        let parent = try start.createFolder(named: "Project", parent: nil)
        let saved = try await DriveFiles.text("first", named: "Notes.txt", parent: parent, catalog: start, storage: a.disk)
        let notes = try #require(saved.selection.first)
        let revision = try await DriveFiles.text("second", named: "Notes.txt", parent: parent, catalog: saved.catalog, storage: a.disk, replacing: notes)
        let other = try await DriveFiles.text("ignored", named: "Elsewhere.txt", parent: parent, catalog: revision.catalog, storage: a.disk)
        let otherID = try #require(other.selection.first)
        let unrelated = try #require(other.catalog.items[otherID]?.current)
        var trashed = other.catalog
        try trashed.trash([parent])
        let catalog = try await a.disk.save(trashed)
        let code = try LabyrinthFrames.generateCode()
        let url = try await DriveArchive.export(.drive(catalog, a.disk), code: code, to: a.root)
        let verified = try await DriveArchive.inspect(url, code: code)
        #expect(verified.catalog == catalog)
        _ = try await DriveArchive.restore(url, code: code, to: b.disk, repositories: b.root, verified: verified, selection: [notes])
        let restored = try await b.disk.load()
        let item = try #require(restored.items.values.first(where: { $0.name == "Notes.txt" }))
        #expect(restored.items.count == 2)
        #expect(restored.ancestors(of: item).map(\.name) == ["Project"])
        #expect(restored.isTrashed(item))
        #expect(item.versions.count == 2)
        #expect(try await DriveFiles.read(item.versions[0], from: b.disk, maximum: 15) == Data("first".utf8))
        #expect(await !b.disk.contains(unrelated))
        #expect(try catalog.recoverySelection([parent, notes]).items.count == 3)
    }

    @Test func restoreRejectsAnotherValidFileAfterConfirmation() async throws {
        let a = try DriveTestDirectory(), b = try DriveTestDirectory()
        defer { a.cleanUp(); b.cleanUp() }
        let code = try LabyrinthFrames.generateCode()
        let first = try await DriveArchive.export(.drive(DriveCatalog(), a.disk), code: code, to: a.root)
        let second = try await DriveArchive.export(.drive(DriveCatalog(), a.disk), code: code, to: a.root)
        let confirmed = try await DriveArchive.inspect(first, code: code)
        await #expect(throws: DriveError.fileChanged) {
            try await DriveArchive.restore(second, code: code, to: b.disk, repositories: b.root, verified: confirmed)
        }
        #expect(try await b.disk.load().revision == 0)
    }

    @Test func finderBackupIsDirectAndPreservesFoldersDatesAndHiddenFiles() async throws {
        let source = try DriveTestDirectory(), target = try DriveTestDirectory()
        defer { source.cleanUp(); target.cleanUp() }
        let bytes = Data(repeating: 0x37, count: DriveFormat.blockSize + 51)
        let original = try source.file("Field work/Original.bin", bytes: bytes)
        let folder = original.deletingLastPathComponent()
        let date = Date(timeIntervalSince1970: 1_735_689_600)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: original.path)
        _ = try source.file("Field work/Second.bin", bytes: bytes)
        _ = try source.file("Field work/.settings", bytes: Data("hidden sample".utf8))
        _ = try source.file("Field work/Empty.txt", bytes: Data())
        _ = try source.file("Field work/.DS_Store", bytes: Data())
        try source.createInputDirectory(folder.appendingPathComponent("Empty folder"))
        let code = try LabyrinthFrames.generateCode()
        let archive = try await DriveArchive.export(.finder([folder]), code: code, to: folder)
        let info = try await DriveArchive.inspect(archive, code: code)
        #expect(info.count == 6)
        #expect(try info.catalog?.blocks().count == 3)
        #expect(!FileManager.default.fileExists(atPath: source.root.appendingPathComponent("Library").path))
        let encrypted = try Data(contentsOf: archive)
        #expect(encrypted.range(of: Data("Original.bin".utf8)) == nil)
        #expect(encrypted.range(of: Data("hidden sample".utf8)) == nil)
        #expect(encrypted.count < 2 * bytes.count)
        #expect(try Data(contentsOf: original) == bytes)
        _ = try await DriveArchive.restore(archive, code: code, to: target.disk, repositories: target.root, verified: info)
        let restored = try await target.disk.load()
        let output = try await DriveFiles.export(restored, from: target.disk, to: target.root)
        let exported = output.appendingPathComponent("Original.bin")
        #expect(try Data(contentsOf: exported) == bytes)
        #expect(try exported.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == date)
        #expect(try Data(contentsOf: output.appendingPathComponent(".settings")) == Data("hidden sample".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: output.appendingPathComponent("Empty folder").path).isEmpty)
    }

    @Test func finderBackupRefusesAnEditedSourceAndLeavesNoPartialOutput() async throws {
        let source = try DriveTestDirectory(), target = try DriveTestDirectory()
        defer { source.cleanUp(); target.cleanUp() }
        let url = try source.file("Project.txt", bytes: Data("Before".utf8))
        let (catalog, references) = try await DriveFiles.finderSnapshot([url])
        try Data("After!".utf8).write(to: url, options: .atomic)
        let code = try LabyrinthFrames.generateCode()
        await #expect(throws: DriveError.fileChanged) {
            try await DriveArchive.export(.drive(catalog, references), code: code, to: target.root)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: target.root.path).isEmpty)
    }

    @Test func failedCloudReadbackDoesNotPublishAnEncryptedFile() async throws {
        let source = try DriveTestDirectory(), target = try DriveTestDirectory()
        defer { source.cleanUp(); target.cleanUp() }
        let url = try source.file("Sample.txt", bytes: Data("check my upload".utf8))
        let damaged = UnverifiedUpload(disk: target.disk)
        let code = try LabyrinthFrames.generateCode()
        await #expect(throws: DriveError.invalidArchive) {
            try await DriveArchive.exportToDrive(.finder([url]), code: code, target: damaged)
        }
        let after = try await target.disk.load()
        #expect(after.items.count == 1)
        #expect(after.items.values.allSatisfy { after.isTrashed($0) })
    }

    @Test func shelfListsOnlyLocalEncryptedFilesAndNeverFollowsLinks() async throws {
        let source = try DriveTestDirectory()
        defer { source.cleanUp() }
        let shelf = DriveBackupShelf(root: source.root.appendingPathComponent("Backups"))
        #expect(try await shelf.list().isEmpty)
        let folder = try await shelf.directory()
        let code = try LabyrinthFrames.generateCode()
        let url = try await DriveArchive.export(.drive(DriveCatalog(), source.disk), code: code, to: folder)
        _ = try source.file("Backups/document.txt", bytes: Data("ordinary file".utf8))
        _ = try source.file("Backups/.unfinished.partial", bytes: Data())
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("shortcut.atdlock"), withDestinationURL: url)
        try DiskDriveStorage.makePrivateDirectory(folder.appendingPathComponent("folder.atdlock"))
        let entries = try await shelf.list()
        // Enumeration may return /private/var for a temporary folder under /var.
        // Check the exact file identity and name without resolving shortcut targets.
        #expect(entries.map(\.url.lastPathComponent) == [url.lastPathComponent])
        let listed = try #require(entries.first?.url)
        let info = try listed.resourceValues(forKeys: [.fileResourceIdentifierKey, .isSymbolicLinkKey])
        let expected = try #require(url.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier)
        #expect(info.isSymbolicLink == false)
        #expect(info.fileResourceIdentifier?.isEqual(expected) == true)
        #expect(try entries.first?.size == Int64(Data(contentsOf: url).count))
        #expect(try await DriveArchive.inspect(url, code: code).count == 0)
    }

    @Test func finderRecoveryStreamsCurrentBlocksInOrderAndPreservesExistingFiles() async throws {
        let a = try DriveTestDirectory(), b = try DriveTestDirectory()
        defer { a.cleanUp(); b.cleanUp() }
        var catalog = DriveCatalog()
        let parent = try catalog.createFolder(named: "Reports", parent: nil)
        let earlier = try await DriveFiles.text("first", named: "Journal", parent: parent, catalog: catalog, storage: a.disk)
        let journal = try #require(earlier.selection.first)
        let block = Data(repeating: 0x45, count: DriveFormat.blockSize)
        let payload = block + Data(repeating: 0x26, count: DriveFormat.blockSize) + block + Data([1, 2, 3])
        let file = try a.file("Journal", bytes: payload)
        let changed = try await DriveFiles.importItems([file], into: nil, catalog: earlier.catalog, storage: a.disk, replacing: journal)
        let other = try await DriveFiles.text("unselected", named: "Other", parent: parent, catalog: changed.catalog, storage: a.disk)
        var trash = other.catalog
        let old = try trash.createFolder(named: "Trash", parent: parent)
        try trash.trash([old])
        let snapshot = try await a.disk.save(trash)
        let code = try LabyrinthFrames.generateCode()
        let archive = try await DriveArchive.export(.drive(snapshot, a.disk), code: code, to: a.root)
        let info = try await DriveArchive.inspect(archive, code: code)
        let original = try b.file("Reports/Journal", bytes: Data("safe".utf8))
        let selected = try await DriveArchive.extract(archive, code: code, verified: info, selection: [journal], to: b.root)
        #expect(selected.lastPathComponent == "Reports (2)")
        #expect(try FileManager.default.contentsOfDirectory(atPath: selected.path) == ["Journal"])
        #expect(try Data(contentsOf: selected.appendingPathComponent("Journal")) == payload)
        #expect(try Data(contentsOf: original) == Data("safe".utf8))
        let all = try await DriveArchive.extract(archive, code: code, verified: info, to: b.root)
        #expect(try FileManager.default.contentsOfDirectory(atPath: all.path).sorted() == ["Journal", "Other"])
        #expect(try await b.disk.load().items.isEmpty)
        await #expect(throws: DriveError.missing) {
            try await DriveArchive.extract(archive, code: code, verified: info, selection: [old], to: b.root)
        }
        await #expect(throws: DriveError.missing) {
            try await DriveArchive.extract(archive, code: code, verified: info, selection: [old, parent], to: b.root)
        }
        let truncated = try a.file("Truncated.atdlock", bytes: Data(Data(contentsOf: archive).dropLast()))
        await #expect(throws: DriveError.invalidArchive) {
            try await DriveArchive.extract(truncated, code: code, verified: info, selection: [journal], to: b.root)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: b.root.path).count == 3)
    }

    @Test func shelfPersistsVerificationMetadataAndInvalidatesModifiedFiles() async throws {
        let source = try DriveTestDirectory()
        defer { source.cleanUp() }
        let shelf = DriveBackupShelf(root: source.root.appendingPathComponent("Backups"))
        let folder = try await shelf.directory()
        let saved = try await DriveFiles.text("vault payload", named: "Secret.txt", parent: nil, catalog: DriveCatalog(), storage: source.disk)
        let code = try LabyrinthFrames.generateCode()
        let url = try await DriveArchive.export(.drive(saved.catalog, source.disk), code: code, to: folder)

        // Initially unverified — listing never claims verification without a recorded check.
        let before = try await shelf.list()
        #expect(before.count == 1)
        #expect(before.first?.verification == nil)

        // After recording verification, listing surfaces the persisted metadata.
        let summary = try await DriveArchive.inspect(url, code: code)
        let verifiedAt = Date(timeIntervalSince1970: 1_740_000_000)
        try await shelf.recordVerification(for: url, summary: summary, verifiedAt: verifiedAt)

        let after = try await shelf.list()
        let record = try #require(after.first?.verification)
        #expect(record.itemCount == 1)
        #expect(record.kind == .drive)
        #expect(abs(record.verifiedAt.timeIntervalSince(verifiedAt)) < 1)

        // Modifying the file's modification timestamp invalidates the stored verification.
        let bumpedDate = Date(timeIntervalSince1970: 1_740_000_500)
        try FileManager.default.setAttributes([.modificationDate: bumpedDate], ofItemAtPath: url.path)
        let afterTouch = try await shelf.list()
        #expect(afterTouch.first?.verification == nil)

        // Re-record and then mutate size to confirm size changes also invalidate verification.
        try await shelf.recordVerification(for: url, summary: summary, verifiedAt: verifiedAt)
        #expect(try await shelf.list().first?.verification != nil)
        var modifiedBytes = try Data(contentsOf: url)
        modifiedBytes.append(0x00)
        try modifiedBytes.write(to: url, options: .atomic)
        #expect(try await shelf.list().first?.verification == nil)
    }

    @Test func quickLookPreviewExtractsSingleFileIntoPrivateScratchDirectory() async throws {
        let source = try DriveTestDirectory()
        defer { source.cleanUp() }
        let saved = try await DriveFiles.text("previewable note", named: "Preview.txt", parent: nil, catalog: DriveCatalog(), storage: source.disk)
        let fileID = try #require(saved.selection.first)
        let code = try LabyrinthFrames.generateCode()
        let archive = try await DriveArchive.export(.drive(saved.catalog, source.disk), code: code, to: source.root)
        let summary = try await DriveArchive.inspect(archive, code: code)

        let preview = try await DriveArchive.extractPreviewFile(archive, code: code, verified: summary, itemID: fileID)
        defer { try? FileManager.default.removeItem(at: preview.directory) }

        #expect(preview.file.lastPathComponent == "Preview.txt")
        #expect(try Data(contentsOf: preview.file) == Data("previewable note".utf8))
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: preview.directory.path)
        let dirMode = (dirAttrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(dirMode == 0o700)
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: preview.file.path)
        let fileMode = (fileAttrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(fileMode == 0o600)
    }

    @Test func archiveTreeGroupsFilesAndTrashCascadesSelectionAndDetectsCollisions() async throws {
        let archiveDir = try DriveTestDirectory()
        let localDir = try DriveTestDirectory()
        defer { archiveDir.cleanUp(); localDir.cleanUp() }

        // Build archive catalog: Project/{Identical.txt, Changed.txt, OnlyInArchive.txt} + Trash/Old.txt
        var archiveCat = DriveCatalog()
        let projectFolder = try archiveCat.createFolder(named: "Project", parent: nil)
        let step1 = try await DriveFiles.text("same bytes", named: "Identical.txt", parent: projectFolder, catalog: archiveCat, storage: archiveDir.disk)
        let identicalID = try #require(step1.selection.first)
        let step2 = try await DriveFiles.text("archive version", named: "Changed.txt", parent: projectFolder, catalog: step1.catalog, storage: archiveDir.disk)
        let changedID = try #require(step2.selection.first)
        let step3 = try await DriveFiles.text("brand new", named: "OnlyInArchive.txt", parent: projectFolder, catalog: step2.catalog, storage: archiveDir.disk)
        let newID = try #require(step3.selection.first)
        let step4 = try await DriveFiles.text("trashed", named: "Old.txt", parent: nil, catalog: step3.catalog, storage: archiveDir.disk)
        let trashedID = try #require(step4.selection.first)
        var finalArchive = step4.catalog
        try finalArchive.trash([trashedID])

        // Build local catalog: Project/{Identical.txt (same bytes), Changed.txt (newer bytes)}
        var localCat = DriveCatalog()
        let localProject = try localCat.createFolder(named: "Project", parent: nil)
        let local1 = try await DriveFiles.text("same bytes", named: "Identical.txt", parent: localProject, catalog: localCat, storage: localDir.disk)
        // Sleep briefly so local modification timestamp is strictly newer than archive's Changed.txt
        try await Task.sleep(nanoseconds: 20_000_000)
        let local2 = try await DriveFiles.text("newer local version", named: "Changed.txt", parent: localProject, catalog: local1.catalog, storage: localDir.disk)

        let tree = DriveArchiveTree.build(archive: finalArchive, local: local2.catalog)
        #expect(tree.filesRoots.count == 1)
        #expect(tree.filesRoots.first?.id == projectFolder)
        #expect(tree.filesRoots.first?.collision == .folderExists)
        #expect(tree.filesRoots.first?.hasDescendantConflict == true)
        #expect(tree.trashRoots.map(\.id) == [trashedID])
        #expect(tree.conflictCount == 1)

        // Check collision states on children
        let children = tree.filesRoots.first?.children ?? []
        let byID = Dictionary(uniqueKeysWithValues: children.map { ($0.id, $0.collision) })
        #expect(byID[identicalID] == .identical)
        #expect(byID[newID] == .new)
        if case .newerOnMac = byID[changedID] {
            // Expected
        } else {
            Issue.record("Expected .newerOnMac for Changed.txt, got \(String(describing: byID[changedID]))")
        }

        // Flattening with search query expands ancestors automatically
        let filtered = tree.flattenedRows(section: .files, expanded: [], filter: "OnlyInArchive")
        #expect(filtered.map(\.id) == [projectFolder, newID])
        #expect(filtered.first?.isExpanded == true)

        // Cascading folder selection & child deselection
        var selection: Set<UUID> = []
        tree.toggleSelection(of: projectFolder, in: &selection)
        #expect(tree.selectionState(for: projectFolder, in: selection) == .all)
        #expect(selection.contains(identicalID))
        #expect(selection.contains(changedID))
        #expect(selection.contains(newID))

        tree.toggleSelection(of: changedID, in: &selection)
        #expect(tree.selectionState(for: projectFolder, in: selection) == .partial)
        #expect(!selection.contains(projectFolder))
        #expect(!selection.contains(changedID))
        #expect(selection.contains(identicalID))
        #expect(selection.contains(newID))
    }

    @Test func indexedQuickLookPreviewReadsOnlyTargetBlocksAndRejectsTampering() async throws {
        let source = try DriveTestDirectory()
        defer { source.cleanUp() }

        let blockA = Data(repeating: 0x41, count: DriveFormat.blockSize)
        let blockB = Data(repeating: 0x42, count: DriveFormat.blockSize)
        let targetPayload = blockA + blockB + blockA + Data([9, 8, 7])
        let otherPayload = Data(repeating: 0x77, count: DriveFormat.blockSize)

        let targetInput = try source.file("Target.txt", bytes: targetPayload)
        let otherInput = try source.file("Other.txt", bytes: otherPayload)
        let imported = try await DriveFiles.importItems([targetInput, otherInput], into: nil, catalog: DriveCatalog(), storage: source.disk)
        let targetItem = try #require(imported.catalog.items.values.first { $0.name == "Target.txt" })
        let otherItem = try #require(imported.catalog.items.values.first { $0.name == "Other.txt" })

        let code = try LabyrinthFrames.generateCode()
        let archive = try await DriveArchive.export(.drive(imported.catalog, source.disk), code: code, to: source.root)

        let inspected = try await DriveArchive.inspectWithSession(archive, code: code)
        let activeSession = try #require(inspected.previewSession)
        #expect(activeSession.summary == inspected.summary)
        #expect(activeSession.blockLocations.count == 4)

        final class TotalBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Int64?
            func set(_ newValue: Int64?) {
                lock.lock()
                value = newValue
                lock.unlock()
            }
            var current: Int64? {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
        }
        let reportedTotal = TotalBox()

        let preview = try await DriveArchive.extractPreviewFile(
            archive,
            code: code,
            verified: inspected.summary,
            itemID: targetItem.id,
            previewSession: activeSession,
            progress: { _, total in
                reportedTotal.set(total)
            }
        )
        defer { try? FileManager.default.removeItem(at: preview.directory) }

        // Only Target.txt's 3 unique blocks (blockA, blockB, 3-byte tail) should be read, not Other.txt's block.
        #expect(reportedTotal.current == Int64(2 * DriveFormat.blockSize + 3))
        #expect(preview.file.lastPathComponent == "Target.txt")
        #expect(try Data(contentsOf: preview.file) == targetPayload)
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: preview.directory.path)
        #expect((dirAttrs[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: preview.file.path)
        #expect((fileAttrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        // Corrupt an unrelated file's .content frame on disk:
        // - Indexed preview of Target.txt must still succeed (proving Other.txt's block was not read/decrypted).
        // - Fallback sequential preview (previewSession: nil) must fail with DriveError.invalidArchive.
        let otherKey = try #require(otherItem.current?.blocks?.first)
        let otherLoc = try #require(activeSession.blockLocations[otherKey])
        var otherDamaged = try Data(contentsOf: archive)
        otherDamaged[Int(otherLoc.offset) + 4 + 10] ^= 0xff
        let otherDamagedURL = try source.file("OtherDamaged.atdlock", bytes: otherDamaged)

        let indexedAfterUnrelatedCorruption = try await DriveArchive.extractPreviewFile(
            otherDamagedURL,
            code: code,
            verified: inspected.summary,
            itemID: targetItem.id,
            previewSession: activeSession
        )
        defer { try? FileManager.default.removeItem(at: indexedAfterUnrelatedCorruption.directory) }
        #expect(try Data(contentsOf: indexedAfterUnrelatedCorruption.file) == targetPayload)

        await #expect(throws: DriveError.invalidArchive) {
            try await DriveArchive.extractPreviewFile(
                otherDamagedURL,
                code: code,
                verified: inspected.summary,
                itemID: targetItem.id
            )
        }

        // Corrupt a target block's .content frame: indexed preview must reject it via AEAD.
        let targetKey = try #require(targetItem.current?.blocks?.first)
        let targetLoc = try #require(activeSession.blockLocations[targetKey])
        var targetDamaged = try Data(contentsOf: archive)
        targetDamaged[Int(targetLoc.offset) + 4 + 10] ^= 0xff
        let targetDamagedURL = try source.file("TargetDamaged.atdlock", bytes: targetDamaged)

        await #expect(throws: DriveError.invalidArchive) {
            try await DriveArchive.extractPreviewFile(
                targetDamagedURL,
                code: code,
                verified: inspected.summary,
                itemID: targetItem.id,
                previewSession: activeSession
            )
        }

        // Replacing the archive on disk with another valid archive must fail with DriveError.fileChanged.
        let replacement = try await DriveArchive.export(.drive(imported.catalog, source.disk), code: code, to: source.root)
        await #expect(throws: DriveError.fileChanged) {
            try await DriveArchive.extractPreviewFile(
                replacement,
                code: code,
                verified: inspected.summary,
                itemID: targetItem.id,
                previewSession: activeSession
            )
        }
    }

    @Test func previewSessionDeallocatesImmediatelyWhenReleased() async throws {
        let source = try DriveTestDirectory()
        defer { source.cleanUp() }
        let saved = try await DriveFiles.text("ephemeral", named: "Key.txt", parent: nil, catalog: DriveCatalog(), storage: source.disk)
        let code = try LabyrinthFrames.generateCode()
        let archive = try await DriveArchive.export(.drive(saved.catalog, source.disk), code: code, to: source.root)

        weak var weakSession: DriveArchive.PreviewSession?
        do {
            let inspected = try await DriveArchive.inspectWithSession(archive, code: code)
            let session = try #require(inspected.previewSession)
            weakSession = session
            #expect(weakSession != nil)
        }
        #expect(weakSession == nil)
    }

    @Test func copyFeedbackCountdownTracksElapsedSecondsAndClearsOnExpiry() {
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        var feedback = DriveCodeCopyFeedback()
        #expect(feedback.remainingSeconds(at: t0) == nil)

        feedback.record(42, at: t0)
        #expect(feedback.remainingSeconds(at: t0) == 60)
        #expect(feedback.remainingSeconds(at: t0.addingTimeInterval(17.8)) == 43)
        #expect(feedback.remainingSeconds(at: t0.addingTimeInterval(120)) == 0)

        feedback.refresh(observing: 42, current: 43)
        #expect(feedback.remainingSeconds(at: t0.addingTimeInterval(20)) == nil)
        #expect(feedback.hasCopied)
    }

    @Test func archiveTreeSelectionSummaryAndConflictsOnlyFilterAreAccurate() async throws {
        let archiveDir = try DriveTestDirectory()
        let localDir = try DriveTestDirectory()
        defer { archiveDir.cleanUp(); localDir.cleanUp() }

        var archiveCat = DriveCatalog()
        let folder = try archiveCat.createFolder(named: "Docs", parent: nil)
        let s1 = try await DriveFiles.text(String(repeating: "a", count: 120), named: "Guide.txt", parent: folder, catalog: archiveCat, storage: archiveDir.disk)
        let guideID = try #require(s1.selection.first)
        let s2 = try await DriveFiles.text(String(repeating: "b", count: 80), named: "Notes.txt", parent: folder, catalog: s1.catalog, storage: archiveDir.disk)
        let notesID = try #require(s2.selection.first)
        let s3 = try await DriveFiles.text(String(repeating: "c", count: 50), named: "Old.txt", parent: nil, catalog: s2.catalog, storage: archiveDir.disk)
        let oldID = try #require(s3.selection.first)
        var finalArchive = s3.catalog
        try finalArchive.trash([oldID])

        // Local copy has a newer Notes.txt to trigger a collision
        var localCat = DriveCatalog()
        let localFolder = try localCat.createFolder(named: "Docs", parent: nil)
        try await Task.sleep(nanoseconds: 20_000_000)
        let localSaved = try await DriveFiles.text("newer local notes", named: "Notes.txt", parent: localFolder, catalog: localCat, storage: localDir.disk)

        let tree = DriveArchiveTree.build(archive: finalArchive, local: localSaved.catalog)

        // Full archive summary (empty selection)
        let full = tree.selectionSummary(for: [], in: finalArchive)
        #expect(full.isFullArchive)
        #expect(full.fileCount == 3)
        #expect(full.folderCount == 1)
        #expect(full.trashedCount == 1)
        #expect(full.totalBytes == 250)
        #expect(full.canExtractToFinder)

        // Selecting a folder cascades its child files into byte total
        let folderOnly = tree.selectionSummary(for: [folder], in: finalArchive)
        #expect(!folderOnly.isFullArchive)
        #expect(folderOnly.fileCount == 2)
        #expect(folderOnly.folderCount == 1)
        #expect(folderOnly.trashedCount == 0)
        #expect(folderOnly.totalBytes == 200)
        #expect(folderOnly.canExtractToFinder)

        // Selecting a trashed item disables Save to Finder while reporting exact trashed count
        let withTrash = tree.selectionSummary(for: [guideID, oldID], in: finalArchive)
        #expect(withTrash.fileCount == 2)
        #expect(withTrash.trashedCount == 1)
        #expect(withTrash.totalBytes == 170)
        #expect(!withTrash.canExtractToFinder)

        // conflictsOnly keeps only the ancestor folder and conflicting Notes.txt
        let conflictRows = tree.flattenedRows(section: .files, expanded: [], filter: "", conflictsOnly: true)
        #expect(conflictRows.map(\.id) == [folder, notesID])
        #expect(conflictRows.first?.isExpanded == true)
    }

    @Test func deeplyNestedArchiveTreeMatchesPathsCollisionsFilteringAndSelection() async throws {
        let archiveDir = try DriveTestDirectory()
        let localDir = try DriveTestDirectory()
        defer { archiveDir.cleanUp(); localDir.cleanUp() }

        var archiveCat = DriveCatalog()
        let rootFolder = try archiveCat.createFolder(named: "Root", parent: nil)
        let level1 = try archiveCat.createFolder(named: "Level1", parent: rootFolder)
        let level2 = try archiveCat.createFolder(named: "Level2", parent: level1)
        let level3 = try archiveCat.createFolder(named: "Level3", parent: level2)
        let oldSub = try archiveCat.createFolder(named: "OldSub", parent: level1)

        let s1 = try await DriveFiles.text("deep match", named: "DeepMatch.txt", parent: level3, catalog: archiveCat, storage: archiveDir.disk)
        let deepMatchID = try #require(s1.selection.first)
        let s2 = try await DriveFiles.text("same bytes", named: "DeepIdentical.txt", parent: level3, catalog: s1.catalog, storage: archiveDir.disk)
        let deepIdenticalID = try #require(s2.selection.first)
        let s3 = try await DriveFiles.text("older archive", named: "DeepConflict.txt", parent: level3, catalog: s2.catalog, storage: archiveDir.disk)
        let deepConflictID = try #require(s3.selection.first)
        let s4 = try await DriveFiles.text("inside trashed folder", named: "ArchivedOld.txt", parent: oldSub, catalog: s3.catalog, storage: archiveDir.disk)
        let archivedOldID = try #require(s4.selection.first)
        let s5 = try await DriveFiles.text("root trash", named: "RootTrash.txt", parent: nil, catalog: s4.catalog, storage: archiveDir.disk)
        let rootTrashID = try #require(s5.selection.first)

        var finalArchive = s5.catalog
        try finalArchive.trash([oldSub, rootTrashID])

        var localCat = DriveCatalog()
        let lRoot = try localCat.createFolder(named: "Root", parent: nil)
        let l1 = try localCat.createFolder(named: "Level1", parent: lRoot)
        let l2 = try localCat.createFolder(named: "Level2", parent: l1)
        let l3 = try localCat.createFolder(named: "Level3", parent: l2)
        let lStep1 = try await DriveFiles.text("same bytes", named: "DeepIdentical.txt", parent: l3, catalog: localCat, storage: localDir.disk)
        try await Task.sleep(nanoseconds: 20_000_000)
        let lStep2 = try await DriveFiles.text("newer local", named: "DeepConflict.txt", parent: l3, catalog: lStep1.catalog, storage: localDir.disk)

        let tree = DriveArchiveTree.build(archive: finalArchive, local: lStep2.catalog)

        #expect(tree.filesRoots.map(\.id) == [rootFolder])
        #expect(tree.trashRoots.map(\.id) == [oldSub, rootTrashID])
        #expect(tree.conflictCount == 1)
        #expect(tree.descendantCount(of: rootFolder) == 6)
        #expect(tree.descendantCount(of: level1) == 5)
        #expect(tree.descendantCount(of: level3) == 3)
        #expect(tree.descendantCount(of: oldSub) == 1)

        let rootNode = try #require(tree.filesRoots.first)
        let level1Node = try #require(rootNode.children.first)
        let level2Node = try #require(level1Node.children.first)
        let level3Node = try #require(level2Node.children.first)
        #expect(rootNode.hasDescendantConflict)
        #expect(level1Node.hasDescendantConflict)
        #expect(level2Node.hasDescendantConflict)
        #expect(level3Node.hasDescendantConflict)

        let matchNode = try #require(level3Node.children.first { $0.id == deepMatchID })
        #expect(matchNode.relativePath == "Root/Level1/Level2/Level3/DeepMatch.txt")
        #expect(matchNode.collision == .new)

        let identicalNode = try #require(level3Node.children.first { $0.id == deepIdenticalID })
        #expect(identicalNode.collision == .identical)

        let conflictNode = try #require(level3Node.children.first { $0.id == deepConflictID })
        if case .newerOnMac = conflictNode.collision {
            // Expected
        } else {
            Issue.record("Expected .newerOnMac for DeepConflict.txt, got \(conflictNode.collision)")
        }

        let trashFolderNode = try #require(tree.trashRoots.first)
        #expect(trashFolderNode.relativePath == "Root/Level1/OldSub")
        #expect(trashFolderNode.children.first?.relativePath == "Root/Level1/OldSub/ArchivedOld.txt")

        // Filtered rows auto-expand every ancestor in pre-order.
        let filteredFiles = tree.flattenedRows(section: .files, expanded: [], filter: "DeepMatch")
        #expect(filteredFiles.map(\.id) == [rootFolder, level1, level2, level3, deepMatchID])
        let allAncestorsExpanded = filteredFiles.dropLast().allSatisfy(\.isExpanded)
        #expect(allAncestorsExpanded)
        #expect(filteredFiles.last?.isExpanded == false)

        let filteredTrash = tree.flattenedRows(section: .trash, expanded: [], filter: "ArchivedOld")
        #expect(filteredTrash.map(\.id) == [oldSub, archivedOldID])
        #expect(filteredTrash.first?.isExpanded == true)

        // Cascading select + deep child deselect.
        var selection: Set<UUID> = []
        tree.toggleSelection(of: rootFolder, in: &selection)
        #expect(tree.selectionState(for: rootFolder, in: selection) == .all)
        tree.toggleSelection(of: deepMatchID, in: &selection)
        #expect(tree.selectionState(for: deepMatchID, in: selection) == .none)
        #expect(tree.selectionState(for: level3, in: selection) == .partial)
        #expect(tree.selectionState(for: level2, in: selection) == .partial)
        #expect(tree.selectionState(for: level1, in: selection) == .partial)
        #expect(tree.selectionState(for: rootFolder, in: selection) == .partial)
        #expect(selection.contains(deepIdenticalID))
        #expect(selection.contains(deepConflictID))
    }

    @MainActor
    @Test func explorerStateCachesFlattenedRowsAndTracksSelectionInConstantTime() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        var catalog = DriveCatalog()
        let rootFolder = try catalog.createFolder(named: "Workspace", parent: nil)
        let subA = try catalog.createFolder(named: "Alpha", parent: rootFolder)
        let subB = try catalog.createFolder(named: "Beta", parent: rootFolder)
        let f1 = try await DriveFiles.text("one", named: "One.txt", parent: subA, catalog: catalog, storage: dir.disk)
        let oneID = try #require(f1.selection.first)
        let f2 = try await DriveFiles.text("two", named: "Two.txt", parent: subA, catalog: f1.catalog, storage: dir.disk)
        let twoID = try #require(f2.selection.first)
        let f3 = try await DriveFiles.text("three", named: "Three.txt", parent: subB, catalog: f2.catalog, storage: dir.disk)
        let threeID = try #require(f3.selection.first)
        let f4 = try await DriveFiles.text("old", named: "Trashed.txt", parent: nil, catalog: f3.catalog, storage: dir.disk)
        let trashedID = try #require(f4.selection.first)
        var finalCatalog = f4.catalog
        try finalCatalog.trash([trashedID])

        let tree = DriveArchiveTree.build(archive: finalCatalog, local: nil)
        let state = DriveArchiveExplorerState()
        state.load(tree: tree)
        #expect(state.flattenCount == 1)
        #expect(state.expandedFolders == [rootFolder])

        func assertSelectionParity() {
            for id in tree.preOrderIDs {
                #expect(state.selectionState(for: id) == tree.selectionState(for: id, in: state.selection))
            }
        }

        let baselineFlattens = state.flattenCount

        // Focus, preview loading, and selection changes must NEVER re-flatten rows.
        state.focusedItemID = oneID
        state.loadingPreviewID = oneID
        state.loadingPreviewID = nil
        #expect(state.flattenCount == baselineFlattens)

        state.selectAll()
        #expect(state.flattenCount == baselineFlattens)
        assertSelectionParity()
        #expect(state.selectionState(for: rootFolder) == .all)
        #expect(state.selectionState(for: trashedID) == .all)

        // Uncheck one leaf inside a fully selected nested folder.
        state.toggleSelection(of: oneID)
        #expect(state.flattenCount == baselineFlattens)
        assertSelectionParity()
        #expect(state.selectionState(for: oneID) == .none)
        #expect(state.selectionState(for: subA) == .partial)
        #expect(state.selectionState(for: subB) == .all)
        #expect(state.selectionState(for: rootFolder) == .partial)

        // Re-check that leaf; ancestors promote back to .all.
        state.toggleSelection(of: oneID)
        #expect(state.flattenCount == baselineFlattens)
        assertSelectionParity()
        #expect(state.selectionState(for: subA) == .all)
        #expect(state.selectionState(for: rootFolder) == .all)

        // Uncheck an entire subfolder while root is selected.
        state.toggleSelection(of: subA)
        #expect(state.flattenCount == baselineFlattens)
        assertSelectionParity()
        #expect(state.selectionState(for: subA) == .none)
        #expect(state.selectionState(for: oneID) == .none)
        #expect(state.selectionState(for: twoID) == .none)
        #expect(state.selectionState(for: subB) == .all)
        #expect(state.selectionState(for: rootFolder) == .partial)

        // Clear selection -> everything .none.
        state.clearSelection()
        #expect(state.flattenCount == baselineFlattens)
        assertSelectionParity()
        #expect(state.selectionState(for: rootFolder) == .none)

        // Toggle partial folder ON -> selects remaining descendants and promotes if applicable.
        state.toggleSelection(of: oneID)
        #expect(state.selectionState(for: subA) == .partial)
        state.toggleSelection(of: subA)
        #expect(state.flattenCount == baselineFlattens)
        assertSelectionParity()
        #expect(state.selectionState(for: subA) == .all)
        #expect(state.selectionState(for: twoID) == .all)
        #expect(state.selectionState(for: rootFolder) == .partial)

        // Search, conflictsOnly, resetFilters, and expansion changes DO re-flatten rows cleanly.
        state.search = "Three"
        #expect(state.flattenCount == baselineFlattens + 1)
        #expect(state.filesRows.map(\.id) == [rootFolder, subB, threeID])
        #expect(state.trashRows.isEmpty)
        #expect(state.allVisibleRows.map(\.id) == [rootFolder, subB, threeID])

        // Identical search assignment is a no-op.
        state.search = "Three"
        #expect(state.flattenCount == baselineFlattens + 1)

        // conflictsOnly hides non-conflicting files and trash, and resetFilters batches into 1 flatten.
        state.conflictsOnly = true
        #expect(state.flattenCount == baselineFlattens + 2)
        #expect(!state.hasMatches)

        state.resetFilters()
        #expect(state.flattenCount == baselineFlattens + 3)
        #expect(!state.conflictsOnly)
        #expect(state.search.isEmpty)
        #expect(state.hasMatches)

        state.toggleExpanded(rootFolder)
        #expect(state.flattenCount == baselineFlattens + 4)
        #expect(state.filesRows.map(\.id) == [rootFolder])

        state.reset()
        #expect(state.archiveTree == nil)
        #expect(state.filesRows.isEmpty)
        #expect(state.trashRows.isEmpty)
        #expect(state.allVisibleRows.isEmpty)
        #expect(state.selection.isEmpty)
    }

    @Test("Backups, Archive Sheet, Snapshot Diff, Activity, and Private App State render cleanly in Dark and Light appearances")
    @MainActor
    func renderBackupsAndActivitySurfacesDarkAndLight() async throws {
        let exportDir = ProcessInfo.processInfo.environment["ATPROTODRIVE_EXPORT_VISUALS_DIR"]
            .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }

        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let library = DriveLibrary(root: dir.root, isSample: false)
        let store = BackupStore(rootDirectory: dir.root.appendingPathComponent("RepoBackups", isDirectory: true))
        let queue = TransferQueue.inMemory()
        queue.seedActivitySample()
        let session = BrowserSession()
        let suiteName = "ATProtoDrive.VisualCapture.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let accountStore = AccountStore(userDefaults: defaults)

        // Populate 2 real encrypted backups on shelf (1 verified, 1 unverified)
        let shelfFolder = try await library.backups.directory()
        var cat = DriveCatalog()
        let folder = try cat.createFolder(named: "Field Research", parent: nil)
        let f1 = try await DriveFiles.text("Research summary notes\n", named: "Summary.md", parent: folder, catalog: cat, storage: library.disk)
        let f2 = try await DriveFiles.text("Budget table values\n", named: "Budget.csv", parent: folder, catalog: f1.catalog, storage: library.disk)
        let f3 = try await DriveFiles.text("Archived draft\n", named: "Draft-v1.txt", parent: nil, catalog: f2.catalog, storage: library.disk)
        var withTrash = f3.catalog
        if let f3ID = f3.selection.first { try withTrash.trash([f3ID]) }
        let savedCatalog = try await library.disk.save(withTrash)

        let code = try LabyrinthFrames.generateCode()
        let archiveURL = try await DriveArchive.export(.drive(savedCatalog, library.disk), code: code, to: shelfFolder)
        let verifiedSummary = try await DriveArchive.inspect(archiveURL, code: code)
        try await library.backups.recordVerification(for: archiveURL, summary: verifiedSummary)
        _ = try await DriveArchive.export(.drive(DriveCatalog(), library.disk), code: code, to: shelfFolder)
        library.backupsChanged()

        // Create local conflict for archive tree preview
        var localCat = DriveCatalog()
        let localFolder = try localCat.createFolder(named: "Field Research", parent: nil)
        try await Task.sleep(nanoseconds: 20_000_000)
        let localConflict = try await DriveFiles.text("Newer local summary\n", named: "Summary.md", parent: localFolder, catalog: localCat, storage: dir.disk)
        let previewCatalog = try #require(verifiedSummary.catalog)
        let previewTree = DriveArchiveTree.build(archive: previewCatalog, local: localConflict.catalog)

        // Synthetic snapshot diff fixtures
        let did = "did:plc:ewvi7nxzyoun6zhxrhs64oiz"
        let pdsURL = try #require(URL(string: "https://alice.pds.example"))
        let baselineManifest = BackupManifest(
            createdAt: Date().addingTimeInterval(-86_400 * 5),
            accessClassification: .publicRepository(did: did),
            did: did,
            handle: "alice.bsky.social",
            pdsURL: pdsURL,
            commitRev: "3l3vbfz2zsk10",
            commitCID: "bafyreia000baseline0001",
            carSHA256: "4f9a2c1e8b3d7f6a1209348576abcdef0123456789abcdef0123456789abcdef",
            carByteCount: 248_400,
            recordCount: 3,
            collectionCounts: ["app.bsky.actor.profile": 1, "app.bsky.feed.post": 2],
            verified: true,
            verificationSummary: "Cryptographically verified",
            verificationTier: .cryptographicallyVerified
        )
        let targetManifest = BackupManifest(
            createdAt: Date().addingTimeInterval(-3_600),
            accessClassification: .publicRepository(did: did),
            did: did,
            handle: "alice.bsky.social",
            pdsURL: pdsURL,
            commitRev: "3l3vbfz2zsk22",
            commitCID: "bafyreia000target000002",
            carSHA256: "9c8d7e6f5a4b3c2d1e0f9a8b7c6d5e4f3a2b1c0d9e8f7a6b5c4d3e2f1a0b9c8d",
            carByteCount: 264_910,
            recordCount: 3,
            collectionCounts: ["app.bsky.actor.profile": 1, "app.bsky.feed.post": 2],
            verified: true,
            verificationSummary: "Cryptographically verified",
            verificationTier: .cryptographicallyVerified
        )
        let baselinePkg = BackupPackageSummary(packageURL: dir.root.appendingPathComponent("RepoBackups/baseline.atprotodrivebackup"), manifest: baselineManifest)
        let targetPkg = BackupPackageSummary(packageURL: dir.root.appendingPathComponent("RepoBackups/target.atprotodrivebackup"), manifest: targetManifest)
        let spaceManifest = BackupManifest(
            createdAt: Date().addingTimeInterval(-7_200),
            accessClassification: .permissionedSpace(spaceURI: "at:space/\(did)/blue.catbird.drive/shared-notes", writerDID: did),
            did: did,
            handle: "alice.bsky.social",
            pdsURL: pdsURL,
            spaceURI: "at:space/\(did)/blue.catbird.drive/shared-notes",
            commitRev: "3l3vbfz2zsk19",
            commitCID: "bafyreia000space000003",
            carSHA256: "7a6b5c4d3e2f1a0b9c8d7e6f5a4b3c2d1e0f9a8b7c6d5e4f3a2b1c0d9e8f7a6b",
            carByteCount: 112_800,
            recordCount: 12,
            collectionCounts: ["blue.catbird.drive.item": 12],
            verified: true,
            verificationSummary: "Space STAR archive verified",
            verificationTier: .cryptographicallyVerified
        )
        let spacePkg = BackupPackageSummary(packageURL: dir.root.appendingPathComponent("RepoBackups/space.atprotodrivebackup"), manifest: spaceManifest)
        for pkg in [baselinePkg, targetPkg, spacePkg] {
            try FileManager.default.createDirectory(at: pkg.packageURL, withIntermediateDirectories: true)
            try BackupCoding.makeEncoder().encode(pkg.manifest)
                .write(to: pkg.packageURL.appendingPathComponent(BackupManifest.manifestFilename), options: [.atomic])
        }
        await store.reload()
        let baselineRecords = [
            BackupRecordEntry(collection: "app.bsky.actor.profile", rkey: "self", cid: "bafyreiprof111111111", prettyJSON: "{\n  \"displayName\": \"Alice\"\n}"),
            BackupRecordEntry(collection: "app.bsky.feed.post", rkey: "3kpost1", cid: "bafyreipost11111111", prettyJSON: "{\n  \"$type\": \"app.bsky.feed.post\",\n  \"langs\": [\"en\"],\n  \"text\": \"Initial field draft\"\n}"),
            BackupRecordEntry(collection: "app.bsky.feed.post", rkey: "3kdrop1", cid: "bafyreidrop11111111", prettyJSON: "{\n  \"$type\": \"app.bsky.feed.post\",\n  \"text\": \"Retired announcement\"\n}")
        ]
        let targetRecords = [
            BackupRecordEntry(collection: "app.bsky.actor.profile", rkey: "self", cid: "bafyreiprof111111111", prettyJSON: "{\n  \"displayName\": \"Alice\"\n}"),
            BackupRecordEntry(collection: "app.bsky.feed.post", rkey: "3kpost1", cid: "bafyreipost22222222", prettyJSON: "{\n  \"$type\": \"app.bsky.feed.post\",\n  \"langs\": [\"en\"],\n  \"text\": \"Verified field release notes\",\n  \"pinned\": true\n}"),
            BackupRecordEntry(collection: "app.bsky.feed.post", rkey: "3knew01", cid: "bafyreinew111111111", prettyJSON: "{\n  \"$type\": \"app.bsky.feed.post\",\n  \"text\": \"Encrypted backup drill completed\"\n}")
        ]

        // Private App State preview items
        let prefItems = [
            PreferenceSummaryItem(
                id: "0-adult",
                typeIdentifier: "app.bsky.actor.defs#adultContentPref",
                title: "Adult Content",
                symbolName: "eye.trianglebadge.exclamationmark",
                subtitle: "Enabled",
                details: ["Adult content visibility: Enabled"],
                rawItemJSON: "{\n  \"$type\": \"app.bsky.actor.defs#adultContentPref\",\n  \"enabled\": true\n}"
            ),
            PreferenceSummaryItem(
                id: "1-feeds",
                typeIdentifier: "app.bsky.actor.defs#savedFeedsPrefV2",
                title: "Saved Feeds",
                symbolName: "pin.square",
                subtitle: "4 feeds (2 pinned)",
                details: ["Pinned (timeline): following", "Pinned (feed): at://did:plc:catbird/app.bsky.feed.generator/discover"],
                rawItemJSON: "{\n  \"$type\": \"app.bsky.actor.defs#savedFeedsPrefV2\",\n  \"items\": [\n    { \"pinned\": true, \"type\": \"timeline\", \"value\": \"following\" }\n  ]\n}"
            ),
            PreferenceSummaryItem(
                id: "2-labelers",
                typeIdentifier: "app.bsky.actor.defs#labelersPref",
                title: "Subscribed Labelers",
                symbolName: "shield.lefthalf.filled",
                subtitle: "1 labeler",
                details: ["did:plc:ar7c4by46qjdydhdevvrndac"],
                rawItemJSON: "{\n  \"$type\": \"app.bsky.actor.defs#labelersPref\",\n  \"labelers\": [{ \"did\": \"did:plc:ar7c4by46qjdydhdevvrndac\" }]\n}"
            )
        ]
        let rawPrefJSON = "[\n  {\n    \"$type\": \"app.bsky.actor.defs#adultContentPref\",\n    \"enabled\": true\n  }\n]"

        func renderPNG<V: View>(
            _ content: V,
            size: CGSize,
            dark: Bool,
            filename: String
        ) async throws {
            let appearanceName: NSAppearance.Name = dark ? .darkAqua : .aqua
            let appearance = try #require(NSAppearance(named: appearanceName))
            let wrapped = content
                .frame(width: size.width, height: size.height)
                .environment(\.colorScheme, dark ? .dark : .light)
            let hosting = NSHostingView(rootView: wrapped)
            hosting.appearance = appearance
            hosting.frame = NSRect(origin: .zero, size: size)

            let window = NSWindow(
                contentRect: NSRect(origin: NSPoint(x: -20_000, y: -20_000), size: size),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.appearance = appearance
            window.backgroundColor = .windowBackgroundColor
            window.contentView = hosting
            window.orderBack(nil)
            defer { window.close() }

            // Let async `.task` loaders populate shelf/destination checks cleanly.
            try await Task.sleep(for: .milliseconds(250))
            hosting.layoutSubtreeIfNeeded()
            window.displayIfNeeded()

            let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            let data = try #require(rep.representation(using: .png, properties: [:]))
            #expect(data.count > 4_000)

            if let exportDir {
                try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
                try data.write(to: exportDir.appendingPathComponent(filename), options: [.atomic])
            }
        }

        // 1. Encrypted Backups Hub (Dark + Light)
        let hubView = DriveRecoveryView(library: library, store: store, queue: queue, session: session)
            .environment(accountStore)
        try await renderPNG(hubView, size: CGSize(width: 960, height: 760), dark: true, filename: "drive-recovery-hub-dark.png")
        try await renderPNG(hubView, size: CGSize(width: 960, height: 760), dark: false, filename: "drive-recovery-hub-light.png")

        // 2. Drive Archive Sheet — Create ceremony + Selective Restore Tree (Dark)
        let createSheet = DriveArchiveSheet(source: .drive(savedCatalog, library.disk), library: library, store: store, queue: queue)
            .environment(accountStore)
        try await renderPNG(createSheet, size: CGSize(width: 580, height: 540), dark: true, filename: "drive-archive-create-dark.png")

        let selectedFileIDs = Set(previewTree.filesRoots.first?.children.prefix(1).map(\.id) ?? [])
        let treeSheet = DriveArchiveSheet(
            previewVerifiedSummary: verifiedSummary,
            previewTree: previewTree,
            previewInputURL: archiveURL,
            previewSelection: selectedFileIDs,
            library: library,
            store: store,
            queue: queue
        ).environment(accountStore)
        try await renderPNG(treeSheet, size: CGSize(width: 760, height: 680), dark: true, filename: "drive-archive-tree-dark.png")

        // 3. Repository Backups List & Snapshot Diff Browser (Dark + Light)
        let backupsListView = BackupsView(accountDID: did, backupStore: store)
            .environment(accountStore)
            .environment(library)
            .environment(queue)
        try await renderPNG(backupsListView, size: CGSize(width: 1080, height: 680), dark: true, filename: "backups-repo-list-dark.png")
        try await renderPNG(backupsListView, size: CGSize(width: 1080, height: 680), dark: false, filename: "backups-repo-list-light.png")

        let diffView = LocalBackupBrowserView(
            previewTargetPackage: targetPkg,
            previewBaselinePackage: baselinePkg,
            baselineRecords: baselineRecords,
            targetRecords: targetRecords,
            focusedID: "app.bsky.feed.post/3kpost1"
        ).environment(accountStore)
        try await renderPNG(diffView, size: CGSize(width: 1180, height: 760), dark: true, filename: "backups-diff-browser-dark.png")
        try await renderPNG(diffView, size: CGSize(width: 1180, height: 760), dark: false, filename: "backups-diff-browser-light.png")

        // 4. Durable Activity Console (Dark + Light)
        let activityView = ActivityView(transferQueue: queue).environment(accountStore)
        try await renderPNG(activityView, size: CGSize(width: 1080, height: 680), dark: true, filename: "activity-console-dark.png")
        try await renderPNG(activityView, size: CGSize(width: 1080, height: 680), dark: false, filename: "activity-console-light.png")

        // 5. Private App State (Dark + Light)
        let privateView = PrivateAppStateView(
            accountDID: did,
            previewResult: .loaded(prefItems, rawJSON: rawPrefJSON),
            initialSearch: "",
            initialExpandedIDs: ["1-feeds"]
        ).environment(accountStore)
        try await renderPNG(privateView, size: CGSize(width: 960, height: 680), dark: true, filename: "private-app-state-dark.png")
        try await renderPNG(privateView, size: CGSize(width: 960, height: 680), dark: false, filename: "private-app-state-light.png")

        // 6. Inline Archive Recovery Workspace (Dark + Light)
        let inlineWorkspace = DriveArchiveWorkspaceView(
            previewVerifiedSummary: verifiedSummary,
            previewTree: previewTree,
            previewInputURL: archiveURL,
            previewSelection: selectedFileIDs,
            session: session,
            library: library,
            store: store,
            queue: queue
        ).environment(accountStore)
        try await renderPNG(inlineWorkspace, size: CGSize(width: 1050, height: 760), dark: true, filename: "drive-archive-inline-workspace-dark.png")
        try await renderPNG(inlineWorkspace, size: CGSize(width: 1050, height: 760), dark: false, filename: "drive-archive-inline-workspace-light.png")
    }

    @MainActor
    func testBrowserSessionInlineArchiveSessionLifecycle() {
        let session = BrowserSession(selectedSource: .global(.backups))
        XCTAssertNil(session.activeArchiveSession)
        XCTAssertFalse(session.supportsInspector)

        let archiveSession = ActiveArchiveSession(
            source: nil,
            originLabel: "Backups"
        )
        session.openArchiveSession(archiveSession)
        XCTAssertEqual(session.activeArchiveSession?.id, archiveSession.id)
        XCTAssertTrue(session.supportsInspector)
        XCTAssertEqual(session.selectedSource, .global(.backups))

        // Navigation guard blocks leaving while an archive operation is in progress.
        let guardOwner = UUID()
        var allowLeave = false
        session.navigationGuard = BrowserSession.NavigationGuard(ownerID: guardOwner) { _ in allowLeave }
        session.selectSource(.global(.localDrive))
        XCTAssertEqual(session.activeArchiveSession?.id, archiveSession.id)
        XCTAssertEqual(session.selectedSource, .global(.backups))

        // Re-clicking the active sidebar item while unlocked exits the inline archive canvas.
        allowLeave = true
        session.selectSource(.global(.backups))
        XCTAssertNil(session.activeArchiveSession)

        // Opening again and navigating to another source clears activeArchiveSession.
        session.openArchiveSession(archiveSession)
        session.selectSource(.global(.localDrive))
        XCTAssertNil(session.activeArchiveSession)
        XCTAssertEqual(session.selectedSource, .global(.localDrive))
        session.navigationGuard = nil
    }

    @MainActor
    func testArchiveTreeLocalMatchesAndStatusFilter() throws {
        let now = Date()
        let earlier = now.addingTimeInterval(-3600)

        let folderID = UUID()
        let conflictID = UUID()
        let newID = UUID()
        let identicalID = UUID()

        let sharedBlocks = ["bafkreiidentical"]
        let archiveBlocks = ["bafkreiarchive"]
        let localBlocks = ["bafkreilocal"]

        var archive = DriveCatalog()
        try archive.insert(DriveItem(id: folderID, parent: nil, name: "Work", kind: .folder, date: earlier))
        try archive.insert(DriveItem(
            id: conflictID,
            parent: folderID,
            name: "Specs.md",
            kind: .file,
            date: earlier,
            versions: [DriveVersion(date: earlier, size: 128, blocks: archiveBlocks)]
        ))
        try archive.insert(DriveItem(
            id: newID,
            parent: folderID,
            name: "Draft.md",
            kind: .file,
            date: earlier,
            versions: [DriveVersion(date: earlier, size: 64, blocks: archiveBlocks)]
        ))
        try archive.insert(DriveItem(
            id: identicalID,
            parent: folderID,
            name: "Notes.md",
            kind: .file,
            date: earlier,
            versions: [DriveVersion(date: earlier, size: 64, blocks: sharedBlocks)]
        ))

        let localFolderID = UUID()
        let localConflictID = UUID()
        let localIdenticalID = UUID()
        var local = DriveCatalog()
        try local.insert(DriveItem(id: localFolderID, parent: nil, name: "Work", kind: .folder, date: earlier))
        try local.insert(DriveItem(
            id: localConflictID,
            parent: localFolderID,
            name: "Specs.md",
            kind: .file,
            date: now,
            versions: [DriveVersion(date: now, size: 256, blocks: localBlocks)]
        ))
        try local.insert(DriveItem(
            id: localIdenticalID,
            parent: localFolderID,
            name: "Notes.md",
            kind: .file,
            date: earlier,
            versions: [DriveVersion(date: earlier, size: 64, blocks: sharedBlocks)]
        ))

        let tree = DriveArchiveTree.build(archive: archive, local: local)
        XCTAssertEqual(tree.conflictCount, 1)
        XCTAssertEqual(tree.localMatch(for: conflictID)?.id, localConflictID)
        XCTAssertEqual(tree.localMatch(for: identicalID)?.id, localIdenticalID)
        XCTAssertNil(tree.localMatch(for: newID))
        XCTAssertEqual(tree.firstConflictOrFileID(), conflictID)

        let explorer = DriveArchiveExplorerState()
        explorer.load(tree: tree, initialExpanded: tree.expandableFolderIDs)
        XCTAssertEqual(explorer.statusFilter, .all)
        XCTAssertFalse(explorer.conflictsOnly)
        XCTAssertEqual(explorer.filesRows.count, 4)

        explorer.statusFilter = .conflicts
        XCTAssertTrue(explorer.conflictsOnly)
        XCTAssertEqual(explorer.filesRows.map(\.id), [folderID, conflictID])

        explorer.statusFilter = .new
        XCTAssertFalse(explorer.conflictsOnly)
        XCTAssertEqual(explorer.filesRows.map(\.id), [folderID, newID])

        explorer.conflictsOnly = true
        XCTAssertEqual(explorer.statusFilter, .conflicts)
        explorer.resetFilters()
        XCTAssertEqual(explorer.statusFilter, .all)
        XCTAssertEqual(explorer.filesRows.count, 4)
    }

    @MainActor
    func testArchiveExplorerConflictResolutionRestorePlan() throws {
        let now = Date()
        let earlier = now.addingTimeInterval(-3600)

        let folderID = UUID()
        let conflictID = UUID()
        let siblingID = UUID()
        let localFolderID = UUID()
        let localConflictID = UUID()

        let archiveBlocks = ["bafkreiarchive2"]
        let localBlocks = ["bafkreilocal2"]

        var archive = DriveCatalog()
        try archive.insert(DriveItem(id: folderID, parent: nil, name: "Docs", kind: .folder, date: earlier))
        try archive.insert(DriveItem(
            id: conflictID,
            parent: folderID,
            name: "Report.pdf",
            kind: .file,
            date: earlier,
            versions: [DriveVersion(date: earlier, size: 100, blocks: archiveBlocks)]
        ))
        try archive.insert(DriveItem(
            id: siblingID,
            parent: folderID,
            name: "Appendix.pdf",
            kind: .file,
            date: earlier,
            versions: [DriveVersion(date: earlier, size: 100, blocks: archiveBlocks)]
        ))

        var local = DriveCatalog()
        try local.insert(DriveItem(id: localFolderID, parent: nil, name: "Docs", kind: .folder, date: earlier))
        try local.insert(DriveItem(
            id: localConflictID,
            parent: localFolderID,
            name: "Report.pdf",
            kind: .file,
            date: now,
            versions: [DriveVersion(date: now, size: 200, blocks: localBlocks)]
        ))

        let tree = DriveArchiveTree.build(archive: archive, local: local)
        let explorer = DriveArchiveExplorerState()
        explorer.load(tree: tree, initialExpanded: tree.expandableFolderIDs)

        // Default resolution is Restore Copy (full archive, no local replacements).
        XCTAssertEqual(explorer.resolution(for: conflictID), .restoreCopy)
        let defaultPlan = explorer.resolvedRestorePlan()
        XCTAssertNil(defaultPlan.selection)
        XCTAssertTrue(defaultPlan.localIDsToReplace.isEmpty)
        XCTAssertFalse(defaultPlan.isEmptySelection)

        // Replace targets the local item ID for Trashing before restore.
        explorer.setResolution(.replace, for: conflictID)
        let replacePlan = explorer.resolvedRestorePlan()
        XCTAssertNil(replacePlan.selection)
        XCTAssertEqual(replacePlan.localIDsToReplace, [localConflictID])
        XCTAssertFalse(replacePlan.isEmptySelection)

        // Keep Local excludes the conflicting file AND its ancestor folder so recoverySelection
        // only restores the surviving sibling without pulling the excluded file back in.
        explorer.setResolution(.keepLocal, for: conflictID)
        let keepLocalPlan = explorer.resolvedRestorePlan()
        XCTAssertEqual(keepLocalPlan.selection, [siblingID])
        XCTAssertTrue(keepLocalPlan.localIDsToReplace.isEmpty)
        XCTAssertFalse(keepLocalPlan.isEmptySelection)

        // When only the conflicting file is selected and marked Keep Local, plan is empty.
        explorer.toggleSelection(of: conflictID)
        let emptyPlan = explorer.resolvedRestorePlan()
        XCTAssertTrue(emptyPlan.isEmptySelection)
    }

    @Test func restoreToAnyDriveStorageCommitsFilesVersionsAndTrashWithoutPublishingDamagedArchives() async throws {
        let source = try DriveTestDirectory()
        defer { source.cleanUp() }
        let first = try await DriveFiles.text("cloud edition v1", named: "Plan.txt", parent: nil, catalog: DriveCatalog(), storage: source.disk)
        let fileID = try #require(first.selection.first)
        let secondFile = try source.file("v2", bytes: Data("cloud edition v2".utf8))
        var changes = try await DriveFiles.importItems([secondFile], into: nil, catalog: first.catalog,
                                                       storage: source.disk, replacing: fileID).catalog
        let folder = try changes.createFolder(named: "Archived Folder", parent: nil)
        try changes.star([fileID], value: true)
        try changes.trash([folder])
        let snapshot = try await source.disk.save(changes)

        let code = try LabyrinthFrames.generateCode()
        let exported = try await DriveArchive.exportVerified(.drive(snapshot, source.disk), code: code, to: source.root)
        #expect(exported.summary.kind == .drive)
        #expect(exported.summary.count == 2)

        let cloudTarget = DriveTestSpace().drive()
        let result = try await DriveArchive.restore(
            exported.url,
            code: code,
            to: cloudTarget,
            repositories: source.root,
            verified: exported.summary
        )
        guard case .drive(let change) = result else {
            Issue.record("Expected Drive restore result")
            return
        }
        let loaded = try await cloudTarget.load()
        #expect(change.catalog == loaded)
        let restoredFile = try #require(loaded.items.values.first { $0.name == "Plan.txt" })
        #expect(restoredFile.starred && restoredFile.versions.count == 2)
        #expect(loaded.items.values.contains { $0.name == "Archived Folder" && $0.trashedAt != nil })
        #expect(try await DriveFiles.read(restoredFile.versions[0], from: cloudTarget, maximum: 1024) == Data("cloud edition v1".utf8))
        #expect(try await DriveFiles.read(restoredFile.versions[1], from: cloudTarget, maximum: 1024) == Data("cloud edition v2".utf8))

        // Corrupt ciphertext must never commit to cloud storage.
        var corrupted = try Data(contentsOf: exported.url)
        corrupted[corrupted.count / 2] ^= 0xff
        let badURL = try source.file("damaged-cloud.atdlock", bytes: corrupted)
        let cleanCloud = DriveTestSpace().drive()
        await #expect(throws: (any Error).self) {
            try await DriveArchive.restore(badURL, code: code, to: cleanCloud, repositories: source.root)
        }
        #expect(try await cleanCloud.load() == DriveCatalog())
    }

    @Test func shelfTrashRemovesArchiveAndClearsVerificationHistory() async throws {
        let source = try DriveTestDirectory()
        defer { source.cleanUp() }
        let shelf = DriveBackupShelf(root: source.root.appendingPathComponent("Backups"))
        let folder = try await shelf.directory()
        let saved = try await DriveFiles.text("shelf payload", named: "Memo.txt", parent: nil, catalog: DriveCatalog(), storage: source.disk)
        let code = try LabyrinthFrames.generateCode()
        let exported = try await DriveArchive.exportVerified(.drive(saved.catalog, source.disk), code: code, to: folder)
        try await shelf.recordVerification(for: exported.url, summary: exported.summary)

        let listed = try await shelf.list()
        let entry = try #require(listed.first)
        #expect(listed.count == 1)
        #expect(entry.verification?.itemCount == 1)

        try await shelf.removeVerification(for: exported.url)
        #expect(try await shelf.list().first?.verification == nil)

        try await shelf.recordVerification(for: exported.url, summary: exported.summary)
        let verifiedEntry = try #require(try await shelf.list().first)
        #expect(verifiedEntry.verification != nil)

        try await shelf.trash(verifiedEntry)
        #expect(try await shelf.list().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: exported.url.path))
    }

    @Test func restoreDestinationMapsBrowserSourceAndBlocksLockedOrReadOnlyTargets() {
        #expect(DriveArchiveRestoreDestination.local.browserSource == .global(.localDrive))
        #expect(!DriveArchiveRestoreDestination.local.isCloud)

        let cloud = DriveArchiveRestoreDestination.cloudDrive(accountDID: "did:plc:alice", handle: "alice.bsky.social")
        #expect(cloud.browserSource == .account(did: "did:plc:alice", destination: .drive))
        #expect(cloud.shortName == "My Drive — @alice.bsky.social")
        #expect(cloud.isCloud)

        let teamMeta = TeamDriveMetadata(
            spaceURI: "at:space/did:plc:group/blue.catbird.drive.team/design",
            groupDID: "did:plc:group",
            groupHandle: "design.groups.example",
            groupDisplayName: "Design Group",
            driveName: "Design Team Drive",
            roleGrants: [],
            publicRead: false,
            unlisted: true,
            canWrite: true
        )
        let team = DriveArchiveRestoreDestination.teamDrive(
            accountDID: "did:plc:alice",
            accountHandle: "alice.bsky.social",
            metadata: teamMeta
        )
        #expect(team.browserSource == .account(did: "did:plc:alice", destination: .teamDrives))
        #expect(team.shortName == "Design Team Drive")

        #expect(DriveArchiveRestoreReadiness.ready.isReady)
        #expect(DriveArchiveRestoreReadiness.ready.blockingMessage == nil)
        #expect(!DriveArchiveRestoreReadiness.locked.isReady)
        #expect(DriveArchiveRestoreReadiness.locked.blockingMessage != nil)
        #expect(!DriveArchiveRestoreReadiness.readOnly.isReady)
        #expect(DriveArchiveRestoreReadiness.readOnly.blockingMessage != nil)
    }

    private struct UnverifiedUpload: DriveStorage {
        let disk: DiskDriveStorage
        func load() async throws -> DriveCatalog { try await disk.load() }
        func commit(_ catalog: DriveCatalog, replacing before: DriveCatalog, from source: any DriveReadable,
                    progress: @escaping DriveProgress) async throws -> DriveCatalog {
            try await disk.commit(catalog, replacing: before, from: source, progress: progress)
        }
        func get(_ block: DriveBlock) async throws -> Data { Data("damaged copy".utf8) }
    }
}
