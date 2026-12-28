import Foundation
import Testing
@testable import ATProtoDrive
@testable import DriveCore

struct DriveMergeTests {
    /// Papers/ holds Draft.txt. Old/ holds Kept.txt. Note.txt is at the top.
    private struct Sample {
        var base = DriveCatalog()
        let papers, old, draft, kept, note: UUID

        init() throws {
            papers = try base.createFolder(named: "Papers", parent: nil)
            old = try base.createFolder(named: "Old", parent: nil)
            func file(_ name: String, in parent: UUID?) -> DriveItem {
                DriveItem(parent: parent, name: name, kind: .file, versions: [DriveMergeTests.version(1), DriveMergeTests.version(2)])
            }
            let files = [file("Draft.txt", in: papers), file("Kept.txt", in: old), file("Note.txt", in: nil)]
            for item in files { try base.insert(item) }
            (draft, kept, note) = (files[0].id, files[1].id, files[2].id)
            base = base.atRevision(5)
        }

        func deleting(_ ids: UUID...) throws -> DriveCatalog {
            var copy = base
            try copy.trash(Set(ids))
            try copy.deletePermanently(Set(ids))
            return copy
        }

        func editing(_ id: UUID, _ size: Int64 = 9) throws -> DriveCatalog {
            var copy = base
            try copy.addVersion(DriveMergeTests.version(size), to: id)
            return copy
        }
    }

    private static func version(_ size: Int64) -> DriveVersion {
        DriveVersion(size: size, blocks: [String(repeating: "a", count: 63) + "\(size % 10)"])
    }

    private func merge(_ sample: Sample, _ local: DriveCatalog, _ remote: DriveCatalog, has: (DriveVersion) -> Bool = { _ in true }) throws -> DriveMerge {
        let merged = try DriveMerge(base: sample.base, local: local, remote: remote.atRevision(6), hasContents: has)
        try merged.catalog.validate()
        #expect(merged.catalog.revision == 6)
        return merged
    }

    // MARK: Deleting

    @Test func deletingNeedsTrash() throws {
        let sample = try Sample()
        var catalog = sample.base
        #expect(throws: DriveError.missing) { try catalog.deletePermanently([sample.note]) }
        #expect(throws: DriveError.missing) { try catalog.deletePermanently([UUID()]) }
        #expect(throws: DriveError.noSelection) { try catalog.deletePermanently([]) }
        try catalog.trash([sample.papers])
        let before = catalog
        #expect(throws: DriveError.missing) { try catalog.deletePermanently([sample.papers, sample.note]) }
        #expect(catalog == before)
        try catalog.deletePermanently([sample.papers])
        #expect(Set(catalog.items.keys) == [sample.old, sample.kept, sample.note])
    }

    @Test func theCurrentVersionStays() throws {
        let sample = try Sample()
        var catalog = sample.base
        let versions = try #require(catalog.items[sample.note]?.versions)
        #expect(throws: DriveError.invalidData) { try catalog.removeVersions(Set(versions.map(\.id)), of: sample.note) }
        #expect(throws: DriveError.missing) { try catalog.removeVersions([UUID()], of: sample.note) }
        #expect(catalog == sample.base)
        try catalog.removeVersions([versions[0].id], of: sample.note)
        #expect(catalog.items[sample.note]?.versions == [versions[1]])
        #expect(catalog.removeVersions(before: .distantPast) == 0)
        #expect(catalog.removeVersions(before: .distantFuture) == 2)
        #expect(catalog.items.values.filter { !$0.isFolder }.allSatisfy { $0.versions.count == 1 && $0.current?.size == 2 })
    }

    // MARK: Merging deletions

