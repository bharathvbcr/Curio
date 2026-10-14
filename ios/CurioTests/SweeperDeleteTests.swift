import Foundation
import Testing
@testable import Curio

/// Awaitable cloud delete: callers that need the Firestore delete to have been issued before they
/// return (the sweeper inside a BGTask) can wait for it, bounded; UI callers keep fire-and-forget.
@Suite("Awaitable cloud delete", .serialized)
struct AwaitableCloudDeleteTests {
    private func row(_ id: String, url: String? = nil) -> Bookmark {
        Bookmark(id: id, text: "text \(id)", createdAt: 1, userId: "u", url: url)
    }

    @Test(.timeLimit(.minutes(1)))
    func fireAndForgetDeleteReturnsWhileTheCloudIsStillPending() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([row("a")])
        await fx.mirror.holdDeletes()

        await fx.repo.deleteBookmarks(ids: ["a"])

        #expect(await fx.store.getBookmarkById(id: "a") == nil)
        #expect(await fx.mirror.deletedIds.isEmpty, "UI callers must not wait for Firestore")
        await fx.mirror.releaseDeletes()
        #expect(await waitUntil { await fx.mirror.deletedIds == ["a"] })
    }

    @Test(.timeLimit(.minutes(1)))
    func awaitingCloudReturnsOnlyOnceTheCloudDeleteHasFinished() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([row("a")])
        await fx.mirror.holdDeletes()
        let repo = fx.repo
        let finished = Flag()

        let deleting = Task {
            await repo.deleteBookmarks(ids: ["a"], awaitingCloud: true)
            await finished.set()
        }
        #expect(await waitUntil { await fx.mirror.deleteCallCount == 1 })
        try await Task.sleep(for: .milliseconds(150))
        #expect(await finished.value == false, "must still be waiting for the cloud")
        #expect(await fx.store.getBookmarkById(id: "a") == nil, "the local delete is already done")

        await fx.mirror.releaseDeletes()
        await deleting.value
        #expect(await fx.mirror.deletedIds == ["a"], "no polling needed: the delete finished before the call returned")
    }

    @Test(.timeLimit(.minutes(1)))
    func theWaitIsBoundedWhenFirestoreNeverAnswers() async throws {
        let fx = try RepoFixture(cloudDeleteTimeoutMs: 150)
        try await fx.store.insertBookmarks([row("a")])
        await fx.mirror.holdDeletes()

        let start = ContinuousClock.now
        await fx.repo.deleteBookmarks(ids: ["a"], awaitingCloud: true)

        #expect(ContinuousClock.now - start < .seconds(5), "must give up near the budget, not hang")
        #expect(await fx.store.getBookmarkById(id: "a") == nil)
        await fx.mirror.releaseDeletes()
    }

    @Test func aFailedLocalDeleteIsNotAwaitedOrCloudDeleted() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([row("a")])
        await fx.store.injectSaveFailure(AwaitDiskFull())

        await fx.repo.deleteBookmarks(ids: ["a"], awaitingCloud: true)

        await fx.store.injectSaveFailure(nil)
        #expect(await fx.mirror.deleteCallCount == 0)
        #expect(await fx.store.getBookmarkById(id: "a") != nil)
    }

    /// `RepositoryDeleter` is LinkSweeper's seam (wired in CurioApp); the BGTask completes only
    /// after `runOneCycle` returns, which is after this returns.
    @Test(.timeLimit(.minutes(1)))
    func theSweepersDeleterHasIssuedTheCloudDeleteBeforeItReturns() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([row("dead", url: "https://example.com/gone")])

        let removed = await RepositoryDeleter(repository: fx.repo)
            .deleteIfStillSweepable(id: "dead", url: "https://example.com/gone", userId: "u")

        #expect(removed)
        #expect(await fx.mirror.deletedIds == ["dead"], "awaited: recorded the moment the call returned")
    }
}

