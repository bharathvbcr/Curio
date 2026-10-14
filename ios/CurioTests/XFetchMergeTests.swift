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

    @Test func emptyBodyKeepsTheAnalysisAndASpaceDropsIt() {
        expectKept(merge(text: "", storedText: ""), text: "")
        expectCleared(merge(text: " ", storedText: ""), text: " ")
    }

    @Test func caseChangeDropsTheAnalysis() {
        expectCleared(merge(text: "old body", storedText: "Old Body"), text: "old body")
    }

    @Test func leadingWhitespaceNbspAndSpacesOnlyDropTheAnalysis() {
        expectCleared(merge(text: " old body"), text: " old body")
        expectCleared(merge(text: " old body "), text: " old body ")
        let nbsp = "\u{00A0}"
        let padded = nbsp + "old body" + nbsp
        expectCleared(merge(text: padded), text: padded)
        expectCleared(merge(text: "   ", storedText: ""), text: "   ")
        let same = "a" + nbsp + "b"
        expectKept(merge(text: same, storedText: same), text: same)
    }

    @Test func aHundredThousandCharacterBodyDropsOnlyWhenTheLastScalarDiffers() async throws {
        let body = String(repeating: "a", count: 100_000)
        let changed = String(body.dropLast()) + "b"
        #expect(body.count == 100_000)
        #expect(changed.count == 100_000)
        #expect(body != changed)

        expectKept(merge(text: body, storedText: body), text: body)
        expectCleared(merge(text: changed, storedText: body), text: changed)

        let fx = try RepoFixture()
        let sameVector = Data([1, 1])
        let diffVector = Data([2, 2])
        try await fx.store.insertBookmarks([
            Bookmark(id: "same", text: body, createdAt: 1, userId: "u1", summary: "old summary", isAnalyzed: true),
            Bookmark(id: "diff", text: body, createdAt: 1, userId: "u1", summary: "old summary", isAnalyzed: true)
        ])
        try await fx.store.updateEmbedding(id: "same", embedding: sameVector)
        try await fx.store.updateEmbedding(id: "diff", embedding: diffVector)
        _ = try await fx.store.mergeUpsert(
            ids: ["same", "diff"], savedAtExtremesFor: nil, dropEmbeddingOnTextChange: true
        ) { existing, _ in
            ["same", "diff"].map { id in
                let row = existing[id]!
                let text = id == "diff" ? changed : body
                return BookmarkRepositoryImpl.mergeXFetch(
                    fresh: Bookmark(id: id, text: text, createdAt: row.createdAt, userId: row.userId),
                    existing: row
                )
            }
        }
        #expect(await fx.repo.embedding(for: "same") == sameVector)
        #expect(await fx.store.getBookmarkById(id: "same")?.summary == "old summary")
        #expect(await fx.repo.embedding(for: "diff") == nil)
        #expect(await fx.store.getBookmarkById(id: "diff")?.summary == nil)
        #expect(await fx.store.getBookmarkById(id: "diff")?.text == changed)
    }

    @Test func nulInTheMiddleDropsAndAnIdenticalNulKeeps() async throws {
        let withNul = "a\u{0000}b"
        #expect(withNul.unicodeScalars.count == 3)
        expectCleared(merge(text: "ab", storedText: withNul), text: "ab")
        expectKept(merge(text: withNul, storedText: withNul), text: withNul)

        let fx = try RepoFixture()
        let vector = Data([3, 3])
        try await fx.store.insertBookmarks([
            Bookmark(id: "post-1", text: withNul, createdAt: 1, userId: "u1", summary: "old summary", isAnalyzed: true)
        ])
        try await fx.store.updateEmbedding(id: "post-1", embedding: vector)
        _ = try await fx.store.mergeUpsert(
            ids: ["post-1"], savedAtExtremesFor: nil, dropEmbeddingOnTextChange: true
        ) { existing, _ in
            let row = existing["post-1"]!
            return [BookmarkRepositoryImpl.mergeXFetch(
                fresh: Bookmark(id: "post-1", text: "ab", createdAt: row.createdAt, userId: row.userId),
                existing: row
            )]
        }
        #expect(await fx.repo.embedding(for: "post-1") == nil)
        #expect(await fx.store.getBookmarkById(id: "post-1")?.text == "ab")
    }

    @Test func identicalEmojiKeepsAndDroppingASkinToneScalarDoesNot() async throws {
        let toned = "\u{1F44D}\u{1F3FD}"
        let bare = "\u{1F44D}"
        #expect(toned.unicodeScalars.count == 2)
        #expect(bare.unicodeScalars.count == 1)
        expectKept(merge(text: toned, storedText: toned), text: toned)
        expectCleared(merge(text: bare, storedText: toned), text: bare)

        let fx = try RepoFixture()
        let vector = Data([4, 4])
        try await fx.store.insertBookmarks([
            Bookmark(id: "post-1", text: toned, createdAt: 1, userId: "u1", summary: "old summary", isAnalyzed: true)
        ])
        try await fx.store.updateEmbedding(id: "post-1", embedding: vector)
        _ = try await fx.store.mergeUpsert(
            ids: ["post-1"], savedAtExtremesFor: nil, dropEmbeddingOnTextChange: true
        ) { existing, _ in
            let row = existing["post-1"]!
            return [BookmarkRepositoryImpl.mergeXFetch(
                fresh: Bookmark(id: "post-1", text: bare, createdAt: row.createdAt, userId: row.userId),
                existing: row
            )]
        }
        #expect(await fx.repo.embedding(for: "post-1") == nil)
        #expect(await fx.store.getBookmarkById(id: "post-1")?.isAnalyzed == false)
    }

    @Test func caseFoldedCafeDropsTheAnalysis() {
        let lower = "caf\u{00E9}"
        let upper = "CAF\u{00C9}"
        #expect(upper.compare(lower, options: .caseInsensitive) == .orderedSame)
        #expect(upper.unicodeScalars.elementsEqual(lower.unicodeScalars) == false)
        expectCleared(merge(text: upper, storedText: lower), text: upper)
    }

    @Test func explicitFalseFlagKeepsTheEmbeddingWhenTextChanges() async throws {
        let fx = try RepoFixture()
        let vector = Data([7, 7, 7])
        try await fx.store.insertBookmarks([
            Bookmark(id: "post-1", text: "old body", createdAt: 1, userId: "u1", summary: "old summary")
        ])
        try await fx.store.updateEmbedding(id: "post-1", embedding: vector)

        _ = try await fx.store.mergeUpsert(
            ids: ["post-1"], savedAtExtremesFor: nil, dropEmbeddingOnTextChange: false
        ) { _, _ in
            [Bookmark(id: "post-1", text: "new body", createdAt: 1, userId: "u1", summary: "old summary")]
        }

        #expect(await fx.store.getBookmarkById(id: "post-1")?.text == "new body")
        #expect(await fx.repo.embedding(for: "post-1") == vector)
    }

    @Test func trueFlagWithIdenticalScalarsKeepsTheEmbedding() async throws {
        let fx = try RepoFixture()
        let vector = Data([8, 8])
        let text = "old body"
        try await fx.store.insertBookmarks([
            Bookmark(id: "post-1", text: text, createdAt: 1, userId: "u1", summary: "old summary", isAnalyzed: true)
        ])
        try await fx.store.updateEmbedding(id: "post-1", embedding: vector)

        _ = try await fx.store.mergeUpsert(
            ids: ["post-1"], savedAtExtremesFor: nil, dropEmbeddingOnTextChange: true
        ) { existing, _ in
            let row = existing["post-1"]!
            return [BookmarkRepositoryImpl.mergeXFetch(
                fresh: Bookmark(id: "post-1", text: text, createdAt: row.createdAt, userId: row.userId),
                existing: row
            )]
        }

        #expect(await fx.repo.embedding(for: "post-1") == vector)
        #expect(await fx.store.getBookmarkById(id: "post-1")?.summary == "old summary")
        #expect(await fx.store.getBookmarkById(id: "post-1")?.isAnalyzed == true)
    }

    @Test func aNewIdInTheSameMergeStaysUnembeddedAndDoesNotClearTheOthers() async throws {
        let fx = try RepoFixture()
        let changedVector = Data([1, 2, 3, 4])
        let keptVector = Data([9, 9, 9, 9])
        try await fx.store.insertBookmarks([
            stored(),
            Bookmark(id: "post-2", text: "old body", createdAt: 10, userId: "u1", summary: "old summary", isAnalyzed: true)
        ])
        try await fx.store.updateEmbedding(id: "post-1", embedding: changedVector)
        try await fx.store.updateEmbedding(id: "post-2", embedding: keptVector)

        _ = try await fx.store.mergeUpsert(
            ids: ["post-1", "post-2", "post-3"], savedAtExtremesFor: nil, dropEmbeddingOnTextChange: true
        ) { existing, _ in
            let changed = existing["post-1"]!
            let kept = existing["post-2"]!
            return [
                BookmarkRepositoryImpl.mergeXFetch(
                    fresh: Bookmark(id: "post-1", text: "new body", createdAt: changed.createdAt, userId: changed.userId),
                    existing: changed
                ),
                BookmarkRepositoryImpl.mergeXFetch(
                    fresh: Bookmark(id: "post-2", text: kept.text, createdAt: kept.createdAt, userId: kept.userId),
                    existing: kept
                ),
                Bookmark(id: "post-3", text: "brand new", createdAt: 3, userId: "u1")
            ]
        }

        #expect(await fx.repo.embedding(for: "post-1") == nil)
        #expect(await fx.store.getBookmarkById(id: "post-1")?.text == "new body")
        #expect(await fx.repo.embedding(for: "post-2") == keptVector)
        #expect(await fx.store.getBookmarkById(id: "post-2")?.summary == "old summary")
        #expect(await fx.repo.embedding(for: "post-3") == nil)
        let inserted = try #require(await fx.store.getBookmarkById(id: "post-3"))
        #expect(inserted.text == "brand new")
        #expect(inserted.summary == nil)
    }

    /// `merge` is not `throws`, so the page it returns is what can be half-applied. The failure is
    /// the save of that page. The closure itself does not sleep or cancel.
    @Test func aSaveFailureAfterTheMergeClosureDoesNotLeaveAHalfAppliedPage() async throws {
        let fx = try RepoFixture()
        let vector = Data([4, 4, 4, 4])
        try await fx.store.insertBookmarks([stored()])
        try await fx.store.updateEmbedding(id: "post-1", embedding: vector)
        await fx.store.injectSaveFailure(MergePageFailed())

        await #expect(throws: MergePageFailed.self) {
            try await fx.store.mergeUpsert(
                ids: ["post-1", "post-3"], savedAtExtremesFor: nil, dropEmbeddingOnTextChange: true
            ) { existing, _ in
                let row = existing["post-1"]!
                return [
                    BookmarkRepositoryImpl.mergeXFetch(
                        fresh: Bookmark(id: "post-1", text: "new body", createdAt: row.createdAt, userId: row.userId),
                        existing: row
                    ),
                    Bookmark(id: "post-3", text: "brand new", createdAt: 3, userId: "u1")
                ]
            }
        }
        await fx.store.injectSaveFailure(nil)

        let kept = try #require(await fx.store.getBookmarkById(id: "post-1"))
        #expect(kept.text == "old body")
        #expect(kept.summary == "old summary")
        #expect(kept.isAnalyzed)
        #expect(await fx.repo.embedding(for: "post-1") == vector)
        #expect(await fx.store.getBookmarkById(id: "post-3") == nil)
    }
}

private struct MergePageFailed: Error, Equatable {}
