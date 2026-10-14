import Foundation
import Testing
@testable import Curio

/// X-fetch merge drops analysis only when the fresh post text is not the stored text.
/// Equality is exact: a trailing space and a decomposed e-acute are different bodies.
@Suite("X fetch merge")
struct XFetchMergeTests {

    private func stored(text: String = "old body") -> Bookmark {
        Bookmark(
            id: "post-1", text: text, createdAt: 10, userId: "u1",
            title: "Local title", url: "https://local.example/a",
            summary: "old summary", tags: ["old", "tag"], category: "papers",
            ocrText: "ocr keep", isOcrScheduled: true, isAnalyzed: true,
            sourceType: .ARXIV, sourceId: "2401.00001", sourceTitle: "Attention",
            sourceAuthors: "Vaswani", sourceAbstract: "abstract", sourceExtra: "{}",
            referenceCount: 3, entities: "{\"models\":[\"old\"]}",
            isDeepAnalyzed: true, deepSummary: "deep old",
            isFavorite: true, isSavedForLater: true, spaceId: "space-1",
            notes: "keep me", savedAt: 42
        )
    }

    private func fresh(text: String) -> Bookmark {
        Bookmark(
            id: "post-1", text: text, createdAt: 99, userId: "u1",
            title: "Fresh title", url: "https://fresh.example/b",
            imageUrl: "https://img.example/new", authorName: "New Name", savedAt: 7
        )
    }

    private func merge(text: String, storedText: String = "old body") -> Bookmark {
        BookmarkRepositoryImpl.mergeXFetch(fresh: fresh(text: text), existing: stored(text: storedText))
    }

    private func expectCleared(_ merged: Bookmark, text: String) {
        #expect(merged.text == text)
        #expect(merged.summary == nil)
        #expect(merged.tags.isEmpty)
        #expect(merged.isAnalyzed == false)
        #expect(merged.category == nil)
        #expect(merged.entities == nil)
        #expect(merged.deepSummary == nil)
        #expect(merged.isDeepAnalyzed == false)
        expectKeptCuration(merged)
    }

    private func expectKept(_ merged: Bookmark, text: String) {
        #expect(merged.text == text)
        #expect(merged.summary == "old summary")
        #expect(merged.tags == ["old", "tag"])
        #expect(merged.isAnalyzed)
        #expect(merged.category == "papers")
        #expect(merged.entities == "{\"models\":[\"old\"]}")
        #expect(merged.deepSummary == "deep old")
        #expect(merged.isDeepAnalyzed)
        expectKeptCuration(merged)
    }

    private func expectKeptCuration(_ merged: Bookmark) {
        #expect(merged.notes == "keep me")
        #expect(merged.isFavorite)
        #expect(merged.isSavedForLater)
        #expect(merged.spaceId == "space-1")
        #expect(merged.savedAt == 42)
        #expect(merged.title == "Local title")
        #expect(merged.url == "https://local.example/a")
        #expect(merged.ocrText == "ocr keep")
        #expect(merged.isOcrScheduled)
        #expect(merged.sourceType == .ARXIV)
        #expect(merged.sourceId == "2401.00001")
        #expect(merged.sourceTitle == "Attention")
        #expect(merged.referenceCount == 3)
    }

    @Test func replacedPostBodyDropsTheAnalysis() {
        let merged = merge(text: "new body")
        expectCleared(merged, text: "new body")
        #expect(merged.imageUrl == "https://img.example/new")
        #expect(merged.authorName == "New Name")
    }

    @Test func identicalPostBodyKeepsTheAnalysis() {
        expectKept(merge(text: "old body"), text: "old body")
    }

    @Test func trailingSpaceIsADifferentBody() {
        expectCleared(merge(text: "old body "), text: "old body ")
    }

    @Test func equalCafeKeepsTheAnalysisAndADecomposedEAcuteDoesNot() {
        let cafe = "caf\u{00E9}"
        expectKept(merge(text: cafe, storedText: cafe), text: cafe)
        expectCleared(merge(text: "cafe\u{0301}", storedText: cafe), text: "cafe\u{0301}")
    }

