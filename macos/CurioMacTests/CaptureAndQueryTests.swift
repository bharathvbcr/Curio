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
