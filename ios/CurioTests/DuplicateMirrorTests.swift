import Foundation
import Testing
@testable import Curio

/// `mergeDuplicates` / `deduplicateBySource` / `restoreBookmarks` must keep the cloud in step with
/// the local store: the dropped rows are cloud-deleted, the folded keeper is re-pushed, and an
/// undo (`restoreBookmarks`) re-pushes what it brings back. Otherwise the next pull resurrects the
/// deleted duplicates and overwrites the keeper's folded curation.
@Suite("Duplicate merge reaches the cloud", .serialized)
struct DuplicateMirrorTests {

    private func row(_ id: String, createdAt: Int64, notes: String? = nil, favorite: Bool = false) -> Bookmark {
        Bookmark(
            id: id, text: "paper \(id)", createdAt: createdAt, userId: "u",
            sourceType: .ARXIV, sourceId: "2401.00001", sourceTitle: "Attention",
            isFavorite: favorite, notes: notes
        )
    }

    @Test func mergeDuplicatesCloudDeletesDroppedRowsAndMirrorsKeeper() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([row("keep", createdAt: 10), row("d1", createdAt: 20, notes: "n1"), row("d2", createdAt: 30)])

        let merged = await fx.repo.mergeDuplicates(keeperId: "keep", duplicateIds: ["d1", "d2"])
        #expect(merged?.notes == "n1")

        let deleted = await waitUntil { await fx.mirror.deletedIds.sorted() == ["d1", "d2"] }
        #expect(deleted, "dropped duplicates must be cloud-deleted")
        let pushed = await waitUntil { await fx.mirror.pushed.contains { $0.id == "keep" && $0.notes == "n1" } }
        #expect(pushed, "the folded keeper must be re-pushed with its merged curation")
        #expect(await fx.mirror.deletedIds.contains("keep") == false)
    }

    @Test func mergeDuplicatesWithNothingToDropTouchesNoCloud() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([row("keep", createdAt: 10)])
        _ = await fx.repo.mergeDuplicates(keeperId: "keep", duplicateIds: ["keep", "missing"])
        try await Task.sleep(for: .milliseconds(100))
        #expect(await fx.mirror.deletedIds.isEmpty)
        #expect(await fx.mirror.pushed.isEmpty)
    }

    @Test func deduplicateBySourceCloudDeletesTheDroppedRows() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([row("keep", createdAt: 10), row("drop", createdAt: 20, favorite: true)])

        await fx.repo.deduplicateBySource(userId: "u")

        #expect(await waitUntil { await fx.mirror.deletedIds == ["drop"] })
        #expect(await waitUntil { await fx.mirror.pushed.contains { $0.id == "keep" && $0.isFavorite } })
    }

    @Test func restoreBookmarksRePushesTheRestoredRows() async throws {
        let fx = try RepoFixture()
        let restored = [row("keep", createdAt: 10), row("d1", createdAt: 20)]

        await fx.repo.restoreBookmarks(restored, embeddings: [:])

        #expect(await waitUntil { Set(await fx.mirror.pushed.map(\.id)) == ["keep", "d1"] })
    }

    @Test func emptyRestoreTouchesNoCloud() async throws {
        let fx = try RepoFixture()
        await fx.repo.restoreBookmarks([], embeddings: [:])
        try await Task.sleep(for: .milliseconds(50))
        #expect(await fx.mirror.pushed.isEmpty)
    }
}
