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
    /// A host `URLComponents` or `java.net.URI` rejects is `-`. A second `#` is fragment data and is
    /// dropped. A backslash in the path stays in the original token.
    @Test func capturedLinkKeepsPortQueryAndUnicodeHost() throws {
        let file = try #require(capturedURLFixture(), "captured-urls.txt not found walking up from \(#filePath)")
        let text = try String(contentsOf: file, encoding: .utf8)
        var cases = 0
        var failures: [String] = []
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
            if actual?.contains("xn--") == true {
                failures.append("\(input) punycode \(actual ?? "nil")")
            }
            let want: String? = expected == "-" ? nil : expected
            if actual != want {
                failures.append("\(input) expected \(want ?? "nil") actual \(actual ?? "nil")")
            }
            cases += 1
        }
        #expect(cases >= 89)
        #expect(failures.isEmpty, "\(failures.joined(separator: "\n"))")
    }

    /// Newlines, NUL, and a host long enough that `URLComponents` gives up are not fixture rows.
    @Test func capturedLinkAttackWhitespaceNulAndLength() {
        // URLComponents keeps a 2048-character host and drops the link when the host is longer.
        let host2048 = "https://" + String(repeating: "a", count: 2040) + ".example/p"
        let host2049 = "https://" + String(repeating: "b", count: 2041) + ".example/p"
        let label8000 = "https://" + String(repeating: "b", count: 8000) + ".example/z"
        let nulPath = "https://example.com/a\u{0000}b"
        let nulQuery = "https://example.com/a?\u{0000}"
        let nulFragment = "https://example.com/a#\u{0000}"
        let pairs: [(String, String?)] = [
            ("  \nhttps://example.com/a\nmore", "https://example.com/a"),
            ("see\thttps://example.com/z\there", "https://example.com/z"),
            ("https://ok.example/b\r\nhttp://other.example/c", "https://ok.example/b"),
            ("https://example.com/a\u{000B}tail", "https://example.com/a"),
            ("https://example.com/a\u{00A0}tail", "https://example.com/a"),
            (nulPath, nil),
            ("https://ex\u{0000}ample.com/a", nil),
            (nulQuery, nil),
            (nulFragment, nil),
            ("https://" + String(repeating: "a", count: 300) + ".example/p", "https://" + String(repeating: "a", count: 300) + ".example/p"),
            (host2048, host2048),
            (host2049, nil),
            (label8000, nil),
        ]
        var failures: [String] = []
        for (input, want) in pairs {
            let actual = MacDeskLibrary.firstURL(in: input)
            if actual != want {
                let wantText = want.map { $0.count > 80 ? "len \($0.count)" : $0 } ?? "nil"
                let gotText = actual.map { $0.count > 80 ? "len \($0.count) \($0.prefix(24))" : $0 } ?? "nil"
                failures.append("len \(input.count) expected \(wantText) actual \(gotText)")
            }
            if let actual, actual.count < input.count, want == input {
                failures.append("truncated len \(input.count) to \(actual.count)")
            }
            if actual == "https://example.com/a", input.hasPrefix("https://example.com/a\u{0000}") {
                failures.append("cut at NUL")
            }
        }
        #expect(MacDeskLibrary.firstURL(in: label8000) != String(label8000.prefix(64)))
        #expect(failures.isEmpty, "\(failures.joined(separator: "\n"))")
    }

    /// `normalizedURL` already keeps the port. `:8443` and `:9443` must not collapse to one bookmark.
    @Test func differentPortsAreNotTheSameBookmark() {
        let plain = MacDeskLibrary.firstURL(in: "https://example.com/a")
        let standard = MacDeskLibrary.firstURL(in: "https://example.com:443/a")
        let lowLink = MacDeskLibrary.firstURL(in: "https://example.com:8443/a")
        let highLink = MacDeskLibrary.firstURL(in: "https://example.com:9443/a")
        #expect(plain == "https://example.com/a")
        #expect(standard == "https://example.com:443/a")
        #expect(lowLink == "https://example.com:8443/a")
        #expect(highLink == "https://example.com:9443/a")
        #expect(Set([plain, standard, lowLink, highLink]).count == 4)
        let low = DuplicateDetector.normalizedURL("https://example.com:8443/a")
        let high = DuplicateDetector.normalizedURL("https://example.com:9443/a")
        #expect(low != nil)
        #expect(high != nil)
        #expect(low != high)
        #expect(low?.contains(":8443") == true)
        #expect(high?.contains(":9443") == true)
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
