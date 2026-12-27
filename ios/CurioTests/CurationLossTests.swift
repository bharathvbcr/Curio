import Foundation
import SwiftData
import Testing
@testable import Curio

/// Proves source dedupe currently drops notes and stars. Fails until `deduplicateBySource`
/// folds curation through `mergeDuplicates`.
@Suite("Dedupe keeps curation", .serialized)
struct CurationLossTests {
    @Test func sourceDedupeKeepsNotesAndStarsFromTheDroppedRow() async throws {
        let schema = Schema([BookmarkModel.self, SpaceModel.self])
        let container = try ModelContainer(
            for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let bookmarks = BookmarkStore(modelContainer: container)
        let spaces = SpaceStore(modelContainer: container)
        let repo = BookmarkRepositoryImpl(
            api: CurationLossIdleBookmarksAPI(),
            store: bookmarks,
            spaceStore: spaces,
            tokenStore: TokenStore(service: "com.curio.curation-loss." + UUID().uuidString),
            firebaseSyncManager: NoOpBookmarkCloudMirror(),
            authApi: CurationLossIdleAuthAPI()
        )
        let keeper = Bookmark(
            id: "keep", text: "paper", createdAt: 10, userId: "u",
            sourceType: .ARXIV, sourceId: "2401.00001", sourceTitle: "Attention"
        )
        let duplicate = Bookmark(
            id: "drop", text: "same paper", createdAt: 20, userId: "u",
            sourceType: .ARXIV, sourceId: "2401.00001", sourceTitle: "Attention",
            isFavorite: true, notes: "read the appendix"
        )
        try await bookmarks.insertBookmarks([keeper, duplicate])
        await repo.deduplicateBySource(userId: "u")
        let rows = await bookmarks.getBookmarksByUserDirect(userId: "u")
        #expect(rows.count == 1)
        let kept = try #require(rows.first)
        #expect(kept.isFavorite)
        #expect(kept.notes == "read the appendix")
        #expect(kept.referenceCount == 2)
    }
}

private struct CurationLossIdleBookmarksAPI: XBookmarksApi {
    func getBookmarks(
        authHeader: String, userId: String, maxResults: Int, paginationToken: String?
    ) async throws -> BookmarksResponse {
        throw CancellationError()
    }
}

private struct CurationLossIdleAuthAPI: XAuthApi {
    func exchangeToken(
        grantType: String, clientId: String, redirectUri: String, code: String, codeVerifier: String
    ) async throws -> TokenResponse { throw CancellationError() }

    func refreshToken(
        grantType: String, clientId: String, refreshToken: String
    ) async throws -> TokenResponse { throw CancellationError() }

    func getUserMe(authorization: String) async throws -> UserResponse { throw CancellationError() }
}
