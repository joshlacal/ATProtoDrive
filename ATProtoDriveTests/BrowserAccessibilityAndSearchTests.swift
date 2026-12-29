//
//  BrowserAccessibilityAndSearchTests.swift
//  ATProtoDriveTests
//

import Foundation
import Testing
@testable import ATProtoDrive

@Suite("Browser Accessibility and Search Tests")
struct BrowserAccessibilityAndSearchTests {

    @MainActor
    @Test("BrowserSearchFocusTrigger increments request token when action performs")
    func testBrowserSearchFocusTriggerIncrementsRequest() {
        let trigger = BrowserSearchFocusTrigger()
        #expect(trigger.request == 0)

        let action = trigger.action
        action.perform()
        #expect(trigger.request == 1)

        trigger.action.perform()
        #expect(trigger.request == 2)
    }

    @Test("RecordTableView.filterRows matches collection, rkey, and cid case-insensitively")
    func testRecordTableFilterRows() {
        let rows = [
            RecordRow(
                uri: "at:space/did:plc:space1/com.atproto.feed/main/did:plc:alice/app.bsky.feed.post/3l3vbfz",
                collection: "app.bsky.feed.post",
                rkey: "3l3vbfz",
                cid: "bafyreih321aaa",
                json: "{}"
            ),
            RecordRow(
                uri: "at:space/did:plc:space1/com.atproto.feed/main/did:plc:alice/app.bsky.actor.profile/self",
                collection: "app.bsky.actor.profile",
                rkey: "self",
                cid: "bafyreih999zzz",
                json: "{}"
            ),
            RecordRow(
                uri: "at:space/did:plc:space1/com.atproto.feed/main/did:plc:alice/app.bsky.feed.like/3l3vb99",
                collection: "app.bsky.feed.like",
                rkey: "3l3vb99",
                cid: "bafyreih555mmm",
                json: "{}"
            )
        ]

        #expect(RecordTableView.filterRows(rows, query: "").count == 3)
        #expect(RecordTableView.filterRows(rows, query: "   \n  ").count == 3)

        let byCollection = RecordTableView.filterRows(rows, query: "APP.BSKY.ACTOR.PROFILE")
        #expect(byCollection.map(\.rkey) == ["self"])

        let byRkey = RecordTableView.filterRows(rows, query: "3L3VBFZ")
        #expect(byRkey.map(\.collection) == ["app.bsky.feed.post"])

        let byCID = RecordTableView.filterRows(rows, query: "BAFYREIH555")
        #expect(byCID.map(\.rkey) == ["3l3vb99"])

        let noMatch = RecordTableView.filterRows(rows, query: "nonexistent-record-token")
        #expect(noMatch.isEmpty)
    }

    @Test("Icon-only Button and Menu controls declare VoiceOver labels")
    func testIconOnlyControlsHaveAccessibilityLabels() throws {
        let testFileURL = URL(fileURLWithPath: #filePath)
        let repoRootURL = testFileURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourceRootURL = repoRootURL.appendingPathComponent("ATProtoDrive", isDirectory: true)

        guard FileManager.default.fileExists(atPath: sourceRootURL.path) else {
            return
        }

        let enumerator = try #require(
            FileManager.default.enumerator(
                at: sourceRootURL,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            )
        )

        var violations: [String] = []
        for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
            let content = try String(contentsOf: fileURL, encoding: .utf8)
            let relativePath = fileURL.path.replacingOccurrences(of: repoRootURL.path + "/", with: "")
            violations.append(contentsOf: Self.findUnlabeledIconControls(in: content, file: relativePath))
        }

