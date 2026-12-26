import Foundation
import Testing
@testable import Curio

/// Source dedupe groups by `DuplicateDetector.sourceKey`, skips rows with no source, picks a
/// deterministic keeper and folds in ONE store turn. Port of Android `planSourceFold` /
/// `planPairFold` + `BookmarkDao.foldBySource` / `foldByIds` (`BookmarkRepositoryImpl.kt:652-700`).
@Suite("Dedupe correctness", .serialized)
struct DedupeCorrectnessTests {
    private func row(
        _ id: String, createdAt: Int64 = 10, user: String = "u", type: SourceType? = .ARXIV,
        sourceId: String? = "2401.00001", url: String? = nil, notes: String? = nil,
        favorite: Bool = false
    ) -> Bookmark {
        Bookmark(
            id: id, text: "text \(id)", createdAt: createdAt, userId: user, url: url,
            sourceType: type, sourceId: sourceId, isFavorite: favorite, notes: notes
        )
    }

    private func ids(_ fx: RepoFixture, user: String = "u") async -> [String] {
        await fx.store.getBookmarksByUserDirect(userId: user).map(\.id).sorted()
    }

    @Test func rowsWithABlankSourceIdAreNotDuplicatesOfEachOther() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([
            row("empty", sourceId: ""), row("empty2", sourceId: ""), row("spaces", sourceId: "   "),
            row("spaces2", sourceId: "   "), row("tab", sourceId: "\t\n"), row("tab2", sourceId: " \t\n "),
            row("none", sourceId: nil),
        ])

        await fx.repo.deduplicateBySource(userId: "u")

