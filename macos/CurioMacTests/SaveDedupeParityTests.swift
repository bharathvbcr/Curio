import Foundation
import Testing
@testable import Curio

/// A link already saved must be recognised the same way whether it arrives through the desk's add
/// field or the menu-bar "Save Clipboard Link". Both go through `MacDeskLibrary.existingBookmark`.
@Suite struct SaveDedupeParityTests {
    private static let saved = Bookmark(
        id: "saved", text: "https://example.com/a", createdAt: 1, userId: "u", url: "https://example.com/a"
    )

    /// (pasted text, is it the saved link?). Expectations follow the canonical check:
    /// first http(s) URL in the text, then `DuplicateDetector.normalizedURL` equality.
    private static let cases: [(String, Bool)] = [
        ("https://example.com/a", true),
        ("  https://example.com/a \n", true),
        ("https://example.com/a/", true),
        ("https://EXAMPLE.com/a", true),
        ("https://www.example.com/a?utm_source=x#frag", true),
        ("worth reading https://example.com/a", true),
        ("https://example.com/a and then some prose", true),
        ("https://example.com/A", false),
        ("https://example.com/b", false),
        // Scheme case is not identity. CapturedLink accepts `HTTPS://` and normalizedURL lowercases it.
        ("HTTPS://example.com/a", true),
        ("no link at all", false),
    ]

    @Test @MainActor func theDeskAndTheMenuBarAgreeOnEveryVariant() async throws {
        for (text, isDuplicate) in Self.cases {
            let repo = UndoSpaceRepository()
            repo.seed(bookmarks: [Self.saved], spaces: [])
            let defaults = UserDefaults(suiteName: "curio.desk.dedupe." + UUID().uuidString)!
            let model = MacDeskModel(repository: repo, hooks: DeskHooks(defaults: defaults))
            model.signedInId = "u"
            model.bookmarks = [Self.saved]

            await model.addBookmark(text)
            let deskSaysDuplicate = repo.currentBookmarks().count == 1

            let menu = MacDeskLibrary.clipboardDecision(text, recent: [Self.saved])
            let menuSaysDuplicate = menu == .alreadySaved(id: "saved")

            #expect(deskSaysDuplicate == isDuplicate, "desk: \(text.debugDescription)")
            #expect(menuSaysDuplicate == isDuplicate, "menu bar: \(text.debugDescription)")
        }
    }

    @Test func aBookmarkWithoutALinkNeverMatches() {
        let note = Bookmark(id: "n", text: "note", createdAt: 1, userId: "u")
        #expect(MacDeskLibrary.existingBookmark(forText: "https://example.com/a", in: [note]) == nil)
        #expect(MacDeskLibrary.existingBookmark(forText: "plain words", in: [note]) == nil)
    }

    @Test func theFirstMatchingBookmarkWins() {
        let first = Bookmark(id: "1", text: "x", createdAt: 1, userId: "u", url: "https://example.com/a")
        let second = Bookmark(id: "2", text: "y", createdAt: 2, userId: "u", url: "https://example.com/a/")
        #expect(MacDeskLibrary.existingBookmark(forText: "https://example.com/a", in: [first, second])?.id == "1")
    }
}