        #expect(
            violations.isEmpty,
            "Found unlabeled icon-only Button/Menu controls:\n\(violations.joined(separator: "\n"))"
        )
    }

    // MARK: - Static Source Audit Helpers

    private static func findUnlabeledIconControls(in source: String, file: String) -> [String] {
        var violations: [String] = []
        let nsSource = source as NSString
        let fullRange = NSRange(location: 0, length: nsSource.length)

        // 1. Check `} label: { ... }` blocks on Button / Menu
        if let labelRegex = try? NSRegularExpression(pattern: #"\}\s*label:\s*\{"#) {
            for match in labelRegex.matches(in: source, range: fullRange) {
                guard let matchRange = Range(match.range, in: source),
                      let openBrace = source[matchRange].lastIndex(of: "{") else {
                    continue
                }
                let closeBrace = matchingBraceIndex(in: source, from: openBrace)
                let body = String(source[openBrace...closeBrace])
                guard body.contains("Image(systemName:"),
                      !containsTextOrLabel(body) else {
                    continue
                }
                let modifiers = trailingModifierBlock(in: source, after: closeBrace)
                if !body.contains(".accessibilityLabel(") && !modifiers.contains(".accessibilityLabel(") {
                    let line = lineNumber(of: openBrace, in: source)
                    violations.append("\(file):\(line): icon-only label block missing .accessibilityLabel")
                }
            }
        }

        // 2. Check single-closure `Button(action: ...) { ... }`
        if let actionButtonRegex = try? NSRegularExpression(pattern: #"\bButton\s*\([^)]*action\s*:[^)]*\)\s*\{"#) {
            for match in actionButtonRegex.matches(in: source, range: fullRange) {
                guard let matchRange = Range(match.range, in: source),
                      let openBrace = source[matchRange].lastIndex(of: "{") else {
                    continue
                }
                let closeBrace = matchingBraceIndex(in: source, from: openBrace)
                let body = String(source[openBrace...closeBrace])
                guard body.contains("Image(systemName:"),
                      !containsTextOrLabel(body) else {
                    continue
                }
                let modifiers = trailingModifierBlock(in: source, after: closeBrace)
                if !body.contains(".accessibilityLabel(") && !modifiers.contains(".accessibilityLabel(") {
                    let line = lineNumber(of: openBrace, in: source)
                    violations.append("\(file):\(line): icon-only Button(action:) missing .accessibilityLabel")
                }
            }
        }

        // 3. Check `Menu("…") { ... }`
        if let ellipsisMenuRegex = try? NSRegularExpression(pattern: #"\bMenu\s*\(\s*"…"\s*\)\s*\{"#) {
            for match in ellipsisMenuRegex.matches(in: source, range: fullRange) {
                guard let matchRange = Range(match.range, in: source),
                      let openBrace = source[matchRange].lastIndex(of: "{") else {
                    continue
                }
                let closeBrace = matchingBraceIndex(in: source, from: openBrace)
                let modifiers = trailingModifierBlock(in: source, after: closeBrace)
                if !modifiers.contains(".accessibilityLabel(") {
                    let line = lineNumber(of: openBrace, in: source)
                    violations.append("\(file):\(line): Menu(\"…\") missing .accessibilityLabel")
                }
            }
        }

        return violations
    }

    private static func containsTextOrLabel(_ text: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: #"\b(Text|Label)\s*\("#) else {
            return false
        }
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.firstMatch(in: text, range: range) != nil
    }

    private static func matchingBraceIndex(in text: String, from openBrace: String.Index) -> String.Index {
        var depth = 0
        var inString = false
        var escaped = false
        var index = openBrace

        while index < text.endIndex {
            let ch = text[index]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                if ch == "\"" {
                    inString = true
                } else if ch == "/" {
                    let next = text.index(after: index)
                    if next < text.endIndex && text[next] == "/" {
                        if let nl = text[next...].firstIndex(of: "\n") {
                            index = nl
                        } else {
                            return text.index(before: text.endIndex)
                        }
                    }
                } else if ch == "{" {
                    depth += 1
                } else if ch == "}" {
                    depth -= 1
                    if depth == 0 {
                        return index
                    }
                }
            }
            index = text.index(after: index)
        }
        return text.index(before: text.endIndex)
    }

    private static func trailingModifierBlock(in text: String, after closeBrace: String.Index) -> String {
        let start = text.index(after: closeBrace)
        guard start < text.endIndex else { return "" }
        let rest = text[start...]
        let lines = rest.split(separator: "\n", omittingEmptySubsequences: false)
        var collected: [Substring] = []

        for line in lines.prefix(24) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("//") {
                continue
            }
            if trimmed.hasPrefix(".") {
                collected.append(line)
            } else if !collected.isEmpty
                && !trimmed.hasPrefix("}")
                && !trimmed.hasPrefix("Button")
                && !trimmed.hasPrefix("Menu")
                && !trimmed.hasPrefix("Text")
                && !trimmed.hasPrefix("HStack")
                && !trimmed.hasPrefix("VStack")
                && !trimmed.hasPrefix("if ")
                && !trimmed.hasPrefix("Spacer") {
                collected.append(line)
            } else if collected.isEmpty && trimmed.hasPrefix(").") {
                collected.append(line)
            } else {
                break
            }
        }
        return collected.joined(separator: "\n")
    }

    private static func lineNumber(of index: String.Index, in text: String) -> Int {
        text[..<index].reduce(1) { $0 + ($1 == "\n" ? 1 : 0) }
    }
}