        #expect(await ids(fx) == ["empty", "empty2", "none", "spaces", "spaces2", "tab", "tab2"])
    }

    @Test func sameIdUnderDifferentSourceTypesStaysApart() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([
            row("gh", type: .GITHUB, sourceId: "acme/widget"),
            row("hf", type: .HUGGING_FACE, sourceId: "acme/widget"),
            row("hf-ds", type: .HUGGING_FACE, sourceId: "acme/widget", url: "https://huggingface.co/datasets/acme/widget"),
        ])

        await fx.repo.deduplicateBySource(userId: "u")

        #expect(await ids(fx) == ["gh", "hf", "hf-ds"], "type and Hugging Face kind are part of the identity")
    }

    @Test func aPaddedIdGroupsWithItsTrimmedTwin() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([
            row("a", createdAt: 1, sourceId: "2401.00001"), row("b", createdAt: 2, sourceId: " 2401.00001\n"),
        ])

        await fx.repo.deduplicateBySource(userId: "u")

        #expect(await ids(fx) == ["a"])
    }

    @Test func theKeeperIsTheOldestThenSmallestIdAndFoldsInThatOrderEveryTime() async throws {
        for _ in 0..<12 {
            let fx = try RepoFixture()
            try await fx.store.insertBookmarks([
                row("z", createdAt: 5, notes: "from z"), row("b", createdAt: 5, notes: "from b"),
                row("m", createdAt: 5, notes: "from m"), row("old", createdAt: 5, notes: "from old"),
                row("a", createdAt: 5, notes: "from a"),
            ])

            await fx.repo.deduplicateBySource(userId: "u")

            let rows = await fx.store.getBookmarksByUserDirect(userId: "u")
            #expect(rows.map(\.id) == ["a"], "equal createdAt: the smallest id keeps")
            #expect(rows.first?.notes == "from a\n\nfrom b\n\nfrom m\n\nfrom old\n\nfrom z")
            #expect(rows.first?.referenceCount == 5)
        }
    }

    @Test func dedupeIsScopedToTheUser() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([
            row("mine1", createdAt: 1), row("mine2", createdAt: 2), row("theirs", createdAt: 3, user: "other"),
        ])

        await fx.repo.deduplicateBySource(userId: "u")

        #expect(await ids(fx) == ["mine1"])
        #expect(await ids(fx, user: "other") == ["theirs"])
    }

    @Test func mergeDuplicatesNeverFoldsAnotherUsersRow() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([row("keep"), row("mine", notes: "n"), row("theirs", user: "other")])

        let merged = await fx.repo.mergeDuplicates(keeperId: "keep", duplicateIds: ["mine", "theirs"])

        #expect(merged?.notes == "n")
        #expect(await ids(fx) == ["keep"])
        #expect(await ids(fx, user: "other") == ["theirs"], "a row of another user is not absorbed or deleted")
    }

    @Test func mergeDuplicatesFoldsInTheOrderTheCallerNamedThem() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([
            row("keep"), row("d1", notes: "one"), row("d2", notes: "two"), row("d3", notes: "three"),
        ])

        let merged = await fx.repo.mergeDuplicates(keeperId: "keep", duplicateIds: ["d3", "d1", "d3", "d2"])

        #expect(merged?.notes == "three\n\none\n\ntwo")
    }

    /// The read, the fold and the delete are one actor turn: a curation edit that lands while the
    /// dedupe is waiting for the store is in the rows the fold reads, so it survives.
    @Test func anEditLandingJustBeforeTheDedupeReadSurvivesTheFold() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([row("keep", createdAt: 1), row("drop", createdAt: 2)])
        let repo = fx.repo
        let fired = FiredOnce()
        await fx.store.injectInterleaveHook {
            guard await fired.once() else { return }
            await repo.updateNotes(id: "keep", notes: "written mid-dedupe")
            await repo.setFavorite(id: "drop", isFavorite: true)
        }

        await repo.deduplicateBySource(userId: "u")
        await fx.store.injectInterleaveHook(nil)

        let kept = try #require(await fx.store.getBookmarkById(id: "keep"))
        #expect(kept.notes == "written mid-dedupe")
        #expect(kept.isFavorite, "the favourite set on the absorbed row is folded in, not lost")
        #expect(await fx.store.getBookmarkById(id: "drop") == nil)
    }

    @Test func anEditLandingJustBeforeAPairMergeSurvivesToo() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([row("keep", createdAt: 1), row("drop", createdAt: 2)])
        let repo = fx.repo
        let fired = FiredOnce()
        await fx.store.injectInterleaveHook {
            guard await fired.once() else { return }
            await repo.updateNotes(id: "drop", notes: "dup note")
        }

        let merged = await repo.mergeDuplicates(keeperId: "keep", duplicateIds: ["drop"])
        await fx.store.injectInterleaveHook(nil)

        #expect(merged?.notes == "dup note")
        #expect(await fx.store.getBookmarkById(id: "keep")?.notes == "dup note")
    }

    @Test func aFailedSaveLeavesTheLibraryUntouched() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([row("keep", createdAt: 1), row("drop", createdAt: 2, favorite: true)])
        await fx.store.injectSaveFailure(DedupeDiskFull())

        await fx.repo.deduplicateBySource(userId: "u")

        await fx.store.injectSaveFailure(nil)
        #expect(await ids(fx) == ["drop", "keep"])
        #expect(await fx.store.getBookmarkById(id: "keep")?.isFavorite == false)
    }

    @Test func nothingToFoldWritesAndMirrorsNothing() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([row("only")])
        await fx.store.injectSaveFailure(DedupeDiskFull())

        await fx.repo.deduplicateBySource(userId: "u")
        let same = await fx.repo.mergeDuplicates(keeperId: "only", duplicateIds: ["missing"])

        await fx.store.injectSaveFailure(nil)
        #expect(same?.id == "only", "an empty plan must not even attempt a save")
        try await Task.sleep(for: .milliseconds(50))
        #expect(await fx.mirror.deletedIds.isEmpty)
        #expect(await fx.mirror.pushed.isEmpty)
    }
}

private struct DedupeDiskFull: Error {}

private actor FiredOnce {
    private var fired = false
    func once() -> Bool {
        if fired { return false }
        fired = true
        return true
    }
}
