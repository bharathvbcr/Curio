import Foundation
import Testing
@testable import Curio

private struct StoreDown: Error, Equatable {}

/// read→merge→write must be one actor turn, and one user's sync must be single-flight.
@Suite("Sync read-merge-write atomicity", .serialized)
struct MergeUpsertTests {

    private func row(_ id: String, referenceCount: Int = 1, favorite: Bool = false) -> Bookmark {
        Bookmark(id: id, text: "text \(id)", createdAt: 1, userId: "u", referenceCount: referenceCount, isFavorite: favorite)
    }

    @Test func mergeClosureSeesTheCurrentRowsAndItsResultIsPersistedAndReturned() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([row("a", referenceCount: 5)])

        let written = try await fx.store.mergeUpsert(ids: ["a", "missing"]) { existing in
            #expect(existing.keys.sorted() == ["a"], "absent ids must not appear")
            return [row("a", referenceCount: (existing["a"]?.referenceCount ?? 0) + 1), row("new")]
        }

        #expect(written.map(\.id) == ["a", "new"])
        #expect(await fx.store.getBookmarkById(id: "a")?.referenceCount == 6)
        #expect(await fx.store.getBookmarkById(id: "new") != nil)
    }

    @Test func concurrentReadModifyWritesLoseNoUpdates() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([row("a", referenceCount: 1)])
        let store = fx.store

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<200 {
                group.addTask {
                    _ = try? await store.mergeUpsert(ids: ["a"]) { existing in
                        [Bookmark(id: "a", text: "text a", createdAt: 1, userId: "u",
                                  referenceCount: (existing["a"]?.referenceCount ?? 0) + 1)]
                    }
                }
            }
        }

        #expect(await fx.store.getBookmarkById(id: "a")?.referenceCount == 201)
    }

    @Test func aFailedSaveThrowsAndLeavesTheRowsUntouched() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([row("a", referenceCount: 1)])
        await fx.store.injectSaveFailure(StoreDown())

        await #expect(throws: StoreDown.self) {
            _ = try await fx.store.mergeUpsert(ids: ["a"]) { _ in [self.row("a", referenceCount: 99), self.row("new")] }
        }

        await fx.store.injectSaveFailure(nil)
        #expect(await fx.store.getBookmarkById(id: "a")?.referenceCount == 1)
        #expect(await fx.store.getBookmarkById(id: "new") == nil)
    }

    @Test func aFailedReadThrowsWithoutCallingTheMergeClosure() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([row("a")])
        await fx.store.injectFetchFailure(StoreDown())

        await #expect(throws: StoreDown.self) {
            _ = try await fx.store.mergeUpsert(ids: ["a"]) { _ in
                Issue.record("merge must not run on an unreadable store")
                return []
            }
        }
        await fx.store.injectFetchFailure(nil)
    }

    @Test func emptyIdsAndEmptyResultAreNoOps() async throws {
        let fx = try RepoFixture()
        #expect(try await fx.store.mergeUpsert(ids: []) { _ in [] }.isEmpty)
        try await fx.store.insertBookmarks([row("a")])
        await fx.store.injectSaveFailure(StoreDown())
        #expect(try await fx.store.mergeUpsert(ids: ["a"]) { _ in [] }.isEmpty, "nothing to write ⇒ nothing to fail")
        await fx.store.injectSaveFailure(nil)
    }

    /// Lands a favourite at the one suspension point of `mergeUpsert` (just before its read; the
    /// store actor is released while the hook runs) and checks the edit survives. The read and the
    /// write after it are a single actor turn, so no edit can land between them; this guards that
    /// the merge reads the CURRENT rows after that suspension rather than a snapshot taken before.
    private func favouriteLandingMidMerge(_ fx: RepoFixture, sync: @escaping @Sendable () async -> Void) async {
        let repo = fx.repo
        let fired = Fired()
        await fx.store.injectInterleaveHook {
            guard await fired.once() else { return }
            await repo.setFavorite(id: "a", isFavorite: true)
        }
        await sync()
        await fx.store.injectInterleaveHook(nil)
    }

    @Test func localEditBetweenReadAndWriteOfACloudPullMergeIsNotLost() async throws {
        let cloudCopy = Bookmark(id: "a", text: "", createdAt: 1, userId: "u", title: "cloud title")
        let fx = try RepoFixture(mirror: SpyCloudMirror(pull: [cloudCopy]))
        try await fx.store.insertBookmarks([Bookmark(id: "a", text: "body", createdAt: 1, userId: "u")])
        let repo = fx.repo

        await favouriteLandingMidMerge(fx) { try? await repo.syncBookmarks(userId: "u", fetchNextPage: false) }

        let row = try #require(await fx.store.getBookmarkById(id: "a"))
        #expect(row.isFavorite, "the favourite set during the merge was overwritten by the pre-edit copy")
        #expect(row.title == "cloud title", "the merge itself must still have been applied")
    }

    @Test func localEditBetweenReadAndWriteOfAnXPageMergeIsNotLost() async throws {
        let json = #"{"data":[{"id":"a","text":"from X","created_at":"2024-01-01T00:00:00.000Z"}],"meta":{}}"#
        let page = try JSONDecoder().decode(BookmarksResponse.self, from: Data(json.utf8))
        let fx = try RepoFixture(api: PageAPI(page: page))
        try await fx.tokens.saveTokens(accessToken: "acc", refreshToken: "ref", userId: "u")
        try await fx.store.insertBookmarks([Bookmark(id: "a", text: "from X", createdAt: 1, userId: "u", savedAt: 7)])
        let repo = fx.repo

        await favouriteLandingMidMerge(fx) { try? await repo.syncBookmarks(userId: "u", fetchNextPage: false) }

        let row = try #require(await fx.store.getBookmarkById(id: "a"))
        #expect(row.isFavorite, "the favourite set during the merge was overwritten by the pre-edit copy")
        #expect(row.savedAt == 7)
        try await fx.tokens.clear()
    }
}