/// One rule for "the sweeper may delete this row", applied at selection and again, atomically, at
/// delete time. Port of Android `SWEEPABLE_ROW_SQL` / `deleteIfStillSweepable` (`BookmarkDao.kt:42,127`).
@Suite("Sweepable row rule and conditional delete", .serialized)
struct SweepableRowTests {
    private func row(
        _ id: String = "1", url: String? = "https://example.com/a", notes: String? = nil,
        spaceId: String? = nil, favorite: Bool = false, later: Bool = false
    ) -> Bookmark {
        Bookmark(
            id: id, text: "text", createdAt: 1, userId: "u", url: url,
            isFavorite: favorite, isSavedForLater: later, spaceId: spaceId, notes: notes
        )
    }

    // MARK: the blank rule

    @Test func onlySpaceTabLfVtFfCrAreBlank() {
        #expect(SweepableRow.isBlank(nil))
        #expect(SweepableRow.isBlank(""))
        #expect(SweepableRow.isBlank(" \t\n\u{0B}\u{0C}\r"))
        #expect(SweepableRow.isBlank("\r\n"), "CRLF is one Character but two blank scalars")
        for content in ["a", " a ", "\u{00A0}", "\u{2003}", "\u{0085}", "\u{1C}", "\u{200B}", "\u{3000}", " \u{00A0} "] {
            #expect(!SweepableRow.isBlank(content), "\(content.unicodeScalars.map(\.value)) is content, not blank")
        }
    }

    @Test func sweepabilityRule() {
        #expect(SweepableRow.isSweepable(row()))
        #expect(SweepableRow.isSweepable(row(notes: " \t ", spaceId: "\n")))
        #expect(!SweepableRow.isSweepable(row("manual_1")))
        #expect(!SweepableRow.isSweepable(row(favorite: true)))
        #expect(!SweepableRow.isSweepable(row(later: true)))
        #expect(!SweepableRow.isSweepable(row(notes: "n")))
        #expect(!SweepableRow.isSweepable(row(spaceId: "space_1")))
        #expect(!SweepableRow.isSweepable(row(notes: "\u{00A0}")), "NBSP-only note counts as curated (fail-safe)")
        #expect(!SweepableRow.isSweepable(row(spaceId: "\u{2003}")))
    }

    // MARK: the conditional delete

    @Test func deletesAStillSweepableRowAndReturnsIt() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([row()])

        let removed = try await fx.store.deleteIfStillSweepable(id: "1", url: "https://example.com/a", userId: "u")