    @Test func xFetchUpsertDropsTheStoredEmbeddingOnlyWhenThePostTextChanges() async throws {
        let fx = try RepoFixture()
        let changedVector = Data([1, 2, 3, 4])
        let keptVector = Data([9, 9, 9, 9])
        let unchanged = Bookmark(
            id: "post-2", text: "old body", createdAt: 10, userId: "u1",
            summary: "old summary", tags: ["old", "tag"], isAnalyzed: true, notes: "keep me"
        )
        try await fx.store.insertBookmarks([stored(), unchanged])
        try await fx.store.updateEmbedding(id: "post-1", embedding: changedVector)
        try await fx.store.updateEmbedding(id: "post-2", embedding: keptVector)

        _ = try await fx.store.mergeUpsert(
            ids: ["post-1", "post-2"], savedAtExtremesFor: nil, dropEmbeddingOnTextChange: true
        ) { existing, _ in
            ["post-1", "post-2"].compactMap { id in
                guard let row = existing[id] else { return nil }
                let freshText = id == "post-1" ? "new body" : row.text
                let fresh = Bookmark(id: id, text: freshText, createdAt: row.createdAt, userId: row.userId)
                return BookmarkRepositoryImpl.mergeXFetch(fresh: fresh, existing: row)
            }
        }

        #expect(await fx.repo.embedding(for: "post-1") == nil)
        let cleared = try #require(await fx.store.getBookmarkById(id: "post-1"))
        #expect(cleared.text == "new body")
        #expect(cleared.summary == nil)
        #expect(cleared.tags.isEmpty)
        #expect(cleared.isAnalyzed == false)
        #expect(cleared.category == nil)
        #expect(cleared.notes == "keep me")
        #expect(cleared.isFavorite)

        #expect(await fx.repo.embedding(for: "post-2") == keptVector)
        #expect(await fx.store.getBookmarkById(id: "post-2")?.summary == "old summary")
    }

    @Test func decomposedCafeDropsTheStoredEmbeddingAndAnIdenticalCafeKeepsIt() async throws {
        let fx = try RepoFixture()
        let cafe = "caf\u{00E9}"
        let decomposed = "cafe\u{0301}"
        let vector = Data([5, 5])
        let keptVector = Data([6, 6])
        try await fx.store.insertBookmarks([
            Bookmark(id: "c1", text: cafe, createdAt: 1, userId: "u1", summary: "old summary", isAnalyzed: true),
            Bookmark(id: "c2", text: cafe, createdAt: 1, userId: "u1", summary: "old summary", isAnalyzed: true)
        ])
        try await fx.store.updateEmbedding(id: "c1", embedding: vector)
        try await fx.store.updateEmbedding(id: "c2", embedding: keptVector)

        _ = try await fx.store.mergeUpsert(
            ids: ["c1", "c2"], savedAtExtremesFor: nil, dropEmbeddingOnTextChange: true
        ) { existing, _ in
            [
                BookmarkRepositoryImpl.mergeXFetch(
                    fresh: Bookmark(id: "c1", text: decomposed, createdAt: 1, userId: "u1"),
                    existing: existing["c1"]!
                ),
                BookmarkRepositoryImpl.mergeXFetch(
                    fresh: Bookmark(id: "c2", text: cafe, createdAt: 1, userId: "u1"),
                    existing: existing["c2"]!
                )
            ]
        }

        #expect(await fx.repo.embedding(for: "c1") == nil)
        #expect(await fx.store.getBookmarkById(id: "c1")?.summary == nil)
        #expect(await fx.repo.embedding(for: "c2") == keptVector)
        #expect(await fx.store.getBookmarkById(id: "c2")?.summary == "old summary")
    }

    @Test func mergeUpsertWithoutTheFlagKeepsTheEmbeddingWhenTextChanges() async throws {
        let fx = try RepoFixture()
        let vector = Data([7, 7, 7])
        try await fx.store.insertBookmarks([
            Bookmark(id: "post-1", text: "old body", createdAt: 1, userId: "u1", summary: "old summary")
        ])
        try await fx.store.updateEmbedding(id: "post-1", embedding: vector)

        _ = try await fx.store.mergeUpsert(ids: ["post-1"]) { _ in
            [Bookmark(id: "post-1", text: "new body", createdAt: 1, userId: "u1", summary: "old summary")]
        }

        #expect(await fx.store.getBookmarkById(id: "post-1")?.text == "new body")
        #expect(await fx.repo.embedding(for: "post-1") == vector)
    }
}
