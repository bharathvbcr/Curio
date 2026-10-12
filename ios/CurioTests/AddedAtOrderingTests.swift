import Foundation
import Testing
@testable import Curio

/// An X bookmarks API that serves canned pages keyed by `pagination_token` (`nil` = first page).
struct ScriptedXPagesAPI: XBookmarksApi {
    let pages: [String?: BookmarksResponse]

    func getBookmarks(
        authHeader: String, userId: String, maxResults: Int, paginationToken: String?
    ) async throws -> BookmarksResponse {
        pages[paginationToken] ?? BookmarksResponse(data: [], includes: nil, meta: nil)
    }

    /// One tweet DTO; `createdAt` is RFC 3339.
    static func tweet(_ id: String, createdAt: String = "2026-01-01T00:00:00Z") -> BookmarkDto {
        BookmarkDto(
            id: id, text: "tweet \(id)", createdAt: createdAt, authorId: nil, noteTweet: nil,
            entities: nil, attachments: nil
        )
    }

    static func page(_ ids: [String], next: String? = nil, createdAt: String = "2026-01-01T00:00:00Z") -> BookmarksResponse {
        BookmarksResponse(
            data: ids.map { tweet($0, createdAt: createdAt) },
            includes: nil,
            meta: BookmarksMetaDto(nextToken: next)
        )
    }
}

/// The library is ordered by date-added (`savedAt`, else `createdAt`), and a manual reorder moves
/// `savedAt` — never `createdAt`. Port of Android `BookmarkAddedAtTest` (`ADDED_AT_DESC`,
/// `swapAddedAt`; `BookmarkDao.kt:22,163`).
@Suite("addedAt ordering and reorder", .serialized)
struct AddedAtOrderingTests {
    private let uid = "u"

    private func row(
        _ id: String, createdAt: Int64, savedAt: Int64 = 0, user: String = "u",
        category: String? = nil, text: String? = nil
    ) -> Bookmark {
        Bookmark(
            id: id, text: text ?? "text \(id)", createdAt: createdAt, userId: user,
            category: category, savedAt: savedAt
        )
    }

    @Test func everyListReadOrdersByAddedAtNotCreatedAt() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([
            row("A", createdAt: 500, category: "ai"),
            row("B", createdAt: 100, savedAt: 800, category: "ai"),
            row("C", createdAt: 700, category: "ai"),
            row("D", createdAt: 900, savedAt: 600, category: "ai"),
            row("other-user", createdAt: 1, savedAt: 9_999, user: "u2", category: "ai"),
        ])
        // addedAt: B=800, C=700, D=600, A=500.
        let expected = ["B", "C", "D", "A"]

