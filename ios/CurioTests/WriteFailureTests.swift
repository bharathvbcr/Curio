import Foundation
import SwiftData
import Testing
@testable import Curio

private struct DiskFull: Error, Equatable {}

/// A SwiftData `save()` that fails must (a) throw to the caller, (b) leave NO half-applied state in
/// the context (rollback), and (c) stop the repository from mirroring a write that never happened.
/// An in-memory store never fails a save on its own, so the failure is injected through
/// `BookmarkStore.injectSaveFailure`.
@Suite("BookmarkStore write failures", .serialized)
struct StoreWriteFailureTests {

    private func seed(_ id: String) -> Bookmark {
        Bookmark(
            id: id, text: "text \(id)", createdAt: 100, userId: "u", category: "cat",
            sourceType: .ARXIV, sourceId: "src-\(id)", referenceCount: 1, spaceId: "s1", savedAt: 5
        )
    }

    private func makeStore() throws -> BookmarkStore {
        try RepoFixture().store
    }

    /// Every writer, as `(name, action)`. Each must throw and leave the seeded rows untouched.
    private let writers: [(String, @Sendable (BookmarkStore) async throws -> Void)] = [
        ("insertBookmarks", { s in
            try await s.insertBookmarks([
                Bookmark(id: "a", text: "CHANGED", createdAt: 1, userId: "u"),
                Bookmark(id: "new", text: "new", createdAt: 1, userId: "u"),
            ])
        }),
        ("deleteBookmarks", { s in try await s.deleteBookmarks(ids: ["a"]) }),
        ("clearBookmarks", { s in try await s.clearBookmarks(userId: "u") }),
        ("updateAnalysis", { s in
            try await s.updateAnalysis(id: "a", summary: "S", tags: "x", category: "c2", isAnalyzed: true, entities: "{}")
        }),
        ("updateOcr", { s in try await s.updateOcr(id: "a", ocrText: "o", isOcrScheduled: true) }),
        ("updateCategoryForIds", { s in try await s.updateCategoryForIds(ids: ["a"], category: "zz") }),
        ("updateSpaceForIds", { s in try await s.updateSpaceForIds(ids: ["a"], spaceId: "s2") }),
        ("clearSpace", { s in try await s.clearSpace(spaceId: "s1") }),
        ("updateCreatedAt", { s in try await s.updateCreatedAt(id: "a", createdAt: 999) }),
        ("swapCreatedAt", { s in try await s.swapCreatedAt(id1: "a", ts1: 1, id2: "b", ts2: 2) }),
        ("updateSourceInfo", { s in
            try await s.updateSourceInfo(
                id: "a", sourceType: "GITHUB", sourceId: "x", sourceTitle: "t", sourceAuthors: nil,
                sourceAbstract: nil, sourceExtra: nil, referenceCount: 9
            )
        }),
        ("incrementReferenceCount", { s in try await s.incrementReferenceCount(sourceId: "src-a", userId: "u") }),
        ("updateDeepSummary", { s in try await s.updateDeepSummary(id: "a", deepSummary: "d", isDeepAnalyzed: true) }),
        ("updateFavorite", { s in try await s.updateFavorite(ids: ["a"], isFavorite: true) }),
        ("updateSavedForLater", { s in try await s.updateSavedForLater(ids: ["a"], isSavedForLater: true) }),
        ("updateNotes", { s in try await s.updateNotes(id: "a", notes: "note") }),
    ]

