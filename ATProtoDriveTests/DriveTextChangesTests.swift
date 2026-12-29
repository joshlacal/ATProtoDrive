import Foundation
import Testing
@testable import ATProtoDrive
@testable import DriveCore

@Suite("Read-only document comparisons")
struct DriveTextChangesTests {
    @Test func changeNumbersPreserveBothDocuments() throws {
        let before = "One\nTwo\nThree\nFour\n"
        let after = "One\nNew\nThree\nFour\nFive\n"
        let result = try DriveTextChanges(previous: before, current: after)
        #expect(result.rows.map(\.previousLine) == [1, 2, nil, 3, 4, nil])
        #expect(result.rows.map(\.currentLine) == [1, nil, 2, 3, 4, 5])
        #expect(result.changedBlocks == [1, 5])
        #expect(result.insertions == 2)
        #expect(result.removals == 1)
        #expect(!result.whitespaceOnly)
    }

    @Test func supportedHistorySkipsOversizedVersionsAndPreservesOrder() {
        let older = DriveVersion(size: 0, blocks: [])
        let previous = DriveVersion(size: 4, blocks: [])
        let oversized = DriveVersion(size: Int64(DriveTextPreview.maximumBytes + 1), blocks: [])
        let current = DriveVersion(size: 10, blocks: [])
        var item = DriveItem(name: "Notes.txt", kind: .file, versions: [older, previous, oversized, current])
        #expect(DriveTextPreview.comparisonHistory(for: item) == [previous, older])
        item.trashedAt = Date()
        #expect(DriveTextPreview.comparisonHistory(for: item).isEmpty)
        item.trashedAt = nil
        item.versions.append(oversized)
        #expect(DriveTextPreview.comparisonHistory(for: item).isEmpty)
        item.versions = [current]
        #expect(DriveTextPreview.comparisonHistory(for: item).isEmpty)
        item.versions = [older, current]
        item.name = "Notes.png"
        #expect(DriveTextPreview.comparisonHistory(for: item).isEmpty)
    }

    @Test func comparisonsReconstructExactBytes() throws {
        let inputs = ["", "\n", "Hello", "Hello\n", "Hello\r\n", "\n\n", "x\nx\n", "x\nx\nx\n",
                      "e\u{301} 🪶\r\n", "é 🪶\r\n", "x\rx", "\t ", "x\u{2028}x", "x\u{2029}"]
        for before in inputs {
            for after in inputs {
                let result = try DriveTextChanges(previous: before, current: after)
                let original = result.rows.filter { !$0.added }.map { $0.text + $0.ending }.joined()
                let revised = result.rows.filter { !$0.removed }.map { $0.text + $0.ending }.joined()
                #expect(original.utf8.elementsEqual(before.utf8))
                #expect(revised.utf8.elementsEqual(after.utf8))
                #expect(result.changedBlocks.isEmpty == before.utf8.elementsEqual(after.utf8))
            }
        }
    }

    @Test func finalNewlineBesideAnAddedLineExplainsBothRows() throws {
        let before = "Friday\nSandpipers\nGulls"
        let after = "Thursday\nSandpipers\nGulls\nPuffins"
        let result = try DriveTextChanges(previous: before, current: after)
        #expect(!result.whitespaceOnly)
        #expect(!result.hasSpacingEdits)
        #expect(result.rows.filter { $0.text == "Gulls" }.map(\.annotation) == ["No line ending", "Line feed"])
        #expect(result.rows.filter { $0.text != "Gulls" }.allSatisfy { $0.annotation == nil })
    }

    @Test func windowsLineEndingsAndEquivalentTextHaveDistinctHints() throws {
        let result = try DriveTextChanges(previous: "Café\r\n", current: "Cafe\u{301}\n")
        #expect(result.rows.map(\.annotation) == ["Carriage return and line feed · U+00E9", "Line feed · U+0065"])
        #expect(!result.hasSpacingEdits)
    }

    @Test func mixedSpacingAndContentEditsDefaultToShowingSpaces() throws {
        let result = try DriveTextChanges(previous: "First\n\tline \n", current: "Second\n  line\n")
        #expect(!result.whitespaceOnly)
        #expect(result.hasSpacingEdits)
        #expect(result.rows.allSatisfy { $0.annotation == nil })
    }

