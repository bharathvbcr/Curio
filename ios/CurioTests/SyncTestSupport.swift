import Foundation
import SwiftData
@testable import Curio

/// Shared fixtures for repository-level sync tests: a recording `BookmarkCloudMirror`, inert X
/// API clients, and an in-memory repository factory. Everything is `internal` and uniquely named so
/// suites in this target can share it without static-state races (the spy is an actor, one per test).

/// Records every cloud operation and serves a canned pull. Optionally parks `pullBookmarks` /
/// `pushBookmarks` on a never-resumed continuation to model Firestore hanging offline.
actor SpyCloudMirror: BookmarkCloudMirror {
    private(set) var pushed: [Bookmark] = []
    private(set) var pushedBatches: [[Bookmark]] = []
    private(set) var deletedIds: [String] = []
    private(set) var pullCount = 0
    private var pullResult: [Bookmark]

    init(pull: [Bookmark] = []) { pullResult = pull }

    func setPull(_ bookmarks: [Bookmark]) { pullResult = bookmarks }

    func pushBookmark(userId: String, bookmark: Bookmark) async { pushed.append(bookmark) }

    func pushBookmarks(userId: String, bookmarks: [Bookmark]) async {
        pushedBatches.append(bookmarks)
        pushed.append(contentsOf: bookmarks)
    }

    func pullBookmarks(userId: String) async -> [Bookmark] {
        pullCount += 1
        return pullResult
    }

    /// While held, `deleteBookmarks` parks (modelling Firestore not answering) until released;
    /// `deletedIds` only records a delete once it has passed the hold.
    private var holdingDeletes = false
    private var parkedDeletes: [CheckedContinuation<Void, Never>] = []
    private(set) var deleteCallCount = 0

    func holdDeletes() { holdingDeletes = true }

    func releaseDeletes() {
        holdingDeletes = false
        let parked = parkedDeletes
        parkedDeletes = []
        for continuation in parked { continuation.resume() }
    }

    func deleteBookmarks(ids: [String]) async {
        deleteCallCount += 1
        if holdingDeletes {
            await withCheckedContinuation { parkedDeletes.append($0) }
        }
        deletedIds.append(contentsOf: ids)
    }
}

struct IdleBookmarksAPI: XBookmarksApi {
    func getBookmarks(
        authHeader: String, userId: String, maxResults: Int, paginationToken: String?
    ) async throws -> BookmarksResponse {
        throw CancellationError()
    }
}

struct IdleAuthAPI: XAuthApi {
    func exchangeToken(
        grantType: String, clientId: String, redirectUri: String, code: String, codeVerifier: String
    ) async throws -> TokenResponse { throw CancellationError() }

    func refreshToken(
        grantType: String, clientId: String, refreshToken: String
    ) async throws -> TokenResponse { throw CancellationError() }

    func getUserMe(authorization: String) async throws -> UserResponse { throw CancellationError() }
}

/// An in-memory repository over the app's exact schema, with an isolated Keychain service.
/// `signedInAs` seeds the signed-in user id (no access token, so the X phase is skipped): a sync or
/// a cloud push for anyone but the signed-in user is dropped by the repository.
struct RepoFixture {
    let store: BookmarkStore
    let spaces: SpaceStore
    let tokens: TokenStore
    let mirror: SpyCloudMirror
    let repo: BookmarkRepositoryImpl

    init(
        mirror: SpyCloudMirror = SpyCloudMirror(),
        api: XBookmarksApi = IdleBookmarksAPI(),
        authApi: XAuthApi = IdleAuthAPI(),
        cloudDeleteTimeoutMs: Int64 = BookmarkRepositoryImpl.defaultCloudDeleteTimeoutMs,
        signedInAs userId: String? = "u"
    ) throws {
        let schema = Schema([BookmarkModel.self, SpaceModel.self])
        let container = try ModelContainer(
            for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        store = BookmarkStore(modelContainer: container)
        spaces = SpaceStore(modelContainer: container)
        let service = "com.curio.sync-fixture." + UUID().uuidString
        if let userId { try TokenStore.writeAccount("user_id", userId, service: service) }
        tokens = TokenStore(service: service)
        self.mirror = mirror
        repo = BookmarkRepositoryImpl(
            api: api, store: store, spaceStore: spaces, tokenStore: tokens,
            firebaseSyncManager: mirror, authApi: authApi, cloudDeleteTimeoutMs: cloudDeleteTimeoutMs
        )
    }
}
