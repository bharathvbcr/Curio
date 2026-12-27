import Foundation
import SwiftData
import Testing
@testable import Curio

/// Known issue ft-7e89188: a cloud pull never adopts a newer curation edit made on another device.
///
/// `BookmarkRepositoryImpl.mergeCloudPull` keeps the LOCAL `notes`, `spaceId` and `isFavorite`
/// unconditionally (local wins; the flags are not OR-merged), so device A holds its stale note,
/// Space and star even when the cloud
/// document carries a later edit from device B. The design is in
/// `docs/design/sync-last-writer-wins.md`. Mirrors Android's `CloudPullCurationLwwKnownIssueTest`.
///
/// Convention (same as Android): the post-fix expectation is asserted inside `withKnownIssue`, so the
/// suite is green while the bug exists and the test FAILS ("Known issue was not recorded") the moment
/// last-writer-wins lands. When it does, delete the `withKnownIssue` wrapper. Android wraps its
/// assertion in `assertThrows` for the same reason; both flip on fix, neither asserts the bug itself.
///
/// The pull API carries no modification stamp yet (`BookmarkCloudMirror.pullBookmarks` returns bare
/// `Bookmark`s), so "the cloud edit is newer" is modelled by the scenario itself: the fake cloud holds
/// device B's later edit. ft-7e89 must add the stamp to that protocol and update this fake in the
/// same change; that compile break is a second tripwire.
///
/// Three independent known issues so each flips on its own: notes and Space together (as on
/// Android), and the star separately because the design note leaves the flag rule as a decision
/// (both platforms keep the local flag today).
@Suite("Cloud pull curation LWW (known issue ft-7e89)", .serialized)
struct CloudPullCurationLwwKnownIssueTests {

    private let userId = "u1"

    private func deviceALocalRow() -> Bookmark {
        Bookmark(
            id: "lwwc1", text: "body", createdAt: 1, userId: userId,
            isFavorite: true, spaceId: "space_A", notes: "A-old"
        )
    }

    /// What device B pushed after editing: a newer title, a different Space, a cleared star and a new
    /// note (the note is modelled as cloud-carried; the shipped push payload omits it).
    private func deviceBEditedCloudRow() -> Bookmark {
        Bookmark(
            id: "lwwc1", text: "", createdAt: 1, userId: userId, title: "t",
            isFavorite: false, spaceId: "space_B", notes: "B-new"
        )
    }

    private func pull(cloud: Bookmark) async throws -> Bookmark {
        let container = try ModelContainer(
            for: Schema([BookmarkModel.self, SpaceModel.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let bookmarks = BookmarkStore(modelContainer: container)
        // Only the signed-in user's library is pulled.
        let service = "com.curio.lww-known-issue." + UUID().uuidString
        try TokenStore.writeAccount("user_id", userId, service: service)
        let repo = BookmarkRepositoryImpl(
            api: LwwIdleBookmarksAPI(),
            store: bookmarks,
            spaceStore: SpaceStore(modelContainer: container),
            tokenStore: TokenStore(service: service),
            firebaseSyncManager: LwwScriptedCloudMirror(cloud: [cloud]),
            authApi: LwwIdleAuthAPI()
        )
        try await bookmarks.insertBookmarks([deviceALocalRow()])
        try await repo.syncBookmarks(userId: userId, fetchNextPage: false)
        let merged = try #require(await bookmarks.getBookmarkById(id: "lwwc1"))
        // The pull really merged this row (cloud content adopted); otherwise a known issue below
        // could be hiding a sync that never ran.
        #expect(merged.title == "t")
        return merged
    }

    @Test("KNOWN ISSUE ft-7e89: a newer note and Space from another device are not adopted")
    func newerNoteAndSpaceAreNotAdopted() async throws {
        let merged = try await pull(cloud: deviceBEditedCloudRow())
        // Separate blocks: notes may stay local pending a privacy decision, so LWW could land for
        // spaceId alone — each tripwire must fire on its own.
        withKnownIssue("ft-7e89: cloud pull keeps local notes unconditionally") {
            #expect(merged.notes == "B-new", "notes edited later on device B must be adopted")
        }
        withKnownIssue("ft-7e89: cloud pull keeps local spaceId unconditionally") {
            #expect(merged.spaceId == "space_B", "spaceId edited later on device B must be adopted")
        }
    }

    @Test("KNOWN ISSUE ft-7e89: an un-star made later on another device is not adopted")
    func newerUnstarIsNotAdopted() async throws {
        let merged = try await pull(cloud: deviceBEditedCloudRow())
        withKnownIssue("ft-7e89: cloud pull keeps the local isFavorite unconditionally (local wins), so a later cloud un-star never lands") {
            #expect(merged.isFavorite == false, "the un-star made later on device B must be adopted")
        }
    }

    /// Control that must hold before AND after ft-7e89: a cloud document that does not carry curation
    /// (field absent, nothing edited) never erases the local note, Space or star.
    @Test("a cloud row without curation never erases local curation")
    func absentCloudCurationKeepsLocal() async throws {
        let cloud = Bookmark(id: "lwwc1", text: "", createdAt: 1, userId: userId, title: "t")
        let merged = try await pull(cloud: cloud)
        #expect(merged.notes == "A-old")
        #expect(merged.spaceId == "space_A")
        #expect(merged.isFavorite)
    }
}

private actor LwwScriptedCloudMirror: BookmarkCloudMirror {
    private let cloud: [Bookmark]
    init(cloud: [Bookmark]) { self.cloud = cloud }
    func pushBookmark(userId: String, bookmark: Bookmark) async {}
    func pushBookmarks(userId: String, bookmarks: [Bookmark]) async {}
    func pullBookmarks(userId: String) async -> [Bookmark] { cloud }
    func deleteBookmarks(ids: [String]) async {}
}

private struct LwwIdleBookmarksAPI: XBookmarksApi {
    func getBookmarks(
        authHeader: String, userId: String, maxResults: Int, paginationToken: String?
    ) async throws -> BookmarksResponse {
        throw CancellationError()
    }
}

private struct LwwIdleAuthAPI: XAuthApi {
    func exchangeToken(
        grantType: String, clientId: String, redirectUri: String, code: String, codeVerifier: String
    ) async throws -> TokenResponse { throw CancellationError() }

    func refreshToken(
        grantType: String, clientId: String, refreshToken: String
    ) async throws -> TokenResponse { throw CancellationError() }

    func getUserMe(authorization: String) async throws -> UserResponse { throw CancellationError() }
}