    @Test func everyWriterThrowsAndRollsBack() async throws {
        for (name, action) in writers {
            let store = try makeStore()
            try await store.insertBookmarks([seed("a"), seed("b")])
            let before = await store.getBookmarksByUserDirect(userId: "u").sorted { $0.id < $1.id }

            await store.injectSaveFailure(DiskFull())
            await #expect(throws: DiskFull.self, "\(name) must rethrow the save failure") {
                try await action(store)
            }
            await store.injectSaveFailure(nil)

            let after = await store.getBookmarksByUserDirect(userId: "u").sorted { $0.id < $1.id }
            #expect(after == before, "\(name) left a half-applied change after a failed save")
        }
    }

    @Test func failedEmbeddingWritesThrowAndKeepTheStoredVector() async throws {
        let store = try makeStore()
        try await store.insertBookmarks([seed("a")])
        let original = Data([1, 2, 3, 4])
        try await store.updateEmbedding(id: "a", embedding: original)

        await store.injectSaveFailure(DiskFull())
        await #expect(throws: DiskFull.self) { try await store.updateEmbedding(id: "a", embedding: Data([9, 9, 9, 9])) }
        await #expect(throws: DiskFull.self) { try await store.updateEmbeddings(updates: [("a", Data([8, 8, 8, 8]))]) }
        await #expect(throws: DiskFull.self) { try await store.clearAllEmbeddings() }
        await store.injectSaveFailure(nil)

        #expect(await store.embedding(id: "a") == original)
    }

    @Test func aFailedWriteDoesNotLeakIntoTheNextSuccessfulSave() async throws {
        let store = try makeStore()
        try await store.insertBookmarks([seed("a")])

        await store.injectSaveFailure(DiskFull())
        await #expect(throws: DiskFull.self) { try await store.updateFavorite(ids: ["a"], isFavorite: true) }
        await store.injectSaveFailure(nil)

        try await store.updateNotes(id: "a", notes: "later")
        let row = try #require(await store.getBookmarkById(id: "a"))
        #expect(row.notes == "later")
        #expect(row.isFavorite == false, "the rolled-back favourite must not ride along with a later save")
    }

    @Test func noOpWritesDoNotThrowEvenWhenSavesFail() async throws {
        let store = try makeStore()
        try await store.insertBookmarks([seed("a")])
        await store.injectSaveFailure(DiskFull())
        // Nothing to write ⇒ nothing to save ⇒ nothing to fail.
        try await store.updateFavorite(ids: ["a"], isFavorite: false)
        try await store.updateFavorite(ids: [], isFavorite: true)
        try await store.deleteBookmarks(ids: [])
        try await store.updateEmbeddings(updates: [])
        await store.injectSaveFailure(nil)
    }

    @Test func fetchFailureIsDistinguishableFromEmpty() async throws {
        let store = try makeStore()
        try await store.insertBookmarks([seed("a")])
        #expect(try await store.getBookmarksByIds(ids: ["missing"]).isEmpty)
        #expect(try await store.fetchBookmark(id: "missing") == nil)

        await store.injectFetchFailure(DiskFull())
        await #expect(throws: DiskFull.self) { _ = try await store.getBookmarksByIds(ids: ["a"]) }
        await #expect(throws: DiskFull.self) { _ = try await store.fetchBookmark(id: "a") }
        await #expect(throws: DiskFull.self) { try await store.updateNotes(id: "a", notes: "x") }
        await store.injectFetchFailure(nil)
    }
}

/// Repository behaviour when the local write fails: no cloud mirror for a write that did not
/// happen, the error reaches throwing entry points, and a failed merge-read never turns "could not
/// read" into "row is new".
@Suite("Repository write failures", .serialized)
struct RepositoryWriteFailureTests {

    private func row(_ id: String, favorite: Bool = false) -> Bookmark {
        Bookmark(id: id, text: "text \(id)", createdAt: 100, userId: "u", isFavorite: favorite, savedAt: 5)
    }

    private func settle() async { try? await Task.sleep(for: .milliseconds(150)) }

    @Test func failedFavouriteIsNotMirroredAndNotApplied() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([row("a")])
        await fx.store.injectSaveFailure(DiskFull())

        await fx.repo.setFavorite(id: "a", isFavorite: true)
        await settle()