    @Test func everyRowOfTheDeletionTable() throws {
        let sample = try Sample()
        let deleted = try sample.deleting(sample.note), edited = try sample.editing(sample.note)

        // Unchanged here, deleted there.
        var result = try merge(sample, sample.base, deleted)
        #expect(result.catalog.items == deleted.items && result.dropped.isEmpty)
        // Deleted here, unchanged there.
        result = try merge(sample, deleted, sample.base)
        #expect(result.catalog.items == deleted.items && result.dropped.isEmpty)
        // Deleted on both.
        result = try merge(sample, deleted, deleted)
        #expect(result.catalog.items == deleted.items && result.dropped.isEmpty)
        // Deleted here, edited there.
        result = try merge(sample, deleted, edited)
        #expect(result.catalog.items == edited.items && result.dropped.isEmpty)
        // Edited here with contents, deleted there.
        result = try merge(sample, edited, deleted)
        #expect(result.catalog.items.count == 5 && result.catalog.items[sample.note] == nil && result.dropped.isEmpty)
        // Edited here without contents, deleted there.
        result = try merge(sample, edited, deleted) { _ in false }
        #expect(result.catalog.items == deleted.items)
        #expect(result.dropped.map(\.id) == [sample.note])
        // Added or moved into a folder that was deleted, on either side.
        var added = sample.base
        try added.insert(DriveItem(parent: sample.papers, name: "New.txt", kind: .file, versions: [Self.version(3)]))
        try added.move([sample.note], into: sample.papers)
        let gone = try sample.deleting(sample.papers)
        for result in try [merge(sample, added, gone), merge(sample, gone, added)] {
            #expect(result.catalog.items[sample.papers] == nil && result.catalog.items[sample.draft] == nil)
            #expect(result.catalog.items.values.filter { $0.parent == nil }.map(\.name).sorted() == ["New.txt", "Note.txt", "Old"])
            #expect(result.dropped.isEmpty)
        }
    }

    @Test func aFileEditedHereAndDeletedThereReturns() throws {
        let sample = try Sample()
        var edited = try sample.editing(sample.note)
        try edited.star([sample.note], value: true)
        let old = try #require(edited.items[sample.note]?.versions)
        let result = try merge(sample, edited, sample.deleting(sample.note)) { $0.id != old[0].id }
        let back = try #require(result.catalog.items.values.first { $0.name == "Note.txt" })
        #expect(back.id != sample.note && back.starred)
        #expect(back.versions.map(\.copyOf) == [old[1].id, old[2].id])
        #expect(Set(back.versions.map(\.id)).isDisjoint(with: old.map(\.id)))
        #expect(back.versions.map(\.blocks) == [old[1].blocks, old[2].blocks])
        #expect(back.versions.map(\.date) == [old[1].date, old[2].date])

        // An older version must not come back as the current one.
        let stale = try merge(sample, edited, sample.deleting(sample.note)) { $0.id == old[0].id }
        #expect(stale.dropped.map(\.id) == [sample.note])
        #expect(stale.catalog.items.count == 4)
    }

    @Test func returningARestoreUsesTheAvailableList() throws {
        let sample = try Sample()
        var local = sample.base.unlisted()
        let original = try #require(local.items[sample.note]?.versions.first)
        try local.restoreVersion(original.id, of: sample.note)
        let restored = try #require(local.items[sample.note]?.current)

        for cached in [original.id, restored.id] {
            let result = try merge(sample, local, sample.deleting(sample.note)) { version in
                version.id == cached || version.copyOf == cached
            }
            let returned = try #require(result.catalog.items.values.first { $0.name == "Note.txt" })
            #expect(result.dropped.isEmpty)
            #expect(returned.current?.copyOf == cached)
        }
    }

    @Test func throwingAwayAFileTwiceIsNotAnEdit() throws {
        let sample = try Sample()
        var trashed = sample.base
        try trashed.trash([sample.note])
        let result = try merge(sample, trashed, sample.deleting(sample.note))
        #expect(result.catalog.items[sample.note] == nil && result.catalog.items.count == 4 && result.dropped.isEmpty)
    }

