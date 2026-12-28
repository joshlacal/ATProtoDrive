import Foundation
import Testing
@testable import ATProtoDrive

@Suite("Reviewed Finder changes")
struct DriveFinderUpdateTests {
    @Test func selectedEditsReuseFoldersKeepHistoryAndNeverRemoveOtherFiles() async throws {
        let a = try DriveTestDirectory(), b = try DriveTestDirectory()
        defer { a.cleanUp(); b.cleanUp() }
        var original = DriveCatalog()
        let destination = try original.createFolder(named: "Library", parent: nil)
        let project = try original.createFolder(named: "Café", parent: destination)
        try original.star([project], value: true)
        let texts = try await DriveFiles.text("old", named: "Notes.txt", parent: project, catalog: original, storage: b.disk)
        let notes = try #require(texts.selection.first)
        let second = try await DriveFiles.text("keep this", named: "Unchanged.txt", parent: project, catalog: texts.catalog, storage: b.disk)
        let third = try await DriveFiles.text("still here", named: "Only in Drive", parent: project, catalog: second.catalog, storage: b.disk)
        let untouched = try #require(third.selection.first)
        let root = a.root.appendingPathComponent("CAFE\u{301}")
        _ = try a.file("CAFE\u{301}/notes.txt", bytes: Data("new".utf8))
        _ = try a.file("CAFE\u{301}/Unchanged.txt", bytes: Data("keep this".utf8))
        _ = try a.file("CAFE\u{301}/Details/Included.txt", bytes: Data("added".utf8))
        _ = try a.file("CAFE\u{301}/Details/Ignored.txt", bytes: Data("unchecked".utf8))
        _ = try a.file("CAFE\u{301}/Omitted/.hidden", bytes: Data("private".utf8))
        try DiskDriveStorage.makePrivateDirectory(root.appendingPathComponent("Empty"))

        let plan = try await DriveFinderUpdate.compare([root], into: destination, catalog: third.catalog)
        #expect(plan.unchanged == 1)
        #expect(plan.skipped == 0)
        #expect(plan.additions.count == 4)
        #expect(plan.selectable.count == 5)
        let row = try #require(plan.rows.first { $0.action == .version })
        #expect(row.previous?.size == 3)
        #expect(!plan.additions.contains(row.id))
        #expect(plan.path(of: row).hasSuffix(" / notes.txt"))
        let include = try #require(plan.rows.first { $0.item.name == "Included.txt" })
        let empty = try #require(plan.rows.first { $0.item.name == "Empty" })
        let ignored = try #require(plan.rows.first { $0.item.name == "Ignored.txt" }?.item.current)
        #expect(try await b.disk.load() == third.catalog)
        #expect(await !b.disk.contains(ignored))

        let result = try await plan.apply([row.id, include.id, empty.id], to: b.disk)
        #expect(result.selection == [project])
        #expect(result.catalog.revision == third.catalog.revision + 1)
        #expect(result.catalog.items[project] == third.catalog.items[project])
        #expect(result.catalog.items[untouched] == third.catalog.items[untouched])
        #expect(result.catalog.items[empty.id]?.parent == project)
        #expect(result.catalog.ancestors(of: include.item).last?.name == "Details")
        #expect(result.catalog.items.values.allSatisfy { !["Omitted", ".hidden", "Ignored.txt"].contains($0.name) })
        #expect(await !b.disk.contains(ignored))
        let note = try #require(result.catalog.items[notes])
        #expect(note.name == "Notes.txt")
        try #require(note.versions.count == 2)
        #expect(try await DriveFiles.read(note.versions[0], from: b.disk, maximum: 10) == Data("old".utf8))
        #expect(try await DriveFiles.read(note.versions[1], from: b.disk, maximum: 10) == Data("new".utf8))
        let repeated = try await DriveFinderUpdate.compare([root], into: destination, catalog: result.catalog)
        #expect(repeated.unchanged == 3)
        #expect(repeated.rows.count == 2)
        #expect(repeated.rows.allSatisfy { $0.action == .add })
    }