    @Test func spacingDoesNotConcealAlternateUnicodeSpellings() throws {
        let result = try DriveTextChanges(previous: "Café \n", current: "\tCafe\u{301}\n")
        #expect(result.hasSpacingEdits)
        #expect(result.rows.map(\.annotation) == ["U+00E9", "U+0065"])
    }

    @Test func spacingIsVisibleInsideWordsAndAroundNonbreakingSpaces() throws {
        let result = try DriveTextChanges(previous: "Blue\u{A0}jay\nA\u{2009}B\nOther",
                                          current: "Blue jay\nAB\nNew")
        #expect(!result.whitespaceOnly)
        #expect(result.hasSpacingEdits)
        #expect(result.rows.filter(\.removed).map { $0.display(showWhitespace: true) } ==
            ["Blue⍽jay↵", "A⟨U+2009⟩B↵", "Other"])
        #expect(result.rows.filter(\.added).map { $0.display(showWhitespace: true) } ==
            ["Blue·jay↵", "AB↵", "New"])
        #expect(result.rows.allSatisfy { $0.annotation == nil })
    }

    @Test func uncommonEndingsAreDifferentFromNoEnding() throws {
        let result = try DriveTextChanges(previous: "a\u{0B}b\u{0C}c\u{85}", current: "a\nb\nc")
        #expect(result.rows.filter(\.removed).map(\.annotation) == ["Vertical tab", "Form feed", "Next line"])
        #expect(result.rows.filter(\.removed).map { $0.display(showWhitespace: true) } == ["a␋", "b␌", "c⟨NEL⟩"])
        #expect(result.rows.last?.annotation == "No line ending")
    }

    @Test func repeatedWordsFromDifferentEditsAreNeverPaired() throws {
        let result = try DriveTextChanges(previous: "Gulls\nOne\nTwo\n", current: "One\nTwo\nGulls")
        #expect(result.changedBlocks.count == 2)
        #expect(result.rows.allSatisfy { $0.annotation == nil })
    }

    @Test func whitespaceAndLineEndingsAreVisible() throws {
        let result = try DriveTextChanges(previous: "text \t\r\n", current: "text\n")
        #expect(result.whitespaceOnly)
        #expect(result.rows.map { $0.display(showWhitespace: true) } == ["text·→␍↵", "text↵"])
        #expect(result.rows.map { $0.display(showWhitespace: false) } == ["text \t", "text"])
    }

    @Test func boundedWithoutTruncatingLongDocuments() throws {
        let exact = String(repeating: "a\n", count: 1024)
        let changes = try DriveTextChanges(previous: "", current: exact)
        #expect(changes.insertions == 1024)
        #expect(throws: DriveTextChanges.Failure.tooComplex) {
            try DriveTextChanges(previous: "", current: exact + "end")
        }
        #expect(throws: DriveTextChanges.Failure.tooComplex) {
            try DriveTextChanges(previous: String(repeating: "a", count: 2049), current: "")
        }
        #expect(throws: DriveTextChanges.Failure.tooComplex) {
            try DriveTextChanges(previous: String(repeating: String(repeating: "a", count: 1024) + "\n", count: 65), current: "")
        }
    }

    @Test func localComparisonReadsPastTheExcerptAndRejectsUnreadableVersions() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let disk = folder.disk
        let common = String(repeating: "North Atlantic\n", count: 60)
        let oldData = Data((common + "Old text").utf8)
        let newData = Data((common + "New text").utf8)
        let old = DriveVersion(size: Int64(oldData.count), blocks: [try await disk.store(oldData)])
        let new = DriveVersion(size: Int64(newData.count), blocks: [try await disk.store(newData)])
        let result = try await DriveTextChanges.load(disk: disk, previous: old, current: new)
        #expect(result.rows.filter(\.changed).map(\.text) == ["Old text", "New text"])
        let prior = await disk.inspectorPreview(old)
        let current = await disk.inspectorPreview(new)
        #expect(prior == current)
        let binary = Data([0, 1])
        let invalid = DriveVersion(size: 2, blocks: [try await disk.store(binary)])
        let missing = DriveVersion(size: 1, blocks: [DriveFormat.digest(Data([6]))])
        for version in [invalid, missing] {
            await #expect(throws: DriveTextChanges.Failure.unavailable) {
                try await DriveTextChanges.load(disk: disk, previous: version, current: new)
            }
            await #expect(throws: DriveTextChanges.Failure.unavailable) {
                try await DriveTextChanges.load(disk: disk, previous: old, current: version)
            }
        }
        let stillNew = await disk.inspectorDocument(new)
        #expect(stillNew == common + "New text")
    }

    @Test func sideBySideDiffPairsChangedBlocksAndFormatsByteDeltas() throws {
        let diff = try DriveSideBySideDiff(left: "Alpha\nOld line\nGamma\n", right: "Alpha\nNew line\nExtra\nGamma\n")
        #expect(diff.removals == 1)
        #expect(diff.insertions == 2)
        #expect(diff.rows.count == 4)
        #expect(diff.rows[0].leftText == "Alpha" && diff.rows[0].rightText == "Alpha" && !diff.rows[0].changed)
        #expect(diff.rows[1].leftText == "Old line" && diff.rows[1].leftRemoved)
        #expect(diff.rows[1].rightText == "New line" && diff.rows[1].rightAdded)
        #expect(diff.rows[2].leftText == nil && diff.rows[2].rightText == "Extra" && diff.rows[2].rightAdded)
        #expect(diff.rows[3].leftText == "Gamma" && diff.rows[3].rightText == "Gamma")

        #expect(DriveByteDelta.format(0) == "0 B")
        #expect(DriveByteDelta.format(88) == "+88 B")
        #expect(DriveByteDelta.format(-320) == "−320 B")
        #expect(DriveByteDelta.format(1_400).hasPrefix("+"))
        #expect(DriveByteDelta.format(-2_500).hasPrefix("−"))
    }

    @Test func sideBySideDiffPrecomputesChangedRowsEquivalentToFilter() throws {
        let pairs: [(String, String)] = [
            ("", ""),
            ("Same\nLines\n", "Same\nLines\n"),
            ("Only left\nSecond\n", ""),
            ("", "Only right\nSecond\n"),
            ("Alpha\nOld line\nGamma\nDelta\n", "Alpha\nNew line\nExtra\nGamma\nDelta\n"),
            ("A\nB\nC\nD\n", "A\nX\nC\nY\nZ\n")
        ]
        for (left, right) in pairs {
            let diff = try DriveSideBySideDiff(left: left, right: right)
            #expect(diff.changedRows == diff.rows.filter(\.changed))
            #expect(diff.changedRows.allSatisfy { $0.changed })
        }

        let identical = try DriveSideBySideDiff(left: "Hello\nWorld\n", right: "Hello\nWorld\n")
        #expect(identical.changedRows.isEmpty)
        #expect(identical.rows.count == 2)
    }

    @Test func scrubberLabelThinningAlwaysIncludesSelectedAndPreventsOverlap() {
        #expect(DriveComparisonHelpers.visibleScrubberLabelIndices(count: 0, selectedIndex: 0, usableWidth: 500, minimumSpacing: 100).isEmpty)
        #expect(DriveComparisonHelpers.visibleScrubberLabelIndices(count: 1, selectedIndex: 0, usableWidth: 500, minimumSpacing: 100) == [0])
        #expect(DriveComparisonHelpers.visibleScrubberLabelIndices(count: 4, selectedIndex: 2, usableWidth: 600, minimumSpacing: 100) == [0, 1, 2, 3])

        let dense = DriveComparisonHelpers.visibleScrubberLabelIndices(
            count: 20,
            selectedIndex: 7,
            usableWidth: 600,
            minimumSpacing: 120
        )
        #expect(dense.contains(7))
        let sorted = dense.sorted()
        let step = 600.0 / 19.0
        for pair in zip(sorted, sorted.dropFirst()) {
            #expect(Double(pair.1 - pair.0) * step >= 119.9)
        }
    }

    @Test func hunkSteppingWrapsCleanlyInBothDirections() {
        #expect(DriveComparisonHelpers.stepHunk(from: nil, count: 0, backwards: false) == nil)
        #expect(DriveComparisonHelpers.stepHunk(from: nil, count: 3, backwards: false) == 0)
        #expect(DriveComparisonHelpers.stepHunk(from: 0, count: 3, backwards: false) == 1)
        #expect(DriveComparisonHelpers.stepHunk(from: 2, count: 3, backwards: false) == 0)
        #expect(DriveComparisonHelpers.stepHunk(from: nil, count: 3, backwards: true) == 2)
        #expect(DriveComparisonHelpers.stepHunk(from: 0, count: 3, backwards: true) == 2)
        #expect(DriveComparisonHelpers.stepHunk(from: 2, count: 3, backwards: true) == 1)
    }
}
