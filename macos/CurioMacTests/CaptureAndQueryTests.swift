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

    /// A non-ASCII host scalar has to be a Unicode letter. Alphabetic scalars that are not
    /// letters (roman numerals, combining marks, U+1F170) are rejected. NUL outside the token,
    /// U+2028, and U+3000 are boundaries; NUL inside the first token is not.
    @Test func capturedLinkAttackShape() {
        let nulBefore = "see \u{0000}https://ok.example/b"
        let nulInside = "https://bad\u{0000}.example/a https://ok.example/b"
        let modifier = "https://a\u{02B0}.example/p"
        let zwj = "https://\u{1F468}\u{200D}\u{1F469}.example/p"
        let roman = "https://\u{2160}.example/p"
        let mark = "https://a\u{0345}.example/p"
        let squared = "https://\u{1F170}.example/p"
        let querySlash = "https://example.com/a?q=1\\2"
        let lineSep = "https://ok.example/a\u{2028}https://other.example/b"
        let head = "\u{1D400}"
        let host2048 = head + String(repeating: "a", count: 2045) + ".x"
        let host2049 = head + String(repeating: "a", count: 2046) + ".x"
        let link2048 = "https://" + host2048 + "/p"
        let link2049 = "https://" + host2049 + "/z"
        let oneMb = String(repeating: "x", count: 1_000_000) + " https://ok.example/end"
        #expect(head.unicodeScalars.count == 1)
        #expect(head.utf16.count == 2)
        #expect(host2048.unicodeScalars.count == 2048)
        #expect(host2048.utf16.count == 2049)
        #expect(host2049.unicodeScalars.count == 2049)
        let pairs: [(String, String, String?)] = [
            ("nul-before", nulBefore, "https://ok.example/b"),
            ("nul-inside-first", nulInside, nil),
            ("ipv4-mapped", "https://[::ffff:127.0.0.1]/a", nil),
            ("empty-zone", "https://[fe80::1%]/a", nil),
            ("triple-colon", "https://[:::1]/a", nil),
            ("second-compression", "https://[1::2::3]/a", nil),
            ("modifier-letter", modifier, modifier),
            ("zwj-emoji", zwj, nil),
            ("roman-numeral", roman, nil),
            ("combining-mark", mark, nil),
            ("squared-letter", squared, nil),
            ("port-leading-zero", "https://example.com:0443/a", "https://example.com:0443/a"),
            ("space-in-host", "https://exam ple.example/a", "https://exam"),
            ("backslash-after-query", querySlash, querySlash),
            ("line-separator", lineSep, "https://ok.example/a"),
            ("ideographic-space", "see\u{3000}https://ok.example/b", "https://ok.example/b"),
            ("percent40-path", "https://cdn.example/files/a%40b.txt", "https://cdn.example/files/a%40b.txt"),
            ("percent40-host", "https://a%40b.example/p", nil),
            ("one-mb", oneMb, "https://ok.example/end"),
            ("host-2048-scalars", link2048, link2048),
            ("host-2049-scalars", link2049, nil),
        ]
        var failures: [String] = []
        for (name, input, want) in pairs {
            let actual = MacDeskLibrary.firstURL(in: input)
            if actual != want {
                failures.append("\(name) expected \(shown(want)) actual \(shown(actual))")
            }
        }
        if MacDeskLibrary.firstURL(in: nulInside) == "https://ok.example/b" {
            failures.append("nul-inside-first used the later link")
        }
        if MacDeskLibrary.firstURL(in: nulBefore) == nil {
            failures.append("nul-before dropped the link")
        }
        #expect(failures.isEmpty, "\(failures.joined(separator: "\n"))")
    }

}