private actor Fired {
    private var done = false
    func once() -> Bool {
        if done { return false }
        done = true
        return true
    }
}

private struct PageAPI: XBookmarksApi {
    let page: BookmarksResponse
    func getBookmarks(
        authHeader: String, userId: String, maxResults: Int, paginationToken: String?
    ) async throws -> BookmarksResponse { page }
}

// MARK: - Single-flight sync

private actor OpenGate {
    private(set) var waiters = 0
    private var isOpen = false
    private var continuations: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        waiters += 1
        if isOpen { return }
        await withCheckedContinuation { continuations.append($0) }
    }

    func open() {
        isOpen = true
        continuations.forEach { $0.resume() }
        continuations = []
    }
}

private actor CallLog {
    private(set) var count = 0
    func hit() { count += 1 }
}

private struct SlowPageAPI: XBookmarksApi {
    let gate: OpenGate
    let log: CallLog
    var failure: Error?

    func getBookmarks(
        authHeader: String, userId: String, maxResults: Int, paginationToken: String?
    ) async throws -> BookmarksResponse {
        await log.hit()
        await gate.wait()
        // A real URLSession call throws when its task is cancelled; mirror that.
        try Task.checkCancellation()
        if let failure { throw failure }
        return BookmarksResponse(data: [], includes: nil, meta: nil)
    }
}

@Suite("Single-flight sync", .serialized)
struct SingleFlightSyncTests {

    private func fixture(failure: Error? = nil) async throws -> (RepoFixture, OpenGate, CallLog) {
        let gate = OpenGate()
        let log = CallLog()
        let fx = try RepoFixture(api: SlowPageAPI(gate: gate, log: log, failure: failure))
        try await fx.tokens.saveTokens(accessToken: "acc", refreshToken: "ref", userId: "u")
        return (fx, gate, log)
    }

    @Test func concurrentIdenticalSyncsShareOneRun() async throws {
        let (fx, gate, log) = try await fixture()
        let repo = fx.repo

        let first = Task { try await repo.syncBookmarks(userId: "u", fetchNextPage: false) }
        #expect(await waitUntil { await gate.waiters == 1 })
        let second = Task { try await repo.syncBookmarks(userId: "u", fetchNextPage: false) }
        let third = Task { try await repo.syncBookmarks(userId: "u", fetchNextPage: false) }
        try await Task.sleep(for: .milliseconds(100))

        await gate.open()
        try await first.value
        try await second.value
        try await third.value

        #expect(await log.count == 1, "three overlapping syncs must hit the X API once")
        try await fx.tokens.clear()
    }

    @Test func aSyncAfterTheFirstFinishedRunsAgain() async throws {
        let (fx, gate, log) = try await fixture()
        await gate.open()

        try await fx.repo.syncBookmarks(userId: "u", fetchNextPage: false)
        try await fx.repo.syncBookmarks(userId: "u", fetchNextPage: false)

        #expect(await log.count == 2, "a finished sync must not be reused for a later request")
        try await fx.tokens.clear()
    }