        #expect(await fx.mirror.pushed.isEmpty, "a write that never happened must not be pushed to the cloud")
        await fx.store.injectSaveFailure(nil)
        #expect(await fx.store.getBookmarkById(id: "a")?.isFavorite == false)
    }

    @Test func failedAddBookmarkThrowsAndIsNotMirrored() async throws {
        let fx = try RepoFixture()
        await fx.store.injectSaveFailure(DiskFull())

        await #expect(throws: DiskFull.self) { _ = try await fx.repo.addBookmark(userId: "u", text: "hello https://x.ai") }
        await settle()

        await fx.store.injectSaveFailure(nil)
        #expect(await fx.mirror.pushed.isEmpty)
        #expect(await fx.store.getBookmarksByUserDirect(userId: "u").isEmpty)
    }

    @Test func failedLocalDeleteIsNotCloudDeleted() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([row("a")])
        await fx.store.injectSaveFailure(DiskFull())

        await fx.repo.deleteBookmarks(ids: ["a"])
        await settle()

        await fx.store.injectSaveFailure(nil)
        #expect(await fx.mirror.deletedIds.isEmpty, "the row still exists locally; deleting it remotely would diverge")
        #expect(await fx.store.getBookmarkById(id: "a") != nil)
    }

    @Test func failedMergeDuplicatesReturnsNilAndTouchesNoCloud() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([row("keep"), row("drop", favorite: true)])
        await fx.store.injectSaveFailure(DiskFull())

        let merged = await fx.repo.mergeDuplicates(keeperId: "keep", duplicateIds: ["drop"])
        await settle()

        await fx.store.injectSaveFailure(nil)
        #expect(merged == nil)
        #expect(await fx.mirror.deletedIds.isEmpty)
        #expect(await fx.mirror.pushed.isEmpty)
        #expect(await fx.store.getBookmarkById(id: "drop") != nil)
        #expect(await fx.store.getBookmarkById(id: "keep")?.isFavorite == false)
    }

    @Test func failedRestoreIsNotMirrored() async throws {
        let fx = try RepoFixture()
        await fx.store.injectSaveFailure(DiskFull())
        await fx.repo.restoreBookmarks([row("a")], embeddings: [:])
        await settle()
        await fx.store.injectSaveFailure(nil)
        #expect(await fx.mirror.pushed.isEmpty)
    }

    @Test func cloudPullWhoseMergeReadFailsDoesNotOverwriteLocalRows() async throws {
        let cloudCopy = Bookmark(id: "a", text: "", createdAt: 100, userId: "u", title: "cloud title")
        let fx = try RepoFixture(mirror: SpyCloudMirror(pull: [cloudCopy]))
        try await fx.store.insertBookmarks([
            Bookmark(id: "a", text: "precious", createdAt: 100, userId: "u", isFavorite: true, savedAt: 5)
        ])

        // One-shot: only the merge read fails. A persistent fault would also fail the upsert's own
        // lookup, so the row would survive even if a failed read were mistaken for "no local rows".
        await fx.store.injectFetchFailure(DiskFull(), once: true)
        // The failed read must neither crash the sync nor be treated as "no local rows".
        try? await fx.repo.syncBookmarks(userId: "u", fetchNextPage: false)
        await fx.store.injectFetchFailure(nil)

        let kept = try #require(await fx.store.getBookmarkById(id: "a"))
        #expect(kept.text == "precious")
        #expect(kept.isFavorite)
    }

    @Test func xPageWhoseSaveFailsSurfacesAsASyncError() async throws {
        let json = #"{"data":[{"id":"x1","text":"hello","created_at":"2024-01-01T00:00:00.000Z"}],"meta":{}}"#
        let page = try JSONDecoder().decode(BookmarksResponse.self, from: Data(json.utf8))
        let fx = try RepoFixture(api: OnePageAPI(page: page))
        try await fx.tokens.saveTokens(accessToken: "acc", refreshToken: "ref", userId: "u")
        await fx.store.injectSaveFailure(DiskFull())

        await #expect(throws: DiskFull.self) { try await fx.repo.syncBookmarks(userId: "u", fetchNextPage: false) }

        await fx.store.injectSaveFailure(nil)
        #expect(await fx.store.getBookmarksByUserDirect(userId: "u").isEmpty)
        try await fx.tokens.clear()
    }
}

private struct OnePageAPI: XBookmarksApi {
    let page: BookmarksResponse
    func getBookmarks(
        authHeader: String, userId: String, maxResults: Int, paginationToken: String?
    ) async throws -> BookmarksResponse { page }
}
