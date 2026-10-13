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
}