        #expect(await fx.store.getBookmarks(userId: uid).map(\.id) == expected)
        #expect(await fx.store.getBookmarksByUserDirect(userId: uid).map(\.id) == expected)
        #expect(await fx.store.byCategory(userId: uid, category: "ai").map(\.id) == expected)
        #expect(await fx.store.search(userId: uid, query: "text").map(\.id) == expected)
        #expect(await fx.store.search(userId: uid, query: "").map(\.id) == expected)
        #expect(await fx.store.getAllUnembedded(userId: uid).map(\.id) == expected)
    }

    @Test func allZeroSavedAtOrdersExactlyLikeCreatedAtDid() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks((1...50).map { row("r\($0)", createdAt: Int64($0) * 10) })
        #expect(await fx.store.getBookmarks(userId: uid).map(\.id) == (1...50).reversed().map { "r\($0)" })
    }

    @Test func swapMovesARowUpEvenWhenOneSideHasNoSavedAtAndLeavesCreatedAtAlone() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([
            row("top", createdAt: 10, savedAt: 900),
            row("mid", createdAt: 300),
            row("low", createdAt: 100),
        ])
        let before = Dictionary(uniqueKeysWithValues: await fx.store.getBookmarks(userId: uid).map { ($0.id, $0) })
        #expect(await fx.store.getBookmarks(userId: uid).map(\.id) == ["top", "mid", "low"])

        // Move "low" up above "mid" — the call the view model makes.
        await fx.repo.swapAddedAt(
            id1: "low", ts1: try #require(before["low"]).addedAt,
            id2: "mid", ts2: try #require(before["mid"]).addedAt
        )

        let after = await fx.store.getBookmarks(userId: uid)
        #expect(after.map(\.id) == ["top", "low", "mid"])
        #expect(after.first { $0.id == "mid" }?.createdAt == 300, "post time must not be rewritten by a reorder")
        #expect(after.first { $0.id == "low" }?.createdAt == 100)
        #expect(after.first { $0.id == "mid" }?.savedAt == 100)
        #expect(after.first { $0.id == "low" }?.savedAt == 300)
    }

    @Test func reorderingAMixedListOneStepAtATimeFollowsTheVisibleOrder() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([
            row("a", createdAt: 400), row("b", createdAt: 10, savedAt: 300),
            row("c", createdAt: 200), row("d", createdAt: 5, savedAt: 100),
        ])
        // visible: a(400) b(300) c(200) d(100). Bubble "d" to the top.
        for _ in 0..<3 {
            let list = await fx.store.getBookmarks(userId: uid)
            let i = try #require(list.firstIndex { $0.id == "d" })
            try #require(i > 0)
            await fx.repo.swapAddedAt(id1: "d", ts1: list[i].addedAt, id2: list[i - 1].id, ts2: list[i - 1].addedAt)
        }
        #expect(await fx.store.getBookmarks(userId: uid).map(\.id) == ["d", "a", "b", "c"])
    }

    /// The bug this guards: reorder used to rewrite `createdAt`, and the next X sync re-asserts the
    /// tweet's `createdAt`, silently undoing the user's order.
    @Test func anXSyncCarryingAFreshCreatedAtDoesNotUndoAManualReorder() async throws {
        let api = ScriptedXPagesAPI(pages: [nil: ScriptedXPagesAPI.page(["1", "2", "3"], createdAt: "2026-06-01T00:00:00Z")])
        let fx = try RepoFixture(api: api)
        try await fx.tokens.saveTokens(accessToken: "acc", refreshToken: "ref", userId: "u")
        try await fx.store.insertBookmarks([
            row("1", createdAt: 1_000, savedAt: 3_000),
            row("2", createdAt: 2_000, savedAt: 2_000),
            row("3", createdAt: 3_000, savedAt: 1_000),
        ])
        // User moves "3" to the top.
        await fx.repo.swapAddedAt(id1: "3", ts1: 1_000, id2: "1", ts2: 3_000)
        #expect(await fx.store.getBookmarks(userId: uid).map(\.id) == ["3", "2", "1"])

        try await fx.repo.syncBookmarks(userId: "u", fetchNextPage: false)

        #expect(await fx.store.getBookmarks(userId: uid).map(\.id) == ["3", "2", "1"], "sync must not undo the reorder")
        let created = await fx.store.getBookmarks(userId: uid).map(\.createdAt)
        #expect(created.allSatisfy { $0 > 1_700_000_000_000 }, "sync still refreshes the post time")
        try await fx.tokens.clear()
    }

    @MainActor @Test func rediscoverCandidatesUseAddedAtForAgeAndOrder() {
        let day: Int64 = 24 * 60 * 60 * 1000
        let now: Int64 = 100 * day
        let withUrl = { (id: String, created: Int64, saved: Int64) in
            Bookmark(id: id, text: id, createdAt: created, userId: "u", url: "https://x.test/\(id)", savedAt: saved)
        }
        let picks = BookmarkViewModel.rediscoverCandidates([
            withUrl("oldPostFreshSave", 1 * day, 99 * day),   // old post, saved yesterday: too new
            withUrl("newPostOldSave", 90 * day, 10 * day),    // new post, saved long ago: eligible
            withUrl("plain", 20 * day, 0),                    // addedAt falls back to createdAt
        ], now: now)
        #expect(picks.map(\.id) == ["newPostOldSave", "plain"])
    }
}