    @Test func aRenamedFolderDeletedThereStaysDeleted() throws {
        let sample = try Sample()
        var local = sample.base
        try local.rename(sample.papers, to: "Essays")
        try local.insert(DriveItem(parent: sample.papers, name: "NOTE.txt", kind: .file, versions: [Self.version(3)]))
        let result = try merge(sample, local, sample.deleting(sample.papers))
        #expect(result.dropped.map(\.name) == ["Essays"])
        #expect(result.catalog.items.values.filter { $0.parent == nil }.map(\.name).sorted() == ["NOTE (2).txt", "Note.txt", "Old"])
    }

    @Test func anEditedFileInsideADeletedFolderSurvives() throws {
        let sample = try Sample()
        let gone = try sample.deleting(sample.papers), edited = try sample.editing(sample.draft)
        for result in try [merge(sample, gone, edited), merge(sample, edited, gone)] {
            let file = try #require(result.catalog.items.values.first { $0.name == "Draft.txt" })
            #expect(file.parent == nil && file.trashedAt == nil && file.current?.size == 9)
            #expect(result.catalog.items[sample.papers] == nil && result.catalog.items.count == 4)
        }
    }

    @Test func aFolderRestoredThereKeepsItsFiles() throws {
        var sample = try Sample()
        try sample.base.trash([sample.papers])
        var local = sample.base, remote = sample.base
        try local.deletePermanently([sample.papers])
        try remote.restore([sample.papers])
        let result = try merge(sample, local, remote)
        #expect(result.catalog.items == remote.items)
    }

    @Test func whatWasInTrashStaysInTrash() throws {
        var sample = try Sample()
        try sample.base.trash([sample.papers])
        var local = sample.base, remote = sample.base
        try local.deletePermanently([sample.papers])
        try remote.updateModified(sample.draft, to: .distantFuture)
        let result = try merge(sample, local, remote)
        let file = try #require(result.catalog.items[sample.draft])
        #expect(file.parent == nil && file.trashedAt != nil)
    }

    @Test func aReturningFileAvoidsATrashedFolder() throws {
        let sample = try Sample()
        var remote = sample.base
        try remote.trash([sample.papers])
        try remote.deletePermanently([sample.draft])
        let result = try merge(sample, sample.editing(sample.draft), remote)
        let file = try #require(result.catalog.items.values.first { $0.name == "Draft.txt" })
        #expect(file.parent == nil && file.trashedAt == nil)
    }

    // MARK: Everything else

    @Test func withoutDeletionsItMatchesTheOldRules() throws {
        let sample = try Sample()
        var renamed = sample.base, other = sample.base, taken = sample.base, trashed = sample.base, inside = sample.base
        try renamed.rename(sample.note, to: "Plan.txt")
        try other.rename(sample.kept, to: "Plan 2.txt")
        _ = try taken.createFolder(named: "PLAN.txt", parent: nil)
        try trashed.trash([sample.papers])
        _ = try inside.createFolder(named: "Inside", parent: sample.papers)
        let all = try [sample.base, renamed, other, taken, trashed, inside, sample.editing(sample.note)]
        var conflicts = 0
        for local in all {
            for remote in all.map({ $0.atRevision(6) }) + [sample.base, renamed, other.atRevision(4)] {
                let old = Result { try DriveCatalog.merge(base: sample.base, local: local, remote: remote) }
                let new = Result { try DriveMerge(base: sample.base, local: local, remote: remote) { _ in true } }
                switch (old, new) {
                case (.success(let old), .success(let new)): #expect(old == new.catalog && new.dropped.isEmpty)
                case (.failure(let old), .failure(let new)):
                    #expect(old as? DriveError == new as? DriveError)
                    conflicts += 1
                default: Issue.record("Only one of them refused")
                }
            }
        }
        #expect(conflicts > 5)
    }

    @Test func aDeletionDoesNotHideAConflict() throws {
        let sample = try Sample()
        var local = try sample.deleting(sample.papers), remote = sample.base
        try local.rename(sample.note, to: "Here.txt")
        try remote.rename(sample.note, to: "There.txt")
        #expect(throws: DriveError.offlineConflict) { try merge(sample, local, remote) }
    }
}
