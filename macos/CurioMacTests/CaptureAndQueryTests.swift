import Foundation
import Testing
@testable import Curio

/// The menu-bar clipboard save shares the desk's add gate.
@Suite struct CaptureAndQueryTests {
    @Test func anEmptyOrWhitespaceClipboardSavesNothing() {
        #expect(MacDeskLibrary.clipboardDecision(nil, recent: []) == .empty)
        #expect(MacDeskLibrary.clipboardDecision("", recent: []) == .empty)
        #expect(MacDeskLibrary.clipboardDecision(" \n\t  ", recent: []) == .empty)
    }

    @Test func aClipboardOverTheCapIsRefusedNotTruncated() {
        let cap = MacDeskLibrary.maxNewBookmarkLength
        #expect(MacDeskLibrary.clipboardDecision(String(repeating: "a", count: cap + 1), recent: []) == .tooLong)
        let exact = String(repeating: "a", count: cap)
        #expect(MacDeskLibrary.clipboardDecision(exact, recent: []) == .save(exact))
    }

    @Test func clipboardTextIsTrimmedBeforeItIsSaved() {
        #expect(MacDeskLibrary.clipboardDecision("  https://example.com/a \n", recent: []) == .save("https://example.com/a"))
    }

    @Test func aLinkAlreadySavedIsReportedNotSavedAgain() {
        let saved = Bookmark(id: "s", text: "x", createdAt: 1, userId: "u", url: "https://example.com/a")
        let decision = MacDeskLibrary.clipboardDecision("https://www.example.com/a?utm_source=x", recent: [saved])
        #expect(decision == .alreadySaved(id: "s"))
    }

    @Test func anUnparseableFirstTokenNeverMatchesBookmarksWithoutAURL() {
        let bare = Bookmark(id: "n", text: "note", createdAt: 1, userId: "u")
        #expect(MacDeskLibrary.clipboardDecision("ftp://files.example/a", recent: [bare]) == .save("ftp://files.example/a"))
    }

    /// `ios/CurioTests/Fixtures/captured-urls.txt` is the shared table. Android loads the same file.
    @Test func capturedLinkKeepsPortQueryAndUnicodeHost() throws {
        let file = try #require(capturedURLFixture(), "captured-urls.txt not found walking up from \(#filePath)")
        let text = try String(contentsOf: file, encoding: .utf8)
        var cases = 0
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = String(raw)
            if line.isEmpty { continue }
            let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            try #require(parts.count == 2, "fixture line needs a tab: \(line)")
            let input = String(parts[0])
            let expected = String(parts[1])
            let actual = MacDeskLibrary.firstURL(in: input)
            if input.contains("café") {
                #expect(actual != "https://caf")
            }
            if expected == "-" {
                #expect(actual == nil, "\(input) captured \(actual ?? "nil")")
            } else {
                #expect(actual == expected, "\(input) captured \(actual ?? "nil")")
            }
            cases += 1
        }
        #expect(cases >= 8)
    }

    /// `normalizedURL` already keeps the port. `:8443` and `:9443` must not collapse to one bookmark.
    @Test func differentPortsAreNotTheSameBookmark() {
        let low = DuplicateDetector.normalizedURL("https://example.com:8443/a")
        let high = DuplicateDetector.normalizedURL("https://example.com:9443/a")
        #expect(low != nil)
        #expect(high != nil)
        #expect(low != high)
        #expect(MacDeskLibrary.firstURL(in: "https://example.com:8443/a") != MacDeskLibrary.firstURL(in: "https://example.com:9443/a"))
        let saved = Bookmark(id: "p", text: "x", createdAt: 1, userId: "u", url: "https://example.com:8443/a")
        #expect(MacDeskLibrary.existingBookmark(forText: "https://example.com:9443/a", in: [saved]) == nil)
        #expect(MacDeskLibrary.existingBookmark(forText: "see https://example.com:8443/a", in: [saved])?.id == "p")
    }

}

/// Walks parents of this file so the fixture is found without a machine-specific path.
private func capturedURLFixture() -> URL? {
    var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    for _ in 0..<10 {
        let candidate = dir.appendingPathComponent("ios/CurioTests/Fixtures/captured-urls.txt")
        if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        let parent = dir.deletingLastPathComponent()
        if parent.path == dir.path { break }
        dir = parent
    }
    return nil
}