private func shown(_ value: String?) -> String {
    guard let value else { return "nil" }
    if value.unicodeScalars.count > 80 {
        return "len \(value.unicodeScalars.count)"
    }
    let scalars = value.unicodeScalars.map { String(format: "U+%04X", $0.value) }.joined(separator: " ")
    return "\(value) [\(scalars)]"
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

/// Share-sheet intake: http(s) and plain text are queued; other schemes and failed loads are not.
/// These expectations fail if every absoluteString is kept and an empty capture still "succeeds".
@Suite struct ShareIntakeTests {
    @Test func httpsURLIsSavedExactlyWithPortAndQuery() {
        let raw = "https://example.com:8443/a?q=1"
        #expect(ShareIntake.decide([.text("  \(raw)\n")]) == .save(raw))
        let withUserinfo = "https://user:pass@example.com:8443/a?q=1#frag"
        #expect(ShareIntake.decide([.text(withUserinfo)]) == .save(withUserinfo))
    }

    @Test func fileURLIsRefusedIncludingUppercaseScheme() {
        #expect(ShareIntake.decide([.text("file:///tmp/x")]) == .refuse)
        #expect(ShareIntake.decide([.text("file://localhost/tmp/x")]) == .refuse)
        #expect(ShareIntake.decide([.text("FILE:///tmp/x")]) == .refuse)
    }

    @Test func aFailedPieceAloneIsRefused() {
        #expect(ShareIntake.decide([.failed]) == .refuse)
        #expect(ShareIntake.decide([]) == .refuse)
    }

    @Test func failedPiecePlusHTTPSSavesOnlyTheHTTPSString() {
        let https = "https://example.com/a"
        #expect(ShareIntake.decide([.failed, .text(https)]) == .save(https))
        #expect(ShareIntake.decide([.text("file:///tmp/x"), .failed, .text(https)]) == .save(https))
    }

    @Test func plainTextWithNoSchemeIsSaved() {
        let note = "see https://example.com/a"
        #expect(ShareIntake.decide([.text(note)]) == .save(note))
        #expect(ShareIntake.decide([.text("  a note  ")]) == .save("a note"))
        #expect(ShareIntake.decide([.text("//example.com/a")]) == .save("//example.com/a"))
    }

    @Test func javascriptAndDataURLsAreRefused() {
        #expect(ShareIntake.decide([.text("javascript:alert(1)")]) == .refuse)
        #expect(ShareIntake.decide([.text("JavaScript:alert(1)")]) == .refuse)
        #expect(ShareIntake.decide([.text("data:text/plain,hi")]) == .refuse)
        #expect(ShareIntake.decide([.text("DATA:text/plain,hi")]) == .refuse)
        #expect(ShareIntake.decide([.text("ftp://files.example/a")]) == .refuse)
    }

    @Test func httpWithNoHostIsRefused() {
        #expect(ShareIntake.decide([.text("http://")]) == .refuse)
        #expect(ShareIntake.decide([.text("https://")]) == .refuse)
        #expect(ShareIntake.decide([.text("http:///tmp")]) == .refuse)
    }

    @Test func httpURLWithAHostIsSavedUnchanged() {
        let raw = "HTTP://Example.COM/a"
        #expect(ShareIntake.decide([.text(raw)]) == .save(raw))
    }

    @Test func unicodeHostIsKeptExactly() {
        let raw = "https://例え.jp/a"
        #expect(ShareIntake.decide([.text(raw)]) == .save(raw))
    }

    @Test func acceptedFragmentsKeepOrderAndDropDuplicates() {
        let https = "https://example.com:8443/a?q=1#frag"
        #expect(ShareIntake.decide([
            .text("  Title  "),
            .text("file:///tmp/x"),
            .text(https),
            .text(https),
            .text("   "),
        ]) == .save("Title\n\(https)"))
    }

    @Test func nothingSavedErrorNamesTheDomainAndOmitsThePayload() {
        let error = ShareIntake.nothingSavedError()
        #expect(error.domain == "CurioShare")
        #expect(error.code == ShareIntake.nothingSavedCode)
        #expect(error.localizedDescription == "Nothing was saved.")
        #expect(Set(error.userInfo.keys) == [NSLocalizedDescriptionKey])
    }

    /// `URL(string:)` reads the token before ":" as a scheme. `captureSharedText` still accepts
    /// any non-empty trimmed string, so these notes must be queued unchanged.
    @Test func colonPlainTextTheAppAcceptsIsSaved() {
        #expect(ShareIntake.decide([.text("TODO: buy milk")]) == .save("TODO: buy milk"))
        #expect(ShareIntake.decide([.text("  note: remember the port\n")]) == .save("note: remember the port"))
        let https = "https://example.com/a"
        #expect(ShareIntake.decide([.text("TODO: buy milk"), .failed, .text(https)]) == .save("TODO: buy milk\n\(https)"))
    }

    @Test func windowsPathIsSavedAsPlainText() {
        let windows = "C:\\Users\\a"
        #expect(ShareIntake.decide([.text(windows)]) == .save(windows))
    }

    @Test func macAndUncPathsAreSavedAsPlainText() {
        #expect(ShareIntake.decide([.text("/Users/a")]) == .save("/Users/a"))
        let unc = "\\\\server\\share\\a"
        #expect(ShareIntake.decide([.text(unc)]) == .save(unc))
    }

    @Test func oddPathsAreKeptExactlyOrRefused() {
        let userinfo = "https://user:pass@example.com:8443/a?q=1#f"
        #expect(ShareIntake.decide([.text(userinfo)]) == .save(userinfo))
        let ipv6 = "http://[::1]/a"
        #expect(ShareIntake.decide([.text(ipv6)]) == .save(ipv6))
        let encoded = "https://example.com/a%20b"
        #expect(ShareIntake.decide([.text(encoded)]) == .save(encoded))
        #expect(ShareIntake.decide([.text("\n\n")]) == .refuse)
        #expect(ShareIntake.decide([.text(" \n\t ")]) == .refuse)
        #expect(ShareIntake.decide([.text(" http://example.com ")]) == .save("http://example.com"))
        #expect(ShareIntake.decide([.text("http://:80/")]) == .refuse)
    }

    @Test func unicodeHostsAreKeptExactlyNotRewritten() {
        let munchen = "https://münchen.de/a"
        #expect(ShareIntake.decide([.text(munchen)]) == .save(munchen))
        let cyrillic = "https://пример.рф/a"
        #expect(ShareIntake.decide([.text(cyrillic)]) == .save(cyrillic))
    }

    /// ShareIntake does not apply the queue's payload cap. That bound lives on PendingShareQueue.
    @Test func veryLongPlainTextAndHttpsPathAreKeptExactly() {
        let plain = String(repeating: "n", count: 100_000)
        #expect(ShareIntake.decide([.text(plain)]) == .save(plain))
        let prefix = "https://example.com/"
        let url = prefix + String(repeating: "a", count: 100_000 - prefix.count)
        #expect(url.count == 100_000)
        #expect(ShareIntake.decide([.text(url)]) == .save(url))
    }

    @Test func mixedPiecesPreserveOrderAndDropTrimmedDuplicates() {
        let https = "https://example.com/a?q=1"
        #expect(ShareIntake.decide([
            .text("  beta  "),
            .failed,
            .text("file:///tmp/x"),
            .text(https),
            .text("  \(https)\n"),
            .text("alpha"),
            .text("alpha"),
            .text("   "),
            .text("javascript:alert(1)"),
            .text("data:text/plain,hi"),
        ]) == .save("beta\n\(https)\nalpha"))
    }
}
