import Foundation
import Testing
@testable import Curio

/// `SavedAtAssigner` needs the LIBRARY's oldest / newest stored `savedAt`, not just those of the
/// page's own ids (mostly new), or page 2 and "Load Older" anchor to "now" and land above page 1.
/// Port of Android `BookmarkRepositoryImpl` (`oldestSavedAt` / `newestSavedAt` anchors, `.kt:398`).
@Suite("SavedAt library anchors", .serialized)
struct SavedAtAnchorTests {
    private let uid = "u"

    @Test func pageTwoOfAFullSyncLandsBelowPageOne() async throws {
        let api = ScriptedXPagesAPI(pages: [
            nil: ScriptedXPagesAPI.page(["30", "29"], next: "T2"),
            "T2": ScriptedXPagesAPI.page(["28", "27"]),
        ])
        let fx = try RepoFixture(api: api)
        try await fx.tokens.saveTokens(accessToken: "acc", refreshToken: "ref", userId: "u")

        try await fx.repo.syncBookmarks(userId: "u", fetchNextPage: false)

        // Newest-bookmarked first: every row of page 1 sits above every row of page 2.
        #expect(await fx.store.getBookmarks(userId: uid).map(\.id) == ["30", "29", "28", "27"])
        try await fx.tokens.clear()
    }

    @Test func loadOlderLandsBelowTheWholeLibrary() async throws {
        // 10 single-row pages hit the per-sync page cap, which saves the resume cursor.
        var pages: [String?: BookmarksResponse] = [:]
        for n in 1...10 {
            pages[n == 1 ? nil : "T\(n)"] = ScriptedXPagesAPI.page(["p\(n)"], next: "T\(n + 1)")
        }
        pages["T11"] = ScriptedXPagesAPI.page(["older1", "older2"])
        let fx = try RepoFixture(api: ScriptedXPagesAPI(pages: pages))
        try await fx.tokens.saveTokens(accessToken: "acc", refreshToken: "ref", userId: "u")

        try await fx.repo.syncBookmarks(userId: "u", fetchNextPage: false)
        let first = await fx.store.getBookmarks(userId: uid).map(\.id)
        #expect(first == (1...10).map { "p\($0)" })

        try await fx.repo.syncBookmarks(userId: "u", fetchNextPage: true)

        #expect(await fx.store.getBookmarks(userId: uid).map(\.id) == first + ["older1", "older2"])
        try await fx.tokens.clear()
    }

    @Test func lookupCarriesTheLibraryExtremesUnderKeysNoXIdCanHave() {
        let page = ["a": Bookmark(id: "a", text: "a", createdAt: 1, userId: "u", savedAt: 500)]
        let lookup = BookmarkRepositoryImpl.savedAtLookup(
            existingById: page, extremes: .init(oldest: 100, newest: 900)
        )
        #expect(lookup["a"] == 500)
        #expect(lookup[BookmarkRepositoryImpl.savedAtAnchorOldest] == 100)
        #expect(lookup[BookmarkRepositoryImpl.savedAtAnchorNewest] == 900)

        let empty = BookmarkRepositoryImpl.savedAtLookup(existingById: [:], extremes: .init(oldest: nil, newest: nil))
        #expect(empty.isEmpty, "an unstamped library contributes no anchors")
    }

    @Test func extremesIgnoreUnsetRowsAndOtherUsers() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([
            Bookmark(id: "zero", text: "z", createdAt: 1, userId: "u"),
            Bookmark(id: "lo", text: "l", createdAt: 2, userId: "u", savedAt: 40),
            Bookmark(id: "hi", text: "h", createdAt: 3, userId: "u", savedAt: 90),
            Bookmark(id: "other", text: "o", createdAt: 4, userId: "u2", savedAt: 5),
        ])
        let seen = Seen()
        try await fx.store.mergeUpsert(ids: [], savedAtExtremesFor: "u") { _, extremes in
            seen.set(extremes)
            return []
        }
        #expect(seen.value == BookmarkStore.SavedAtExtremes(oldest: 40, newest: 90))
    }
}

private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: BookmarkStore.SavedAtExtremes?
    var value: BookmarkStore.SavedAtExtremes? { lock.withLock { stored } }
    func set(_ v: BookmarkStore.SavedAtExtremes) { lock.withLock { stored = v } }
}