        #expect(removed?.id == "1")
        #expect(await fx.store.getBookmarkById(id: "1") == nil)
    }

    @Test func keepsARowWhoseUrlChangedOrWhichBecameCurated() async throws {
        let fx = try RepoFixture()
        let kept = [
            row("url", url: "https://example.com/changed"),
            row("urlcase", url: "https://example.com/A"),
            row("fav", favorite: true), row("later", later: true), row("note", notes: "n"),
            row("space", spaceId: "space_1"), row("nbsp", notes: "\u{00A0}"), row("manual_x"),
            row("nourl", url: nil),
        ]
        try await fx.store.insertBookmarks(kept)

        for candidate in kept {
            let removed = try await fx.store.deleteIfStillSweepable(id: candidate.id, url: "https://example.com/a", userId: "u")
            #expect(removed == nil, "\(candidate.id) must survive")
        }
        #expect(await fx.store.getBookmarksByUserDirect(userId: "u").count == kept.count)
        #expect(try await fx.store.deleteIfStillSweepable(id: "missing", url: "https://example.com/a", userId: "u") == nil)
    }

    // MARK: byte-for-byte parity with Android's SQL

    /// Android: `SUBSTR(id, 1, LENGTH('manual_')) <> 'manual_'`, a BINARY comparison. An id that
    /// continues `_` with a combining mark starts with the bytes of `manual_`, but Swift's
    /// Character-wise `hasPrefix` sees the grapheme `_` + U+0301 as a different Character.
    @Test func manualPrefixIsComparedByCodeUnitsNotCharacters() {
        let id = "manual_\u{0301}x"
        #expect(!id.hasPrefix(SweepableRow.manualIdPrefix), "Character-wise prefix disagrees (premise)")
        #expect(id.utf8.starts(with: SweepableRow.manualIdPrefix.utf8))
        #expect(!SweepableRow.isSweepable(row(id)), "bytewise it is a manual row, so it is never swept")
        #expect(SweepableRow.isSweepable(row("manual\u{0301}_x")), "a mark after 'manual' breaks the byte prefix")
    }

    /// Android: `AND url = :url`, binary. Canonically equivalent but not byte-equal URLs are
    /// different rows to SQLite, and Swift's `==` would call them equal.
    @Test func urlMatchIsBinaryNotCanonicalEquivalence() async throws {
        let fx = try RepoFixture()
        let precomposed = "https://example.com/caf\u{00E9}"
        let decomposed = "https://example.com/cafe\u{0301}"
        #expect(precomposed == decomposed, "canonically equal (premise)")
        try await fx.store.insertBookmarks([row("1", url: precomposed)])

        #expect(try await fx.store.deleteIfStillSweepable(id: "1", url: decomposed, userId: "u") == nil)
        #expect(await fx.store.getBookmarkById(id: "1") != nil, "a canonically-equal URL must not delete the row")
        #expect(try await fx.store.deleteIfStillSweepable(id: "1", url: precomposed, userId: "u")?.id == "1")
    }

    @Test func theManualIdPrefixHasOneDefinition() async throws {
        let fx = try RepoFixture()
        let added = try await fx.repo.addBookmark(userId: "u", text: "typed by hand")
        #expect(added.id.utf8.starts(with: SweepableRow.manualIdPrefix.utf8))
        #expect(!SweepableRow.isSweepable(added))
    }

    @Test func aFailedSaveThrowsAndKeepsTheRow() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([row()])
        await fx.store.injectSaveFailure(AwaitDiskFull())

        await #expect(throws: AwaitDiskFull.self) {
            _ = try await fx.store.deleteIfStillSweepable(id: "1", url: "https://example.com/a", userId: "u")
        }

        await fx.store.injectSaveFailure(nil)
        #expect(await fx.store.getBookmarkById(id: "1") != nil)
    }

    @Test func theRepositoryDoesNotCloudDeleteOrAnnounceARowItKept() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([row()])
        await fx.repo.setFavorite(id: "1", isFavorite: true) // edit landing after selection

        let removed = await fx.repo.deleteIfStillSweepable(id: "1", url: "https://example.com/a", userId: "u", awaitingCloud: true)

        #expect(!removed)
        #expect(await fx.store.getBookmarkById(id: "1") != nil)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await fx.mirror.deleteCallCount == 0, "a kept row is not cloud-deleted")
    }

    @Test(.timeLimit(.minutes(1)))
    func theRepositoryCloudDeletesAndWaitsForARowItRemoved() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([row()])
        await fx.mirror.holdDeletes()
        let repo = fx.repo
        let finished = Flag()

        let sweeping = Task {
            let removed = await repo.deleteIfStillSweepable(id: "1", url: "https://example.com/a", userId: "u", awaitingCloud: true)
            await finished.set()
            return removed
        }
        #expect(await waitUntil { await fx.mirror.deleteCallCount == 1 })
        try await Task.sleep(for: .milliseconds(100))
        #expect(await finished.value == false)

        await fx.mirror.releaseDeletes()
        #expect(await sweeping.value)
        #expect(await fx.mirror.deletedIds == ["1"])
    }

    @Test func aDifferentUserIdDoesNotRemoveTheRow() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([row()])

        let removed = try await fx.store.deleteIfStillSweepable(id: "1", url: "https://example.com/a", userId: "someone-else")

        #expect(removed == nil)
        #expect(await fx.store.getBookmarkById(id: "1") != nil)
    }

    @Test func aBlankUserIdDeletesNothingEvenWhenTheStoredUserIdIsBlank() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([
            Bookmark(id: "blank", text: "text", createdAt: 1, userId: "", url: "https://example.com/a"),
        ])

        for argument in ["", " ", "\n", "\u{00A0}", " \n\u{00A0}"] {
            let removed = try await fx.store.deleteIfStillSweepable(id: "blank", url: "https://example.com/a", userId: argument)
            #expect(removed == nil, "blank argument \(argument.debugDescription) must not delete")
        }
        #expect(await fx.store.getBookmarkById(id: "blank") != nil)
    }

    /// The argument is trimmed; the stored userId is not. " alice" therefore matches "alice" and
    /// matches neither "alice " nor " alice" nor "bob".
    @Test func trimmedArgumentDeletesOnlyTheExactStoredUserId() async throws {
        let fx = try RepoFixture()
        let url = "https://example.com/a"
        try await fx.store.insertBookmarks([
            Bookmark(id: "exact", text: "t", createdAt: 1, userId: "alice", url: url),
            Bookmark(id: "trail", text: "t", createdAt: 1, userId: "alice ", url: url),
            Bookmark(id: "lead", text: "t", createdAt: 1, userId: " alice", url: url),
            Bookmark(id: "bob", text: "t", createdAt: 1, userId: "bob", url: url),
        ])

        #expect(try await fx.store.deleteIfStillSweepable(id: "exact", url: url, userId: " alice")?.id == "exact")
        let kept: [(String, String)] = [
            ("trail", " alice"), ("trail", "alice"), ("trail", "alice "),
            ("lead", "alice"), ("lead", " alice"), ("lead", " alice "),
            ("bob", " alice"), ("bob", "alice"),
        ]
        for (id, argument) in kept {
            let removed = try await fx.store.deleteIfStillSweepable(id: id, url: url, userId: argument)
            #expect(removed == nil, "\(id) vs \(argument.debugDescription)")
        }
        #expect(await fx.store.getBookmarkById(id: "exact") == nil)
        #expect(await fx.store.getBookmarkById(id: "trail") != nil)
        #expect(await fx.store.getBookmarkById(id: "lead") != nil)
        #expect(await fx.store.getBookmarkById(id: "bob") != nil)
    }

    /// Other, blank, and whitespace arguments — and a blank bookmark id — leave the row. The
    /// precomposed URL still does not match its decomposed form (byte equality, not Swift `==`).
    @Test func otherBlankAndWhitespaceIdsLeaveTheRow() async throws {
        let fx = try RepoFixture()
        let precomposed = "https://example.com/caf\u{00E9}"
        let decomposed = "https://example.com/cafe\u{0301}"
        #expect(precomposed == decomposed, "canonically equal (premise)")
        #expect(!precomposed.utf8.elementsEqual(decomposed.utf8), "not byte-equal (premise)")
        try await fx.store.insertBookmarks([
            Bookmark(id: "kept", text: "t", createdAt: 1, userId: "alice", url: precomposed),
        ])

        for argument in ["bob", "", " ", "\n", "\t", "\u{00A0}", " \n\u{00A0}"] {
            let removed = try await fx.store.deleteIfStillSweepable(id: "kept", url: precomposed, userId: argument)
            #expect(removed == nil, "userId \(argument.debugDescription)")
            let viaRepo = await fx.repo.deleteIfStillSweepable(
                id: "kept", url: precomposed, userId: argument, awaitingCloud: true
            )
            #expect(!viaRepo, "repo userId \(argument.debugDescription)")
        }
        for id in ["", " ", "\n", "\u{00A0}", " \n\u{00A0}"] {
            let removed = try await fx.store.deleteIfStillSweepable(id: id, url: precomposed, userId: "alice")
            #expect(removed == nil, "bookmark id \(id.debugDescription)")
        }
        #expect(try await fx.store.deleteIfStillSweepable(id: "kept", url: decomposed, userId: "alice") == nil)
        #expect(await fx.store.getBookmarkById(id: "kept") != nil)
        #expect(await fx.mirror.deleteCallCount == 0, "a rejected delete must not cloud-delete")

        let removed = await fx.repo.deleteIfStillSweepable(
            id: "kept", url: precomposed, userId: " alice", awaitingCloud: true
        )
        #expect(removed, "the trimmed argument still removes the exact row")
        #expect(await fx.store.getBookmarkById(id: "kept") == nil)
        #expect(await fx.mirror.deletedIds == ["kept"], "cloud delete runs only after the local row is gone")
    }
}

private struct AwaitDiskFull: Error {}

private actor Flag {
    private var flag = false
    var value: Bool { flag }
    func set() { flag = true }
}
