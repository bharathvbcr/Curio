import Foundation
import Testing
@testable import Curio

@Suite("RFC-3339 created_at parsing", .serialized)
struct Rfc3339Tests {

    @Test func parsesTheXTimestampShapeWithFractionalSeconds() {
        #expect(BookmarkRepositoryImpl.parseRfc3339ToEpoch("2021-01-06T18:40:40.000Z") == 1_609_958_440_000)
        #expect(BookmarkRepositoryImpl.parseRfc3339ToEpoch("2021-01-06T18:40:40.123Z") == 1_609_958_440_123)
    }

    @Test func parsesWithoutFractionalSeconds() {
        #expect(BookmarkRepositoryImpl.parseRfc3339ToEpoch("2021-01-06T18:40:40Z") == 1_609_958_440_000)
    }

    @Test func parsesNumericOffsets() {
        #expect(BookmarkRepositoryImpl.parseRfc3339ToEpoch("2021-01-06T19:40:40+01:00") == 1_609_958_440_000)
    }

    @Test func malformedInputIsNilNotZero() {
        for bad in ["", " ", "garbage", "2021-01-06", "2021-13-45T99:99:99Z", "1609958440", "2021-01-06T18:40:40"] {
            #expect(BookmarkRepositoryImpl.parseRfc3339ToEpoch(bad) == nil, "\(bad.debugDescription) must not parse")
        }
    }

    @Test func aMalformedCreatedAtFallsBackToNowEndToEnd() async throws {
        let json = #"{"data":[{"id":"x1","text":"hello","created_at":"not-a-date"},{"id":"x2","text":"ok","created_at":"2021-01-06T18:40:40.000Z"}],"meta":{}}"#
        let page = try JSONDecoder().decode(BookmarksResponse.self, from: Data(json.utf8))
        let fx = try RepoFixture(api: FixedPageAPI(page: page))
        try await fx.tokens.saveTokens(accessToken: "acc", refreshToken: "ref", userId: "u")
        let before = Int64(Date().timeIntervalSince1970 * 1000)

        try await fx.repo.syncBookmarks(userId: "u", fetchNextPage: false)

        let bad = try #require(await fx.store.getBookmarkById(id: "x1"))
        #expect(bad.createdAt >= before, "a malformed timestamp must fall back to now, not 1970")
        #expect(await fx.store.getBookmarkById(id: "x2")?.createdAt == 1_609_958_440_000)
        try await fx.tokens.clear()
    }
}

private struct FixedPageAPI: XBookmarksApi {
    let page: BookmarksResponse
    func getBookmarks(
        authHeader: String, userId: String, maxResults: Int, paginationToken: String?
    ) async throws -> BookmarksResponse { page }
}
