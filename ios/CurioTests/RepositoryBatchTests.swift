import Foundation
import SwiftData
import Testing
@testable import Curio

/// Recording `BookmarkCloudMirror` stub for verifying batched cloud delete behavior without
/// touching Firestore. Shared (internal) with `RepositoryBatchAndNotificationTests` in
/// RepositorySyncTests.swift.
actor RecordingBookmarkCloudMirror: BookmarkCloudMirror {
    private(set) var deleteCalls: [[String]] = []
    private var deleteWaiters: [CheckedContinuation<Void, Never>] = []

    func pushBookmark(userId: String, bookmark: Bookmark) async {}
    func pushBookmarks(userId: String, bookmarks: [Bookmark]) async {}
    func pullBookmarks(userId: String) async -> [Bookmark] { [] }

    func deleteBookmarks(ids: [String]) async {
        deleteCalls.append(ids)
        let waiters = deleteWaiters
        deleteWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    func waitForDeleteCall() async {
        if !deleteCalls.isEmpty { return }
        await withCheckedContinuation { continuation in
            deleteWaiters.append(continuation)
        }
    }
}

/// Unit tests covering batched repository operations:
/// - `BookmarkRepositoryImpl.deleteBookmarks(ids:)` invoking `BookmarkCloudMirror.deleteBookmarks(ids:)`
///   once with all resolved IDs rather than once per ID.
/// - `BookmarkRepositoryImpl.applyRulesToLibrary(userId:)` grouping matched bookmarks by target
///   Smart Space while preserving rule scoring, eligibility, and filed counts.
@Suite("RepositoryBatch")
struct RepositoryBatchTests {

    private let store: BookmarkStore
    private let spaceStore: SpaceStore
    private let cloudMirror: RecordingBookmarkCloudMirror
    private let repo: BookmarkRepositoryImpl

    private let uid = "u1"

    init() throws {
        let schema = Schema([BookmarkModel.self, SpaceModel.self])
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        store = BookmarkStore(modelContainer: container)
        spaceStore = SpaceStore(modelContainer: container)
        cloudMirror = RecordingBookmarkCloudMirror()

        let session = URLSession(configuration: .ephemeral)
        let http = HTTPClient(primarySession: session, metadataSession: session)
        let baseURL = URL(string: "https://mock.test/")!

        repo = BookmarkRepositoryImpl(
            api: XBookmarksApiClient(http: http, baseURL: baseURL),
            store: store,
            spaceStore: spaceStore,
            tokenStore: TokenStore(),
            firebaseSyncManager: cloudMirror,
            authApi: XAuthApiClient(http: http, baseURL: baseURL)
        )
    }

    @Test("deleteBookmarks invokes cloud mirror once with all resolved IDs")
    func deleteBookmarksBatchesCloudDeleteIntoSingleCall() async throws {
        let bookmarks = (0..<1_000).map { i in
            Bookmark(
                id: "del-\(i)",
                text: "bookmark \(i)",
                createdAt: Int64(i),
                userId: uid
            )
        }
        try await store.insertBookmarks(bookmarks)

        let existingIds = bookmarks.map(\.id)
        let requestedIds = existingIds + ["nonexistent-1", "nonexistent-2"]

        await repo.deleteBookmarks(ids: requestedIds)
        await cloudMirror.waitForDeleteCall()
        // Allow any unexpected extra background invocations to surface if a regression occurred.
        try? await Task.sleep(for: .milliseconds(50))
        await repo.close()

        let remaining = await store.getBookmarks(userId: uid)
        #expect(remaining.isEmpty)

        let calls = await cloudMirror.deleteCalls
        #expect(calls.count == 1)
        #expect(Set(calls[0]) == Set(existingIds))
        #expect(calls[0].count == 1_000)
    }

    @Test("applyRulesToLibrary files bookmarks into highest-scoring Smart Spaces and returns exact count")
    func applyRulesToLibraryGroupsByTargetSpaceAndPreservesScoring() async throws {
        // 5 active auto-file Smart Spaces, including an overlapping more-specific rule to verify
        // matchScore precedence, plus 1 inactive/non-autoFile Space that must be ignored.
        let spaces: [Space] = [
            Space(
                id: "space-ml",
                userId: uid,
                name: "ML",
                color: 0xFF1E88E5,
                icon: "cpu",
                createdAt: 1,
                rules: SpaceRules(
                    match: .ANY,
                    autoFile: true,
                    rules: [SpaceRule(field: .KEYWORD, op: .CONTAINS, value: "transformer")]
                )
            ),
            Space(
                id: "space-ml-kernels",
                userId: uid,
                name: "ML Kernels",
                color: 0xFF8E24AA,
                icon: "bolt",
                createdAt: 2,
                rules: SpaceRules(
                    match: .ALL,
                    autoFile: true,
                    rules: [
                        SpaceRule(field: .KEYWORD, op: .CONTAINS, value: "transformer"),
                        SpaceRule(field: .TAG, op: .EQUALS, value: "cuda")
                    ]
                )
            ),
            Space(
                id: "space-swift",
                userId: uid,
                name: "Swift",
                color: 0xFF43A047,
                icon: "swift",
                createdAt: 3,
                rules: SpaceRules(
                    match: .ANY,
                    autoFile: true,
                    rules: [SpaceRule(field: .KEYWORD, op: .CONTAINS, value: "swiftdata")]
                )
            ),
            Space(
                id: "space-rust",
                userId: uid,
                name: "Rust",
                color: 0xFFFF9800,
                icon: "gear",
                createdAt: 4,
                rules: SpaceRules(
                    match: .ANY,
                    autoFile: true,
                    rules: [SpaceRule(field: .KEYWORD, op: .CONTAINS, value: "tokio")]
                )
            ),
            Space(
                id: "space-design",
                userId: uid,
                name: "Design",
                color: 0xFF00BCD4,
                icon: "paintbrush",
                createdAt: 5,
                rules: SpaceRules(
                    match: .ANY,
                    autoFile: true,
                    rules: [SpaceRule(field: .CATEGORY, op: .EQUALS, value: "design")]
                )
            ),
            Space(
                id: "space-manual-only",
                userId: uid,
                name: "Manual Only",
                color: 0xFF607D8B,
                icon: "folder",
                createdAt: 6,
                rules: SpaceRules(
                    match: .ANY,
                    autoFile: false,
                    rules: [SpaceRule(field: .KEYWORD, op: .CONTAINS, value: "unmatched")]
                )
            )
        ]
        for space in spaces {
            await spaceStore.upsertSpace(space)
        }

        // Build 1,000 bookmarks across the 5 Smart Spaces plus manually-filed and unmatched items.
        var bookmarks: [Bookmark] = []
        bookmarks.reserveCapacity(1_000)
        for i in 0..<1_000 {
            switch i % 5 {
            case 0:
                // Matches space-ml (score 1) only.
                bookmarks.append(Bookmark(id: "b-\(i)", text: "transformer attention \(i)", createdAt: Int64(i), userId: uid))
            case 1:
                // Matches both space-ml (score 1) and space-ml-kernels (score 2) -> space-ml-kernels wins.
                bookmarks.append(Bookmark(id: "b-\(i)", text: "transformer kernel \(i)", createdAt: Int64(i), userId: uid, tags: ["cuda"]))
            case 2:
                bookmarks.append(Bookmark(id: "b-\(i)", text: "swiftdata batching \(i)", createdAt: Int64(i), userId: uid))
            case 3:
                bookmarks.append(Bookmark(id: "b-\(i)", text: "tokio async runtime \(i)", createdAt: Int64(i), userId: uid))
            default:
                if i < 950 {
                    bookmarks.append(Bookmark(id: "b-\(i)", text: "layout notes \(i)", createdAt: Int64(i), userId: uid, category: "design"))
                } else if i < 975 {
                    // Already manually filed -> must NOT be overridden.
                    bookmarks.append(Bookmark(id: "b-\(i)", text: "transformer manual \(i)", createdAt: Int64(i), userId: uid, spaceId: "user-manual-space"))
                } else {
                    // Matches only non-autoFile space -> stays unfiled.
                    bookmarks.append(Bookmark(id: "b-\(i)", text: "unmatched note \(i)", createdAt: Int64(i), userId: uid))
                }
            }
        }
        try await store.insertBookmarks(bookmarks)

        let filed = await repo.applyRulesToLibrary(userId: uid)
        await repo.close()

        // 200 each for cases 0, 1, 2, 3 = 800; plus 190 (indices 4, 9, ..., 949) for case 4 design = 990.
        #expect(filed == 990)

        let all = await store.getBookmarks(userId: uid)
        let bySpace = Dictionary(grouping: all, by: { $0.spaceId ?? "" })
        #expect(bySpace["space-ml"]?.count == 200)
        #expect(bySpace["space-ml-kernels"]?.count == 200)
        #expect(bySpace["space-swift"]?.count == 200)
        #expect(bySpace["space-rust"]?.count == 200)
        #expect(bySpace["space-design"]?.count == 190)
        #expect(bySpace["user-manual-space"]?.count == 5)
        #expect(bySpace[""]?.count == 5)
    }
}
