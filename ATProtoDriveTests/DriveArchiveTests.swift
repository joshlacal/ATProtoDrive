import CoreGraphics
import Foundation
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
        try DiskDriveStorage.makePrivateDirectory(folder.appendingPathComponent("Empty folder"))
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

    private final class InMemoryScheduledBackupKeyStore: DriveScheduledBackupKeyStore, @unchecked Sendable {
        private let lock = NSLock()
        private var storedCode: String?

        init(code: String? = nil) {
            self.storedCode = code
        }

        func recoveryCode() throws -> String? {
            lock.withLock { storedCode }
        }

        func setRecoveryCode(_ code: String) throws {
            lock.withLock { storedCode = code }
        }

        func clearRecoveryCode() throws {
            lock.withLock { storedCode = nil }
        }
    }

    @Test func shelfMetadataFreshnessTrashAndScheduledOnlyPruning() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let saved = try await DriveFiles.text("v1", named: "Plan.txt", parent: nil, catalog: DriveCatalog(), storage: dir.disk)
        let v1Catalog = saved.catalog
        let v1Digest = DriveFormat.digest(try v1Catalog.encoded())

        let shelfRoot = dir.root.appendingPathComponent("Shelf", isDirectory: true)
        let shelf = DriveBackupShelf(root: shelfRoot)
        let code = try LabyrinthFrames.generateCode()

        // Manual backup is recorded and makes freshness clean.
        let manualURL = try await DriveArchive.export(.drive(v1Catalog, dir.disk), code: code, to: shelfRoot)
        try await shelf.recordSnapshot(
            for: manualURL,
            sourceLibraryID: DriveScheduledBackupConfig.localLibraryID,
            catalogRevision: v1Catalog.revision,
            catalogDigest: v1Digest,
            origin: .manual,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        let fresh = await shelf.freshness(
            for: DriveScheduledBackupConfig.localLibraryID,
            currentRevision: v1Catalog.revision,
            currentDigest: v1Digest
        )
        #expect(fresh.lastBackupAt != nil)
        #expect(!fresh.hasUnbackedUpChanges)

        // Mutating the catalog marks freshness stale.
        let updated = try await DriveFiles.text("v2", named: "Plan2.txt", parent: nil, catalog: v1Catalog, storage: dir.disk)
        let v2Digest = DriveFormat.digest(try updated.catalog.encoded())
        let stale = await shelf.freshness(
            for: DriveScheduledBackupConfig.localLibraryID,
            currentRevision: updated.catalog.revision,
            currentDigest: v2Digest
        )
        #expect(stale.hasUnbackedUpChanges)

        // Add 3 scheduled snapshots and prune keeping 1: only 2 oldest scheduled snapshots are removed; manual stays intact.
        var scheduledURLs: [URL] = []
        for idx in 1...3 {
            let url = shelfRoot.appendingPathComponent("Scheduled-\(idx).\(DriveArchive.fileExtension)")
            try await DriveScheduledBackupArchiveWriter.writeDriveArchive(
                catalog: updated.catalog,
                storage: dir.disk,
                code: code,
                destination: url
            )
            try await shelf.recordSnapshot(
                for: url,
                sourceLibraryID: DriveScheduledBackupConfig.localLibraryID,
                catalogRevision: updated.catalog.revision,
                catalogDigest: v2Digest,
                origin: .scheduled,
                createdAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(idx * 60))
            )
            scheduledURLs.append(url)
        }

        let pruned = try await shelf.pruneScheduledSnapshots(
            for: DriveScheduledBackupConfig.localLibraryID,
            keeping: 1
        )
        #expect(pruned.count == 2)
        #expect(FileManager.default.fileExists(atPath: manualURL.path))
        #expect(FileManager.default.fileExists(atPath: scheduledURLs[2].path))
        #expect(!FileManager.default.fileExists(atPath: scheduledURLs[0].path))
        #expect(!FileManager.default.fileExists(atPath: scheduledURLs[1].path))

        // Listing exposes origin and ignores .backup-metadata.json.
        let entries = try await shelf.list()
        #expect(entries.count == 2)
        #expect(entries.contains { $0.url == manualURL && $0.origin == .manual })
        #expect(entries.contains { $0.url == scheduledURLs[2] && $0.origin == .scheduled })

        // Deleting an entry moves it to Finder Trash and removes it from shelf listing.
        let toDelete = try #require(entries.first { $0.url == scheduledURLs[2] })
        try await shelf.delete(entry: toDelete)
        #expect(!FileManager.default.fileExists(atPath: scheduledURLs[2].path))
        #expect(try await shelf.list().map(\.url) == [manualURL])
    }

    @Test func scheduledBackupRunnerRespectsOptInCreatesVerifiableArchiveAndSkipsUnchanged() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let stateRoot = dir.root.appendingPathComponent("SyncState", isDirectory: true)
        let locksRoot = dir.root.appendingPathComponent("Locks", isDirectory: true)
        let destinationRoot = dir.root.appendingPathComponent("ScheduledShelf", isDirectory: true)
        let configStore = DriveSharedConfigStore(root: stateRoot)
        let code = try LabyrinthFrames.generateCode()
        let keyStore = InMemoryScheduledBackupKeyStore(code: code)

        _ = try await DriveFiles.text("hello scheduled", named: "Memo.txt", parent: nil, catalog: DriveCatalog(), storage: dir.disk)

        // Default config is disabled and unconfirmed -> runner does nothing.
        let runner = DriveScheduledBackupRunner(
            configStore: configStore,
            keyStore: keyStore,
            libraryRoot: dir.disk.root,
            offlineRoot: dir.root.appendingPathComponent("Offline", isDirectory: true),
            locksRoot: locksRoot
        )
        #expect(await runner.runIfDue(force: true) == nil)

        // Enabled without recoveryCodeConfirmed -> still refuses to run.
        var unconfirmed = DriveScheduledBackupConfig()
        unconfirmed.isEnabled = true
        unconfirmed.recoveryCodeConfirmed = false
        unconfirmed.destinationFolderPath = destinationRoot.path
        try await configStore.saveScheduledBackupConfig(unconfirmed)
        #expect(await runner.runIfDue(force: true) == nil)

        // Opt-in + confirmed -> creates a verified .atdlock snapshot readable by DriveArchive.inspect.
        var enabled = unconfirmed
        enabled.recoveryCodeConfirmed = true
        enabled.retentionLimit = 2
        try await configStore.saveScheduledBackupConfig(enabled)

        let firstRun = try #require(await runner.runIfDue(force: true))
        #expect(firstRun.errorsByLibrary.isEmpty)
        let snapshotURL = try #require(firstRun.createdSnapshots[DriveScheduledBackupConfig.localLibraryID])
        let summary = try await DriveArchive.inspect(snapshotURL, code: code)
        #expect(summary.count == 1)
        #expect(configStore.loadScheduledBackupConfig().lastRunAt != nil)

        // Running again with unchanged catalog skips creating a redundant snapshot.
        let secondRun = try #require(await runner.runIfDue(force: true))
        #expect(secondRun.createdSnapshots.isEmpty)
        #expect(secondRun.skippedUnchangedLibraries.contains(DriveScheduledBackupConfig.localLibraryID))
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