    @Test func differentUsersAndModesAreNotCoalesced() async throws {
        let (fx, gate, log) = try await fixture()
        let repo = fx.repo

        let a = Task { try await repo.syncBookmarks(userId: "u", fetchNextPage: false) }
        #expect(await waitUntil { await gate.waiters == 1 })
        #expect(await fx.mirror.pullCount == 1)

        // Both return while the first run is still parked, so neither joined it.
        try await repo.syncBookmarks(userId: "other", fetchNextPage: false)
        #expect(await fx.mirror.pullCount == 2, "another user's sync must be its own run")
        try await repo.syncBookmarks(userId: "u", fetchNextPage: true)
        #expect(await fx.mirror.pullCount == 3, "load-more must be its own run")
        #expect(await log.count == 1, "\"other\" is not signed in, and load-more has no cursor yet")

        await gate.open()
        try await a.value
        try await fx.tokens.clear()
    }

    @Test func aFailureIsDeliveredToEveryWaiterAndDoesNotWedgeLaterSyncs() async throws {
        let (fx, gate, log) = try await fixture(failure: APIError.http(status: 500, headers: [:], body: Data()))
        let repo = fx.repo

        let first = Task { try await repo.syncBookmarks(userId: "u", fetchNextPage: false) }
        #expect(await waitUntil { await gate.waiters == 1 })
        let second = Task { try await repo.syncBookmarks(userId: "u", fetchNextPage: false) }
        try await Task.sleep(for: .milliseconds(100))
        await gate.open()

        await #expect(throws: APIError.self) { try await first.value }
        await #expect(throws: APIError.self) { try await second.value }
        #expect(await log.count == 1)

        await #expect(throws: APIError.self) { try await repo.syncBookmarks(userId: "u", fetchNextPage: false) }
        #expect(await log.count == 2, "the failed run must have been released")
        try await fx.tokens.clear()
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingTheStarterCancelsTheRunAndReleasesTheSlot() async throws {
        let (fx, gate, log) = try await fixture()
        let repo = fx.repo

        let starter = Task { try await repo.syncBookmarks(userId: "u", fetchNextPage: false) }
        #expect(await waitUntil { await gate.waiters == 1 })
        starter.cancel()
        await gate.open()

        await #expect(throws: CancellationError.self) { try await starter.value }

        try await repo.syncBookmarks(userId: "u", fetchNextPage: false)
        #expect(await log.count == 2)
        try await fx.tokens.clear()
    }

    /// The shared run belongs to whoever started it. When that caller gives up, a joiner that is
    /// still waiting (and was NOT cancelled) must not inherit the starter's cancellation and walk
    /// away with no sync: it runs a fresh one.
    @Test(.timeLimit(.minutes(1)))
    func anUncancelledJoinerStillSyncsWhenTheStarterIsCancelled() async throws {
        let (fx, gate, log) = try await fixture()
        let repo = fx.repo

        let starter = Task { try await repo.syncBookmarks(userId: "u", fetchNextPage: false) }
        #expect(await waitUntil { await gate.waiters == 1 })
        let joiner = Task { try await repo.syncBookmarks(userId: "u", fetchNextPage: false) }
        try await Task.sleep(for: .milliseconds(100))

        starter.cancel()
        await gate.open()

        await #expect(throws: CancellationError.self) { try await starter.value }
        try await joiner.value
        #expect(await log.count == 2, "the joiner must have run its own sync after the shared run was cancelled")
        try await fx.tokens.clear()
    }

    @Test(.timeLimit(.minutes(1)))
    func aCancelledJoinerStillReportsItsOwnCancellation() async throws {
        let (fx, gate, _) = try await fixture()
        let repo = fx.repo

        let starter = Task { try await repo.syncBookmarks(userId: "u", fetchNextPage: false) }
        #expect(await waitUntil { await gate.waiters == 1 })
        let joiner = Task { try await repo.syncBookmarks(userId: "u", fetchNextPage: false) }
        try await Task.sleep(for: .milliseconds(100))

        joiner.cancel()
        await gate.open()

        try await starter.value
        await #expect(throws: CancellationError.self) { try await joiner.value }
        try await fx.tokens.clear()
    }
}