    @Test func collisionsAreBlockedAndTrashIsNeverRevived() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        var draft = DriveCatalog()
        let trash = try draft.createFolder(named: "Revived", parent: nil)
        try draft.trash([trash])
        _ = try draft.createFolder(named: "Directory", parent: nil)
        let before = try await DriveFiles.text("keep", named: "Document", parent: nil, catalog: draft, storage: folder.disk)
        let first = try folder.file("Directory", bytes: Data("conflict".utf8))
        _ = try folder.file("Document/Nested/deep.txt", bytes: Data("child".utf8))
        let last = try folder.file("Revived", bytes: Data())
        let update = try await DriveFinderUpdate.compare([first, folder.root.appendingPathComponent("Document"), last],
                                                         into: nil, catalog: before.catalog)
        #expect(update.skipped == 4)
        #expect(update.rows.filter { $0.action == .blocked }.count == 2)
        #expect(update.additions.count == 1)
        let blocked = try #require(update.rows.first { $0.action == .blocked })
        await #expect(throws: DriveError.noSelection) { try await update.apply([blocked.id], to: folder.disk) }
        await #expect(throws: DriveError.noSelection) { try await update.apply([], to: folder.disk) }
        let saved = try await update.apply(update.additions, to: folder.disk)
        #expect(saved.catalog.items[trash] == before.catalog.items[trash])
        #expect(saved.catalog.items.count == before.catalog.items.count + 1)
        #expect(!saved.catalog.items.values.contains { $0.name == "deep.txt" })
    }

    @Test func changingAnEmptyFileOrFolderAfterReviewCannotPublishStaleResults() async throws {
        let a = try DriveTestDirectory(), b = try DriveTestDirectory()
        defer { a.cleanUp(); b.cleanUp() }
        let url = try a.file("Folder/Empty", bytes: Data())
        let directory = url.deletingLastPathComponent()
        let first = try await DriveFinderUpdate.compare([directory], into: nil, catalog: DriveCatalog())
        try Data("changed".utf8).write(to: url)
        await #expect(throws: DriveError.fileChanged) { try await first.apply(first.additions, to: b.disk) }
        let second = try await DriveFinderUpdate.compare([directory], into: nil, catalog: DriveCatalog())
        _ = try a.file("Folder/New", bytes: Data("added".utf8))
        await #expect(throws: DriveError.fileChanged) { try await second.apply(second.additions, to: b.disk) }
        #expect(try await b.disk.load() == DriveCatalog())
    }

    @Test func concurrentSaveRejectsTheReviewBeforeTransferringContent() async throws {
        let a = try DriveTestDirectory(), b = try DriveTestDirectory()
        defer { a.cleanUp(); b.cleanUp() }
        let url = try a.file("Notes", bytes: Data("New content".utf8))
        let update = try await DriveFinderUpdate.compare([url], into: nil, catalog: DriveCatalog())
        let content = try #require(update.rows.first?.item.current)
        let other = try await DriveFiles.text("Other window", named: "Other", parent: nil, catalog: DriveCatalog(), storage: b.disk)
        await #expect(throws: DriveError.conflict) { try await update.apply(update.additions, to: b.disk) }
        #expect(await !b.disk.contains(content))
        #expect(try await b.disk.load() == other.catalog)
    }

    @Test func duplicateInputNamesCannotChooseExistingTargetsArbitrarily() async throws {
        let a = try DriveTestDirectory()
        defer { a.cleanUp() }
        let left = try a.file("A/Report.txt", bytes: Data("first".utf8))
        let right = try a.file("B/REPORT.txt", bytes: Data("second".utf8))
        await #expect(throws: DriveError.duplicateName) {
            try await DriveFinderUpdate.compare([left, right], into: nil, catalog: DriveCatalog())
        }
        let backup = try await DriveFiles.finderSnapshot([left, right])
        #expect(backup.0.items.count == 2)
    }

    @Test func uploadNoticeGatesPlaintextWarningOnEncryptionState() {
        // Local (On My Mac) shows no cloud upload warning.
        #expect(DriveUploadNotice.filePickerMessage(isCloud: false, isEncrypted: false) == nil)
        #expect(DriveUploadNotice.filePickerMessage(isCloud: false, isEncrypted: true) == nil)
        #expect(DriveUploadNotice.finderUpdateNotice(isCloud: false, isEncrypted: false) == nil)
        #expect(DriveUploadNotice.finderUpdateNotice(isCloud: false, isEncrypted: true) == nil)

        // Unencrypted cloud account displays plaintext server-readable warnings.
        let unencryptedPicker = DriveUploadNotice.filePickerMessage(isCloud: true, isEncrypted: false)
        #expect(unencryptedPicker == "The server can read these files. Uploaded folders include hidden files. Use Backups to encrypt a folder before uploading.")
        let unencryptedFinder = DriveUploadNotice.finderUpdateNotice(isCloud: true, isEncrypted: false)
        #expect(unencryptedFinder == DriveUploadNotice(
            message: "Your server can read the files you upload. Check hidden files before continuing.",
            systemImage: "icloud"
        ))

        // Encrypted cloud account never claims the server can read uploaded files.
        let encryptedPicker = DriveUploadNotice.filePickerMessage(isCloud: true, isEncrypted: true)
        #expect(encryptedPicker == "Files are encrypted before upload. Uploaded folders include hidden files.")
        #expect(encryptedPicker?.localizedCaseInsensitiveContains("server can read") == false)
        let encryptedFinder = DriveUploadNotice.finderUpdateNotice(isCloud: true, isEncrypted: true)
        #expect(encryptedFinder == DriveUploadNotice(
            message: "Files are encrypted before upload. Check hidden files before continuing.",
            systemImage: "lock.shield"
        ))
        #expect(encryptedFinder?.message.localizedCaseInsensitiveContains("server can read") == false)
    }
}
