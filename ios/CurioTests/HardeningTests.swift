import Foundation
import SwiftData
import os
import Testing
@testable import Curio

/// Hardening tests for the fixes surfaced by the cross-platform audit:
/// - `withTimeout` must not report a cancelled caller as a "timeout" (the sleep child swallows
///   its own cancellation, so the `.timeout` branch needs an explicit re-check).
/// - `LinkSweeper` deletes only on a dead link confirmed by BOTH HEAD and GET — some servers
///   answer 404 to HEAD while serving GET fine, and deletion is irreversible.
@Suite("Hardening", .serialized)
struct HardeningTests {

    // MARK: - withTimeout

    @Test("Operation finishing inside budget returns its value")
    func valueWins() async throws {
        let value = try await withTimeout(5_000) { () -> Int in
            try? await Task.sleep(for: .milliseconds(10))
            return 42
        }
        #expect(value == 42)
    }

    @Test("Operation outliving the budget yields nil")
    func timeoutYieldsNil() async throws {
        let value = try await withTimeout(50) { () -> Int in
            try await Task.sleep(for: .seconds(5))
            return 42
        }
        #expect(value == nil)
    }

    @Test("Cancelling the caller surfaces CancellationError, never a fake timeout")
    func cancellationNotMasked() async {
        // Both group children wake on the same cancel tick, so which one `next()` sees first is
        // nondeterministic — repeat and require that NO iteration reports "cancelled" as nil.
        for _ in 0..<10 {
            let outcome = await withCheckedContinuation { (cont: CheckedContinuation<String, Never>) in
                let inner = Task.detached {
                    do {
                        let v = try await withTimeout(60_000) { () -> Int in
                            try await Task.sleep(for: .seconds(60))
                            return 1
                        }
                        cont.resume(returning: v == nil ? "masked-as-timeout" : "value")
                    } catch is CancellationError {
                        cont.resume(returning: "cancelled")
                    } catch {
                        cont.resume(returning: "error:\(error)")
                    }
                }
                Task {
                    try? await Task.sleep(for: .milliseconds(150))
                    inner.cancel()
                }
            }
            #expect(outcome != "masked-as-timeout", "cancellation was reported as timeout")
        }
    }

    // MARK: - LinkSweeper

    private let uid = "u1"

    private func makeStore() throws -> BookmarkStore {
        let schema = Schema([BookmarkModel.self, SpaceModel.self])
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        return BookmarkStore(modelContainer: container)
    }

    private func bookmark(_ id: String, url: String?, userId: String? = nil) -> Bookmark {
        Bookmark(id: id, text: "text \(id)", createdAt: 1_700_000_000_000, userId: userId ?? uid, url: url)
    }

    @Test("HEAD says 404 but GET serves content — bookmark kept")
    func headFalsePositiveKeepsBookmark() async throws {
        let store = try makeStore()
        try await store.insertBookmarks([bookmark("keep1", url: "https://example.com/head-liar")])
        StubURLProtocol.handler = { request in
            request.httpMethod == "HEAD" ? .status(404) : .status(200)
        }
        defer { StubURLProtocol.handler = nil }

        let suite = TestDefaultsSuite()
        let mirror = MirrorSpy()
        let sweeper = LinkSweeper(store: store, deleter: mirror, currentUserId: { "u1" }, defaultsSuite: suite.name, session: Self.stubbedSession(), hostResolver: { _ in ["93.184.216.34"] })
        await sweeper.runOneCycle()

        let all = await store.getAllBookmarksDirect()
        #expect(all.contains { $0.id == "keep1" }, "HEAD-only verdict must not delete")
        #expect(mirror.deleted.isEmpty)
    }

    @Test("Confirmed dead link (404 on HEAD and GET) deletes and mirrors")
    func confirmedDeadLinkDeletes() async throws {
        let store = try makeStore()
        try await store.insertBookmarks([bookmark("dead1", url: "https://example.com/gone")])
        StubURLProtocol.handler = { _ in .status(404) }
        defer { StubURLProtocol.handler = nil }

        // The spy stands in for the repository: it deletes from the store the way the real one does.
        let suite = TestDefaultsSuite()
        let mirror = MirrorSpy(store: store)
        let sweeper = LinkSweeper(store: store, deleter: mirror, currentUserId: { "u1" }, defaultsSuite: suite.name, session: Self.stubbedSession(), hostResolver: { _ in ["93.184.216.34"] })
        await sweeper.runOneCycle()

        let all = await store.getAllBookmarksDirect()
        #expect(!all.contains { $0.id == "dead1" })
        #expect(mirror.deleted == ["dead1"])
    }

    @Test("Deletion goes through the deleter, never straight to the store")
    func deletionRoutesThroughDeleter() async throws {
        let store = try makeStore()
        try await store.insertBookmarks([bookmark("dead2", url: "https://example.com/gone")])
        StubURLProtocol.handler = { _ in .status(404) }
        defer { StubURLProtocol.handler = nil }

        let suite = TestDefaultsSuite()
        let spy = MirrorSpy() // records, deletes nothing
        let sweeper = LinkSweeper(store: store, deleter: spy, currentUserId: { "u1" }, defaultsSuite: suite.name, session: Self.stubbedSession(), hostResolver: { _ in ["93.184.216.34"] })
        await sweeper.runOneCycle()

        #expect(spy.deleted == ["dead2"])
        let all = await store.getAllBookmarksDirect()
        #expect(all.contains { $0.id == "dead2" }, "the sweeper must leave removal (and change notification) to the deleter")
    }

    // MARK: Sweep rules (curation, host policy, redirects, rotation)

    private func curated(_ id: String, notes: String? = nil, favorite: Bool = false,
                         saved: Bool = false, spaceId: String? = nil) -> Bookmark {
        Bookmark(id: id, text: "text \(id)", createdAt: 1_700_000_000_000, userId: uid,
                 url: "https://example.com/\(id)", isFavorite: favorite, isSavedForLater: saved,
                 spaceId: spaceId, notes: notes)
    }


    @Test("Manual and curated rows are never probed or deleted")
    func curatedAndManualRowsAreProtected() async throws {
        let store = try makeStore()
        let suite = TestDefaultsSuite()
        // Favourites, notes, Spaces, read-later, and manual_ ids of the signed-in user (u1).
        try await store.insertBookmarks([
            curated("manual_abc"),
            curated("2001", notes: "remember this"),
            curated("2002", favorite: true),
            curated("2003", saved: true),
            curated("2004", spaceId: "space_1"),
        ])
        let log = RequestLog()
        StubURLProtocol.handler = { request in log.record(request); return .status(404) }
        defer { StubURLProtocol.handler = nil }

        let mirror = MirrorSpy(store: store)
        let sweeper = LinkSweeper(store: store, deleter: mirror, currentUserId: { "u1" }, defaultsSuite: suite.name,
                                  session: Self.stubbedSession(), interRequestDelayMs: 0, hostResolver: { _ in ["93.184.216.34"] })
        await sweeper.runOneCycle()

        let all = await store.getAllBookmarksDirect()
        #expect(Set(all.map(\.id)) == ["manual_abc", "2001", "2002", "2003", "2004"])
        #expect(mirror.deleted.isEmpty)
        #expect(log.entries.isEmpty, "curated rows must not be probed: \(log.entries)")
    }

    @Test("Blank notes and an empty Space id do not count as curation")
    func blankCurationFieldsAreNotCuration() async throws {
        let store = try makeStore()
        let suite = TestDefaultsSuite()
        try await store.insertBookmarks([curated("3001", notes: "   "), curated("3002", spaceId: "")])
        StubURLProtocol.handler = { _ in .status(404) }
        defer { StubURLProtocol.handler = nil }

        let mirror = MirrorSpy(store: store)
        let sweeper = LinkSweeper(store: store, deleter: mirror, currentUserId: { "u1" }, defaultsSuite: suite.name,
                                  session: Self.stubbedSession(), interRequestDelayMs: 0, hostResolver: { _ in ["93.184.216.34"] })
        await sweeper.runOneCycle()

        #expect(Set(mirror.deleted) == ["3001", "3002"])
    }

    @Test("A note of only non-breaking space is content, not blank: the row is never probed or deleted")
    func nonBreakingSpaceNoteIsCuration() async throws {
        let store = try makeStore()
        let suite = TestDefaultsSuite()
        try await store.insertBookmarks([
            curated("9001", notes: "\u{00A0}"), curated("9002", notes: " \t"), curated("9003", spaceId: "\u{2003}"),
        ])
        let log = RequestLog()
        StubURLProtocol.handler = { request in log.record(request); return .status(404) }
        defer { StubURLProtocol.handler = nil }

        let mirror = MirrorSpy(store: store)
        let sweeper = LinkSweeper(store: store, deleter: mirror, currentUserId: { "u1" }, defaultsSuite: suite.name,
                                  session: Self.stubbedSession(), interRequestDelayMs: 0, hostResolver: { _ in ["93.184.216.34"] })
        await sweeper.runOneCycle()

        // Android's SWEEPABLE_ROW_SQL trims only space, tab, LF, VT, FF, CR.
        #expect(mirror.deleted == ["9002"])
        #expect(!log.entries.contains { $0.contains("9001") || $0.contains("9003") }, "curated rows are not probed")
    }

    @Test("Loopback, LAN, link-local, .local and non-http(s) URLs are never requested")
    func nonPublicHostsAreNeverRequested() async throws {
        let store = try makeStore()
        let suite = TestDefaultsSuite()
        let blocked = [
            "http://127.0.0.1/a", "http://localhost/a", "http://192.168.1.5/x", "http://10.0.0.2/x",
            "http://169.254.169.254/latest", "http://printer.local/x", "http://[fd00::1]/x",
            "http://[::1]/x", "ftp://example.com/x", "http://2130706433/x",
        ]
        var rows = blocked.enumerated().map { index, url in bookmark("n\(index)", url: url) }
        rows.append(bookmark("pub1", url: "https://example.com/pub1"))
        try await store.insertBookmarks(rows)
        let log = RequestLog()
        StubURLProtocol.handler = { request in log.record(request); return .status(404) }
        defer { StubURLProtocol.handler = nil }

        let mirror = MirrorSpy(store: store)
        let sweeper = LinkSweeper(store: store, deleter: mirror, currentUserId: { "u1" }, defaultsSuite: suite.name,
                                  session: Self.stubbedSession(), interRequestDelayMs: 0, hostResolver: { _ in ["93.184.216.34"] })
        await sweeper.runOneCycle()

        #expect(mirror.deleted == ["pub1"], "only the public link was checked and deleted")
        #expect(Set(log.entries.map { $0.components(separatedBy: " ")[1] }) == ["https://example.com/pub1"])
    }

    @Test("A redirect into a non-public host is not followed, so its 404 cannot condemn the bookmark")
    func redirectIntoPrivateHostKeepsBookmark() async throws {
        let store = try makeStore()
        let suite = TestDefaultsSuite()
        try await store.insertBookmarks([bookmark("r1", url: "https://example.com/moved")])
        let log = RequestLog()
        StubURLProtocol.handler = { request in
            log.record(request)
            if request.url?.host == "example.com" {
                return .redirect(URL(string: "http://192.168.1.1/admin")!)
            }
            return .status(404)
        }
        defer { StubURLProtocol.handler = nil }

        let mirror = MirrorSpy(store: store)
        let sweeper = LinkSweeper(store: store, deleter: mirror, currentUserId: { "u1" }, defaultsSuite: suite.name,
                                  session: Self.stubbedSession(), interRequestDelayMs: 0, hostResolver: { _ in ["93.184.216.34"] })
        await sweeper.runOneCycle()

        #expect(mirror.deleted.isEmpty)
        #expect(!log.entries.contains { $0.contains("192.168.1.1") }, "private hop was requested: \(log.entries)")
    }

    // MARK: Edits made while a cycle is running (the batch is chosen minutes before the delete)

    /// Runs one cycle in which the first request for `id` first applies `edit` to the stored row
    /// and then answers 404 — the user changing the row while the sweeper is mid-probe.
    private func sweepWhileEditing(
        _ rows: [Bookmark], id: String, edit: @escaping @Sendable (BookmarkStore) async throws -> Void
    ) async throws -> (store: BookmarkStore, mirror: MirrorSpy) {
        let store = try makeStore()
        let suite = TestDefaultsSuite()
        try await store.insertBookmarks(rows)
        let fired = OSAllocatedUnfairLock(initialState: false)
        StubURLProtocol.handler = { request in
            if request.url?.path == "/\(id)", fired.withLock({ let was = $0; $0 = true; return !was }) {
                let done = DispatchSemaphore(value: 0)
                Task {
                    do { try await edit(store) } catch { Issue.record(error, "the mid-cycle edit itself failed") }
                    done.signal()
                }
                done.wait()
            }
            return .status(404)
        }
        defer { StubURLProtocol.handler = nil }

        let mirror = MirrorSpy(store: store)
        let sweeper = LinkSweeper(store: store, deleter: mirror, currentUserId: { "u1" }, defaultsSuite: suite.name,
                                  session: Self.stubbedSession(), interRequestDelayMs: 0, hostResolver: { _ in ["93.184.216.34"] })
        await sweeper.runOneCycle()
        return (store, mirror)
    }

    @Test("A row starred while the cycle runs survives and is not deleted")
    func rowFavouritedMidCycleSurvives() async throws {
        let (store, mirror) = try await sweepWhileEditing([bookmark("e1", url: "https://example.com/e1")], id: "e1") {
            try await $0.updateFavorite(id: "e1", isFavorite: true)
        }
        #expect(await store.getAllBookmarksDirect().map(\.id) == ["e1"])
        #expect(mirror.deleted.isEmpty)
    }

    @Test("A row given a note, saved for later or filed while the cycle runs survives")
    func rowCuratedMidCycleSurvives() async throws {
        let notes = try await sweepWhileEditing([bookmark("e2", url: "https://example.com/e2")], id: "e2") {
            try await $0.updateNotes(id: "e2", notes: "keep this")
        }
        let saved = try await sweepWhileEditing([bookmark("e3", url: "https://example.com/e3")], id: "e3") {
            try await $0.updateSavedForLater(id: "e3", isSavedForLater: true)
        }
        let filed = try await sweepWhileEditing([bookmark("e4", url: "https://example.com/e4")], id: "e4") {
            try await $0.updateSpaceForIds(ids: ["e4"], spaceId: "space_1")
        }
        #expect(notes.mirror.deleted.isEmpty && saved.mirror.deleted.isEmpty && filed.mirror.deleted.isEmpty)
        #expect(await notes.store.getAllBookmarksDirect().count == 1)
        #expect(await saved.store.getAllBookmarksDirect().count == 1)
        #expect(await filed.store.getAllBookmarksDirect().count == 1)
    }

    @Test("A row whose URL changed while the cycle runs is not deleted")
    func rowUrlChangedMidCycleSurvives() async throws {
        let (store, mirror) = try await sweepWhileEditing([bookmark("e5", url: "https://example.com/e5")], id: "e5") {
            try await $0.insertBookmarks([Bookmark(id: "e5", text: "text e5", createdAt: 1_700_000_000_000,
                                               userId: "u1", url: "https://example.com/other")])
        }
        #expect(await store.getAllBookmarksDirect().map(\.id) == ["e5"])
        #expect(mirror.deleted.isEmpty)
    }

    @Test("A row that vanished while the cycle runs is not deleted again")
    func rowRemovedMidCycleIsNotDeletedAgain() async throws {
        let (_, mirror) = try await sweepWhileEditing([bookmark("e6", url: "https://example.com/e6")], id: "e6") {
            try await $0.deleteBookmarks(ids: ["e6"])
        }
        #expect(mirror.deleted.isEmpty)
    }

    @Test("Malformed, blank and missing URLs are skipped without stopping the sweep")
    func malformedUrlsAreSkipped() async throws {
        let store = try makeStore()
        let suite = TestDefaultsSuite()
        try await store.insertBookmarks([
            bookmark("m1", url: "not a url"), bookmark("m2", url: "http://[bad"),
            bookmark("m3", url: nil), bookmark("m4", url: "   "),
            bookmark("m5", url: "https://example.com/m5"),
        ])
        StubURLProtocol.handler = { _ in .status(404) }
        defer { StubURLProtocol.handler = nil }

        let mirror = MirrorSpy(store: store)
        let sweeper = LinkSweeper(store: store, deleter: mirror, currentUserId: { "u1" }, defaultsSuite: suite.name,
                                  session: Self.stubbedSession(), interRequestDelayMs: 0, hostResolver: { _ in ["93.184.216.34"] })
        await sweeper.runOneCycle()

        #expect(mirror.deleted == ["m5"])
    }

    @Test("An empty library is a no-op")
    func emptyLibraryIsNoOp() async throws {
        let store = try makeStore()
        let suite = TestDefaultsSuite()
        let log = RequestLog()
        StubURLProtocol.handler = { request in log.record(request); return .status(404) }
        defer { StubURLProtocol.handler = nil }

        let sweeper = LinkSweeper(store: store, deleter: MirrorSpy(), currentUserId: { "u1" }, defaultsSuite: suite.name,
                                  session: Self.stubbedSession(), interRequestDelayMs: 0, hostResolver: { _ in ["93.184.216.34"] })
        await sweeper.runOneCycle()

        #expect(log.entries.isEmpty)
    }

    @Test("Successive cycles rotate through the whole library, even across sweeper instances")
    func rotationCoversWholeLibrary() async throws {
        let store = try makeStore()
        let suite = TestDefaultsSuite()
        let ids = (0..<120).map { String(format: "9%03d", $0) }
        try await store.insertBookmarks(ids.map { bookmark($0, url: "https://example.com/\($0)") })
        let log = RequestLog()
        StubURLProtocol.handler = { request in log.record(request); return .status(200) }
        defer { StubURLProtocol.handler = nil }

        func cycle() async -> Set<String> {
            log.reset()
            let sweeper = LinkSweeper(store: store, deleter: MirrorSpy(), currentUserId: { "u1" }, defaultsSuite: suite.name,
                                      session: Self.stubbedSession(), interRequestDelayMs: 0, hostResolver: { _ in ["93.184.216.34"] })
            await sweeper.runOneCycle()
            return Set(log.entries.map { String($0.split(separator: "/").last ?? "") })
        }

        let first = await cycle()
        let second = await cycle()
        let third = await cycle()

        #expect(first.count == 50)
        #expect(second.count == 50)
        #expect(first.isDisjoint(with: second), "cycle 2 must move on from cycle 1")
        #expect(first.union(second).union(third) == Set(ids), "three cycles must have visited every row")
    }

    @Test("Rotation resumes correctly when the cursor row was deleted")
    func rotationSurvivesDeletedCursorRow() async throws {
        let store = try makeStore()
        let suite = TestDefaultsSuite()
        try await store.insertBookmarks(["8001", "8002", "8003"].map { bookmark($0, url: "https://example.com/\($0)") })
        let log = RequestLog()
        StubURLProtocol.handler = { request in
            log.record(request)
            return request.url?.path == "/8002" ? .status(404) : .status(200)
        }
        defer { StubURLProtocol.handler = nil }

        let mirror = MirrorSpy(store: store)
        func cycle() async {
            let sweeper = LinkSweeper(store: store, deleter: mirror, currentUserId: { "u1" }, defaultsSuite: suite.name,
                                      session: Self.stubbedSession(), maxChecksPerCycle: 2, interRequestDelayMs: 0, hostResolver: { _ in ["93.184.216.34"] })
            await sweeper.runOneCycle()
        }

        await cycle() // checks 8001, 8002 (deleted); cursor points at the deleted row
        log.reset()
        await cycle()

        let heads = log.entries.filter { $0.hasPrefix("HEAD") }.map { $0.components(separatedBy: "/").last ?? "" }
        #expect(heads == ["8003", "8001"], "resumes after the deleted row, then wraps: \(heads)")
    }

    @Test("Dead-link delete evicts the bookmark's vector from the shared VectorIndex")
    func deadLinkDeleteEvictsVectorIndex() async throws {
        let store = try makeStore()
        try await store.insertBookmarks([
            bookmark("dead1", url: "https://example.com/gone"),
            bookmark("live1", url: nil),
        ])
        try await store.updateEmbeddings(updates: [
            ("dead1", VectorSearch.floatArrayToData([1, 0])),
            ("live1", VectorSearch.floatArrayToData([0.8, 0.6])),
        ])
        let index = VectorIndex(store: store, observeMemoryPressure: false)
        // Hydrate the index before the sweep, as a prior semantic search would.
        let before = try await index.topK(userId: uid, query: [1, 0], minSimilarity: 0)
        #expect(Set(before) == ["dead1", "live1"])

        StubURLProtocol.handler = { _ in .status(404) }
        defer { StubURLProtocol.handler = nil }

        // The sweeper deletes through the repository, which owns the eviction.
        let http = HTTPClient()
        let baseURL = URL(string: "https://mock.test/")!
        let repository = BookmarkRepositoryImpl(
            api: XBookmarksApiClient(http: http, baseURL: baseURL),
            store: store,
            spaceStore: SpaceStore(modelContainer: store.modelContainer),
            tokenStore: TokenStore(service: "com.curio.hardening." + UUID().uuidString),
            firebaseSyncManager: NoOpBookmarkCloudMirror(),
            authApi: XAuthApiClient(http: http, baseURL: baseURL),
            vectorIndex: index
        )
        let suite = TestDefaultsSuite()
        let sweeper = LinkSweeper(
            store: store,
            deleter: RepositoryDeleter(repository: repository),
            currentUserId: { "u1" },
            defaultsSuite: suite.name,
            session: Self.stubbedSession(),
            hostResolver: { _ in ["93.184.216.34"] }
        )
        await sweeper.runOneCycle()

        let after = try await index.topK(userId: uid, query: [1, 0], minSimilarity: 0)
        #expect(after == ["live1"], "deleted bookmark's vector must not stay in the in-memory index")
        let remaining = await index.loadedCount(userId: uid)
        #expect(remaining == 1)
    }

    @Test("Transport failure keeps the bookmark")
    func transportFailureKeepsBookmark() async throws {
        let store = try makeStore()
        try await store.insertBookmarks([bookmark("offline1", url: "https://example.com/offline")])
        StubURLProtocol.handler = { _ in .fail(URLError(.notConnectedToInternet)) }
        defer { StubURLProtocol.handler = nil }

        let suite = TestDefaultsSuite()
        let mirror = MirrorSpy()
        let sweeper = LinkSweeper(store: store, deleter: mirror, currentUserId: { "u1" }, defaultsSuite: suite.name, session: Self.stubbedSession(), hostResolver: { _ in ["93.184.216.34"] })
        await sweeper.runOneCycle()

        let all = await store.getAllBookmarksDirect()
        #expect(all.contains { $0.id == "offline1" }, "transient errors are not deletions")
        #expect(mirror.deleted.isEmpty)
    }

    @Test("Account B signed in does not delete account A's confirmed-dead bookmark")
    func otherAccountIsNotSwept() async throws {
        let store = try makeStore()
        try await store.insertBookmarks([
            bookmark("a-dead", url: "https://example.com/a-dead"),
            bookmark("b-dead", url: "https://example.com/b-dead", userId: "uB"),
        ])
        StubURLProtocol.handler = { _ in .status(404) }
        defer { StubURLProtocol.handler = nil }

        let suite = TestDefaultsSuite()
        let mirror = MirrorSpy(store: store)
        let sweeper = LinkSweeper(store: store, deleter: mirror, currentUserId: { "uB" }, defaultsSuite: suite.name,
                                  session: Self.stubbedSession(), interRequestDelayMs: 0, hostResolver: { _ in ["93.184.216.34"] })
        await sweeper.runOneCycle()

        #expect(await store.getBookmarkById(id: "a-dead") != nil, "A's bookmark must survive B's sweep")
        #expect(mirror.deleted == ["b-dead"])
        #expect(!mirror.calls.contains { $0.id == "a-dead" }, "the deleter must not be called for A's id")
        #expect(mirror.calls.allSatisfy { $0.userId == "uB" })
    }

    @Test("Signed out (nil, empty, or whitespace) deletes nothing and writes no cursor")
    func signedOutSweepsNobody() async throws {
        for signedOut in [nil as String?, "", " \n\u{00A0}"] {
            let store = try makeStore()
            try await store.insertBookmarks([bookmark("dead-so", url: "https://example.com/dead-so")])
            let log = RequestLog()
            StubURLProtocol.handler = { request in log.record(request); return .status(404) }
            defer { StubURLProtocol.handler = nil }

            let suite = TestDefaultsSuite()
            let mirror = MirrorSpy(store: store)
            let providerValue = signedOut
            let sweeper = LinkSweeper(
                store: store, deleter: mirror, currentUserId: { providerValue }, defaultsSuite: suite.name,
                session: Self.stubbedSession(), interRequestDelayMs: 0, hostResolver: { _ in ["93.184.216.34"] }
            )
            await sweeper.runOneCycle()

            #expect(await store.getBookmarkById(id: "dead-so") != nil)
            #expect(mirror.deleted.isEmpty)
            #expect(mirror.calls.isEmpty, "signed out must not ask the deleter to remove anything")
            #expect(log.entries.isEmpty, "signed out must not probe")
            let domain = UserDefaults(suiteName: suite.name)?.persistentDomain(forName: suite.name) ?? [:]
            let cursorKeys = domain.keys.filter { $0.hasPrefix("curio.sweeper") }
            #expect(cursorKeys.isEmpty, "wrote \(cursorKeys) for \(String(describing: signedOut))")
        }
    }

    @Test("A's cursor and the legacy device-wide key do not skip B's row")
    func anotherAccountsCursorDoesNotSkipThisUser() async throws {
        let store = try makeStore()
        let suite = TestDefaultsSuite()
        try await store.insertBookmarks([
            bookmark("b-halfway", url: "https://example.com/b-halfway"),
            bookmark("b-early", url: "https://example.com/b-early", userId: "uB"),
            bookmark("b-late", url: "https://example.com/b-late", userId: "uB"),
        ])
        let log = RequestLog()
        StubURLProtocol.handler = { request in log.record(request); return .status(200) }
        defer { StubURLProtocol.handler = nil }

        let mirror = MirrorSpy()
        let asA = LinkSweeper(store: store, deleter: mirror, currentUserId: { "u1" }, defaultsSuite: suite.name,
                              session: Self.stubbedSession(), maxChecksPerCycle: 1, interRequestDelayMs: 0, hostResolver: { _ in ["93.184.216.34"] })
        await asA.runOneCycle()
        let defaults = UserDefaults(suiteName: suite.name)
        #expect(defaults?.string(forKey: "curio.sweeper.cursor.v2.u1") == "b-halfway")

        // A's cursor sits between B's ids, and the legacy key names B's first row. Either one,
        // if honored, would start B on b-late.
        defaults?.set("b-early", forKey: "curio.sweeper.cursor")
        log.reset()
        let asB = LinkSweeper(store: store, deleter: MirrorSpy(), currentUserId: { "uB" }, defaultsSuite: suite.name,
                              session: Self.stubbedSession(), maxChecksPerCycle: 1, interRequestDelayMs: 0, hostResolver: { _ in ["93.184.216.34"] })
        await asB.runOneCycle()

        let heads = log.entries.filter { $0.hasPrefix("HEAD") }.map { $0.components(separatedBy: "/").last ?? "" }
        #expect(heads == ["b-early"], "B starts at its own first row, not after A's cursor: \(heads)")
        #expect(defaults?.string(forKey: "curio.sweeper.cursor") == "b-early", "the legacy key is left untouched")
        #expect(defaults?.string(forKey: "curio.sweeper.cursor.v2.u1") == "b-halfway", "A's cursor is not rewritten")
        #expect(defaults?.string(forKey: "curio.sweeper.cursor.v2.uB") == "b-early")
    }

    @Test("A cycle that started as A keeps deleting as A if the provider then switches")
    func cycleDoesNotSwitchAccountsMidRun() async throws {
        let store = try makeStore()
        try await store.insertBookmarks([
            bookmark("a-dead", url: "https://example.com/a-dead"),
            bookmark("b-dead", url: "https://example.com/b-dead", userId: "uB"),
        ])
        StubURLProtocol.handler = { _ in .status(404) }
        defer { StubURLProtocol.handler = nil }

        let reads = OSAllocatedUnfairLock(initialState: 0)
        let suite = TestDefaultsSuite()
        let mirror = MirrorSpy(store: store)
        let sweeper = LinkSweeper(
            store: store, deleter: mirror,
            currentUserId: {
                reads.withLock { n in
                    n += 1
                    return n == 1 ? "u1" : "uB"
                }
            },
            defaultsSuite: suite.name, session: Self.stubbedSession(), interRequestDelayMs: 0, hostResolver: { _ in ["93.184.216.34"] }
        )
        await sweeper.runOneCycle()

        #expect(reads.withLock { $0 } == 1, "the signed-in id is read once per cycle")
        #expect(mirror.deleted == ["a-dead"])
        #expect(mirror.calls.allSatisfy { $0.userId == "u1" })
        #expect(await store.getBookmarkById(id: "b-dead") != nil)
    }

    @Test("A padded token deletes the exact stored user and not a trailing-space or other user")
    func paddedTokenDeletesOnlyTheExactStoredUser() async throws {
        for token in [" alice", "alice ", "\talice\n", "alice\u{00A0}"] {
            let store = try makeStore()
            try await store.insertBookmarks([
                bookmark("exact", url: "https://example.com/exact", userId: "alice"),
                bookmark("trail", url: "https://example.com/trail", userId: "alice "),
                bookmark("bob", url: "https://example.com/bob", userId: "bob"),
            ])
            let log = RequestLog()
            StubURLProtocol.handler = { request in log.record(request); return .status(404) }
            defer { StubURLProtocol.handler = nil }

            let suite = TestDefaultsSuite()
            let mirror = MirrorSpy(store: store)
            let provided = token
            let sweeper = LinkSweeper(
                store: store, deleter: mirror, currentUserId: { provided }, defaultsSuite: suite.name,
                session: Self.stubbedSession(), interRequestDelayMs: 0, hostResolver: { _ in ["93.184.216.34"] }
            )
            await sweeper.runOneCycle()

            #expect(mirror.deleted == ["exact"], "token \(token.debugDescription)")
            #expect(described(mirror.calls) == ["exact=alice"], "deleter must see the trimmed id, not \(token.debugDescription)")
            #expect(await store.getBookmarkById(id: "trail") != nil)
            #expect(await store.getBookmarkById(id: "bob") != nil)
            #expect(log.entries.allSatisfy { $0.contains("https://example.com/exact") }, "probed \(log.entries)")
            #expect(log.entries.contains { $0.hasPrefix("HEAD ") })
            let defaults = UserDefaults(suiteName: suite.name)
            #expect(defaults?.string(forKey: "curio.sweeper.cursor.v2.alice") == "exact")
            let keys = defaults?.persistentDomain(forName: suite.name)?.keys.map { $0 } ?? []
            #expect(!keys.contains("curio.sweeper.cursor"))
            #expect(!keys.contains { $0.contains(" ") || $0.contains("\u{00A0}") }, "cursor key kept the raw token: \(keys)")
        }
    }

    @Test("A leading-space stored userId survives both the trimmed id and the padded token")
    func leadingSpaceStoredUserIdSurvivesEitherProvider() async throws {
        let store = try makeStore()
        try await store.insertBookmarks([
            bookmark("lead", url: "https://example.com/lead", userId: " alice"),
            bookmark("exact", url: "https://example.com/exact", userId: "alice"),
            bookmark("bob", url: "https://example.com/bob", userId: "bob"),
        ])
        let log = RequestLog()
        StubURLProtocol.handler = { request in log.record(request); return .status(404) }
        defer { StubURLProtocol.handler = nil }
        let suite = TestDefaultsSuite()

        let asExact = MirrorSpy(store: store)
        let exactSweeper = LinkSweeper(
            store: store, deleter: asExact, currentUserId: { "alice" }, defaultsSuite: suite.name,
            session: Self.stubbedSession(), interRequestDelayMs: 0, hostResolver: { _ in ["93.184.216.34"] }
        )
        await exactSweeper.runOneCycle()
        #expect(asExact.deleted == ["exact"])
        #expect(await store.getBookmarkById(id: "lead") != nil)
        #expect(!log.entries.contains { $0.contains("https://example.com/lead") })
        #expect(!log.entries.contains { $0.contains("https://example.com/bob") })

        // A new dead row for the exact id: the padded token must trim to "alice" and delete it,
        // without selecting the row whose stored userId still has the leading space.
        try await store.insertBookmarks([
            bookmark("exact-2", url: "https://example.com/exact-2", userId: "alice"),
        ])
        log.reset()
        let asPadded = MirrorSpy(store: store)
        let paddedSweeper = LinkSweeper(
            store: store, deleter: asPadded, currentUserId: { " alice" }, defaultsSuite: suite.name,
            session: Self.stubbedSession(), interRequestDelayMs: 0, hostResolver: { _ in ["93.184.216.34"] }
        )
        await paddedSweeper.runOneCycle()

        #expect(asPadded.deleted == ["exact-2"])
        #expect(described(asPadded.calls) == ["exact-2=alice"])
        #expect(await store.getBookmarkById(id: "lead") != nil, "stored userId is not trimmed")
        #expect(await store.getBookmarkById(id: "bob") != nil)
        #expect(log.entries.allSatisfy { $0.contains("https://example.com/exact-2") }, "probed \(log.entries)")
        #expect(!log.entries.contains { $0.contains("https://example.com/lead") })
    }

    @Test("Prefix ids, quotes, percent, and the legacy cursor name do not share a cursor or a row")
    func prefixAndMetacharacterUserIdsStayIsolated() async throws {
        let store = try makeStore()
        let suite = TestDefaultsSuite()
        let defaults = UserDefaults(suiteName: suite.name)
        defaults?.set("sentinel", forKey: "curio.sweeper.cursor")
        // The later id is swept first. A shared cursor would then sit past the other user's only row.
        let rows: [(userId: String, id: String)] = [
            ("a", "z-a"), ("ab", "m-ab"), ("u", "z-u"), ("u.extra", "m-ue"),
            ("'", "odd-quote"), ("%", "odd-pct"), ("curio.sweeper.cursor", "odd-legacy"),
            ("u1", "victim-u1"),
        ]
        try await store.insertBookmarks(rows.map {
            bookmark($0.id, url: "https://example.com/\($0.id)", userId: $0.userId)
        })
        let log = RequestLog()
        StubURLProtocol.handler = { request in log.record(request); return .status(404) }
        defer { StubURLProtocol.handler = nil }

        func sweep(_ userId: String) async -> MirrorSpy {
            log.reset()
            let mirror = MirrorSpy(store: store)
            let sweeper = LinkSweeper(
                store: store, deleter: mirror, currentUserId: { userId }, defaultsSuite: suite.name,
                session: Self.stubbedSession(), interRequestDelayMs: 0, hostResolver: { _ in ["93.184.216.34"] }
            )
            await sweeper.runOneCycle()
            return mirror
        }

        let sweptA = await sweep("a")
        #expect(sweptA.deleted == ["z-a"])
        #expect(sweptA.calls.allSatisfy { $0.userId == "a" })
        #expect(await store.getBookmarkById(id: "m-ab") != nil, "a must not delete ab")
        #expect(await store.getBookmarkById(id: "victim-u1") != nil)
        #expect(log.entries.contains { $0 == "HEAD https://example.com/z-a" })
        #expect(log.entries.allSatisfy { $0.hasSuffix("https://example.com/z-a") })
        #expect(defaults?.string(forKey: "curio.sweeper.cursor.v2.a") == "z-a")
        #expect(defaults?.string(forKey: "curio.sweeper.cursor.v2.ab") == nil)

        let sweptAB = await sweep("ab")
        #expect(sweptAB.deleted == ["m-ab"], "ab must not resume from a's cursor")
        #expect(defaults?.string(forKey: "curio.sweeper.cursor.v2.a") == "z-a")
        #expect(defaults?.string(forKey: "curio.sweeper.cursor.v2.ab") == "m-ab")
        #expect(log.entries.contains { $0 == "HEAD https://example.com/m-ab" })

        let sweptU = await sweep("u")
        #expect(sweptU.deleted == ["z-u"])
        #expect(await store.getBookmarkById(id: "m-ue") != nil, "u must not delete u.extra")
        #expect(defaults?.string(forKey: "curio.sweeper.cursor.v2.u") == "z-u")

        let sweptExtra = await sweep("u.extra")
        #expect(sweptExtra.deleted == ["m-ue"], "u.extra must not resume from u's cursor")
        #expect(defaults?.string(forKey: "curio.sweeper.cursor.v2.u") == "z-u")
        #expect(defaults?.string(forKey: "curio.sweeper.cursor.v2.u.extra") == "m-ue")

        for userId in ["'", "%", "curio.sweeper.cursor"] {
            let id = rows.first { $0.userId == userId }!.id
            let mirror = await sweep(userId)
            #expect(mirror.deleted == [id], "\(userId) deleted \(mirror.deleted)")
            #expect(described(mirror.calls) == ["\(id)=\(userId)"])
            #expect(await store.getBookmarkById(id: "victim-u1") != nil, "\(userId) deleted u1")
            #expect(!log.entries.contains { $0.contains("victim-u1") }, "\(userId) probed u1: \(log.entries)")
            #expect(defaults?.string(forKey: "curio.sweeper.cursor.v2.\(userId)") == id)
        }

        #expect(defaults?.string(forKey: "curio.sweeper.cursor") == "sentinel")
        #expect(await store.getBookmarkById(id: "victim-u1") != nil)
        let cursorKeys = Set((defaults?.persistentDomain(forName: suite.name) ?? [:]).keys.filter {
            $0.hasPrefix("curio.sweeper")
        })
        #expect(cursorKeys == [
            "curio.sweeper.cursor",
            "curio.sweeper.cursor.v2.a",
            "curio.sweeper.cursor.v2.ab",
            "curio.sweeper.cursor.v2.u",
            "curio.sweeper.cursor.v2.u.extra",
            "curio.sweeper.cursor.v2.'",
            "curio.sweeper.cursor.v2.%",
            "curio.sweeper.cursor.v2.curio.sweeper.cursor",
        ])
    }

    /// U+200B is outside `CharacterSet.contains` on iOS, but `trimmingCharacters` may still drop a
    /// string of only that scalar. Either way another user's row is not probed or deleted. When
    /// trim leaves the id, only the row stored as that exact id goes.
    @Test("A zero-width-space-only id does not sweep anyone else")
    func zeroWidthSpaceOnlyIdDoesNotSweepAnyoneElse() async throws {
        let zwsp = "\u{200B}"
        let scalar = zwsp.unicodeScalars.first!
        let inSet = CharacterSet.whitespacesAndNewlines.contains(scalar)
        let trimmedEmpty = zwsp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let store = try makeStore()
        try await store.insertBookmarks([
            bookmark("zw", url: "https://example.com/zw", userId: zwsp),
            bookmark("alice", url: "https://example.com/alice", userId: "alice"),
        ])
        let log = RequestLog()
        StubURLProtocol.handler = { request in log.record(request); return .status(404) }
        defer { StubURLProtocol.handler = nil }

        let suite = TestDefaultsSuite()
        let mirror = MirrorSpy(store: store)
        let sweeper = LinkSweeper(
            store: store, deleter: mirror, currentUserId: { zwsp }, defaultsSuite: suite.name,
            session: Self.stubbedSession(), interRequestDelayMs: 0, hostResolver: { _ in ["93.184.216.34"] }
        )
        await sweeper.runOneCycle()

        #expect(await store.getBookmarkById(id: "alice") != nil)
        #expect(!log.entries.contains { $0.contains("https://example.com/alice") })
        #expect(!mirror.calls.contains { $0.userId == "alice" || $0.id == "alice" })
        #expect(UserDefaults(suiteName: suite.name)?.string(forKey: "curio.sweeper.cursor") == nil)
        if trimmedEmpty || inSet {
            #expect(mirror.deleted.isEmpty, "inSet=\(inSet) trimmedEmpty=\(trimmedEmpty)")
            #expect(mirror.calls.isEmpty)
            #expect(log.entries.isEmpty)
            #expect(await store.getBookmarkById(id: "zw") != nil)
        } else {
            #expect(mirror.deleted == ["zw"], "inSet=\(inSet) trimmedEmpty=\(trimmedEmpty)")
            #expect(described(mirror.calls) == ["zw=\(zwsp)"])
            #expect(log.entries.allSatisfy { $0.contains("https://example.com/zw") })
            #expect(log.entries.contains { $0.hasPrefix("HEAD ") })
            #expect(UserDefaults(suiteName: suite.name)?.string(forKey: "curio.sweeper.cursor.v2.\(zwsp)") == "zw")
        }
    }

    @Test("isStopped after the first probed row leaves the rest of this user and the other user")
    func isStoppedAfterTheFirstProbeLeavesTheRest() async throws {
        let store = try makeStore()
        try await store.insertBookmarks([
            bookmark("s-first", url: "https://example.com/s-first"),
            bookmark("s-second", url: "https://example.com/s-second"),
            bookmark("s-other", url: "https://example.com/s-other", userId: "uB"),
        ])
        let heads = OSAllocatedUnfairLock(initialState: 0)
        let log = RequestLog()
        StubURLProtocol.handler = { request in
            log.record(request)
            if request.httpMethod == "HEAD" { heads.withLock { $0 += 1 } }
            return .status(404)
        }
        defer { StubURLProtocol.handler = nil }

        let suite = TestDefaultsSuite()
        let mirror = MirrorSpy(store: store)
        let sweeper = LinkSweeper(
            store: store, deleter: mirror, currentUserId: { "u1" }, defaultsSuite: suite.name,
            session: Self.stubbedSession(), interRequestDelayMs: 0, hostResolver: { _ in ["93.184.216.34"] }
        )
        await sweeper.runOneCycle(isStopped: { heads.withLock { $0 >= 1 } })

        #expect(mirror.deleted == ["s-first"])
        #expect(described(mirror.calls) == ["s-first=u1"])
        #expect(await store.getBookmarkById(id: "s-second") != nil)
        #expect(await store.getBookmarkById(id: "s-other") != nil)
        #expect(log.entries.allSatisfy { $0.contains("https://example.com/s-first") }, "probed \(log.entries)")
        #expect(!log.entries.contains { $0.contains("s-second") || $0.contains("s-other") })
    }

    @Test(.timeLimit(.minutes(1)))
    func overlappingSweepersOnOneDefaultsSuiteDeleteOnlyTheirOwnRows() async throws {
        let store = try makeStore()
        let suite = TestDefaultsSuite()
        UserDefaults(suiteName: suite.name)?.set("sentinel", forKey: "curio.sweeper.cursor")
        try await store.insertBookmarks([
            bookmark("ov-alice", url: "https://example.com/ov-alice", userId: "alice"),
            bookmark("ov-bob", url: "https://example.com/ov-bob", userId: "bob"),
            bookmark("ov-carol", url: "https://example.com/ov-carol", userId: "carol"),
        ])
        let log = RequestLog()
        StubURLProtocol.handler = { request in log.record(request); return .status(404) }
        defer { StubURLProtocol.handler = nil }

        let mirrorA = MirrorSpy(store: store)
        let mirrorB = MirrorSpy(store: store)
        let sweeperA = LinkSweeper(
            store: store, deleter: mirrorA, currentUserId: { "alice" }, defaultsSuite: suite.name,
            session: Self.stubbedSession(), interRequestDelayMs: 0, hostResolver: { _ in ["93.184.216.34"] }
        )
        let sweeperB = LinkSweeper(
            store: store, deleter: mirrorB, currentUserId: { "bob" }, defaultsSuite: suite.name,
            session: Self.stubbedSession(), interRequestDelayMs: 0, hostResolver: { _ in ["93.184.216.34"] }
        )
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await sweeperA.runOneCycle() }
            group.addTask { await sweeperB.runOneCycle() }
        }

        #expect(Set(mirrorA.deleted) == ["ov-alice"])
        #expect(mirrorA.calls.allSatisfy { $0.userId == "alice" && $0.id == "ov-alice" })
        #expect(Set(mirrorB.deleted) == ["ov-bob"])
        #expect(mirrorB.calls.allSatisfy { $0.userId == "bob" && $0.id == "ov-bob" })
        #expect(await store.getBookmarkById(id: "ov-carol") != nil)
        #expect(await store.getBookmarkById(id: "ov-alice") == nil)
        #expect(await store.getBookmarkById(id: "ov-bob") == nil)
        let urls = Set(log.entries.map { $0.split(separator: " ", maxSplits: 1).last.map(String.init) ?? "" })
        #expect(urls == ["https://example.com/ov-alice", "https://example.com/ov-bob"])
        let defaults = UserDefaults(suiteName: suite.name)
        #expect(defaults?.string(forKey: "curio.sweeper.cursor") == "sentinel")
        #expect(defaults?.string(forKey: "curio.sweeper.cursor.v2.alice") == "ov-alice")
        #expect(defaults?.string(forKey: "curio.sweeper.cursor.v2.bob") == "ov-bob")
        #expect(defaults?.string(forKey: "curio.sweeper.cursor.v2.carol") == nil)
    }

    @Test("A 10_000-character user id sweeps only the row stored as that exact id")
    func tenThousandCharacterUserIdSweepsOnlyTheExactRow() async throws {
        let longId = String(repeating: "n", count: 10_000)
        let prefixId = String(longId.dropLast())
        let longerId = longId + "z"
        #expect(prefixId.count == 9_999 && longerId.count == 10_001 && prefixId != longId)
        let store = try makeStore()
        try await store.insertBookmarks([
            bookmark("long-row", url: "https://example.com/long-row", userId: longId),
            bookmark("prefix-row", url: "https://example.com/prefix-row", userId: prefixId),
            bookmark("longer-row", url: "https://example.com/longer-row", userId: longerId),
            bookmark("u1-row", url: "https://example.com/u1-row", userId: "u1"),
        ])
        let log = RequestLog()
        StubURLProtocol.handler = { request in log.record(request); return .status(404) }
        defer { StubURLProtocol.handler = nil }

        let suite = TestDefaultsSuite()
        let mirror = MirrorSpy(store: store)
        let sweeper = LinkSweeper(
            store: store, deleter: mirror, currentUserId: { longId }, defaultsSuite: suite.name,
            session: Self.stubbedSession(), interRequestDelayMs: 0, hostResolver: { _ in ["93.184.216.34"] }
        )
        await sweeper.runOneCycle()

        #expect(mirror.deleted == ["long-row"])
        #expect(described(mirror.calls) == ["long-row=\(longId)"])
        #expect(await store.getBookmarkById(id: "prefix-row") != nil)
        #expect(await store.getBookmarkById(id: "longer-row") != nil)
        #expect(await store.getBookmarkById(id: "u1-row") != nil)
        #expect(log.entries.allSatisfy { $0.contains("https://example.com/long-row") }, "probed \(log.entries)")
        #expect(log.entries.contains { $0.hasPrefix("HEAD ") })
        let defaults = UserDefaults(suiteName: suite.name)
        #expect(defaults?.string(forKey: "curio.sweeper.cursor.v2.\(longId)") == "long-row")
        #expect(defaults?.string(forKey: "curio.sweeper.cursor") == nil)
        #expect(defaults?.string(forKey: "curio.sweeper.cursor.v2.\(prefixId)") == nil)
    }

    @Test("Curated rows of the signed-in user stay, and the other user's dead link is not requested")
    func curatedRowsStayAndTheOtherUserIsNotProbed() async throws {
        let store = try makeStore()
        try await store.insertBookmarks([
            curated("manual_stay"),
            curated("note-stay", notes: "remember this"),
            curated("nbsp-stay", notes: "\u{00A0}"),
            curated("fav-stay", favorite: true),
            curated("later-stay", saved: true),
            curated("space-stay", spaceId: "space_1"),
            bookmark("mine-dead", url: "https://example.com/mine-dead"),
            bookmark("other-dead", url: "https://example.com/other-dead", userId: "uB"),
        ])
        let log = RequestLog()
        StubURLProtocol.handler = { request in log.record(request); return .status(404) }
        defer { StubURLProtocol.handler = nil }

        let suite = TestDefaultsSuite()
        let mirror = MirrorSpy(store: store)
        let sweeper = LinkSweeper(
            store: store, deleter: mirror, currentUserId: { "u1" }, defaultsSuite: suite.name,
            session: Self.stubbedSession(), interRequestDelayMs: 0, hostResolver: { _ in ["93.184.216.34"] }
        )
        await sweeper.runOneCycle()

        #expect(mirror.deleted == ["mine-dead"])
        #expect(described(mirror.calls) == ["mine-dead=u1"])
        for id in ["manual_stay", "note-stay", "nbsp-stay", "fav-stay", "later-stay", "space-stay", "other-dead"] {
            #expect(await store.getBookmarkById(id: id) != nil, "\(id) was removed")
        }
        #expect(log.entries.allSatisfy { $0.contains("https://example.com/mine-dead") }, "probed \(log.entries)")
        #expect(!log.entries.contains { $0.contains("other-dead") }, "other user was requested: \(log.entries)")
        #expect(log.entries.contains { $0.hasPrefix("HEAD ") })
    }

    /// The provider parks on a continuation. `Task.cancel` does not resume it; the test releases
    /// only after the cancel flag is set, matching `handleLinkSweep`'s `isStopped: { Task.isCancelled }`.
    @Test(.timeLimit(.minutes(1)))
    func cancelledCycleDoesNotDeleteTheOtherUser() async throws {
        let gate = ParkGate()
        let store = try makeStore()
        try await store.insertBookmarks([
            bookmark("can-a1", url: "https://example.com/can-a1", userId: "alice"),
            bookmark("can-a2", url: "https://example.com/can-a2", userId: "alice"),
            bookmark("can-bob", url: "https://example.com/can-bob", userId: "bob"),
        ])
        let log = RequestLog()
        StubURLProtocol.handler = { request in log.record(request); return .status(404) }
        defer { StubURLProtocol.handler = nil }

        let suite = TestDefaultsSuite()
        let mirror = MirrorSpy(store: store)
        let sweeper = LinkSweeper(
            store: store, deleter: mirror, currentUserId: {
                await gate.park()
                return "alice"
            },
            defaultsSuite: suite.name, session: Self.stubbedSession(), interRequestDelayMs: 0, hostResolver: { _ in ["93.184.216.34"] }
        )
        let cycle = Task {
            await sweeper.runOneCycle(isStopped: { Task.isCancelled })
        }
        #expect(await waitUntil(timeout: .seconds(10)) { await gate.hasEntered() }, "provider never parked")
        cycle.cancel()
        await gate.release()
        await cycle.value

        #expect(mirror.calls.isEmpty)
        #expect(mirror.deleted.isEmpty)
        #expect(log.entries.isEmpty, "cancelled before the loop: \(log.entries)")
        #expect(await store.getBookmarkById(id: "can-bob") != nil)
        #expect(await store.getBookmarkById(id: "can-a1") != nil)
        #expect(await store.getBookmarkById(id: "can-a2") != nil)
        #expect(UserDefaults(suiteName: suite.name)?.string(forKey: "curio.sweeper.cursor") == nil)
    }

    /// Cancel lands in `try? await Task.sleep` after the first confirmed-dead row. The sleep swallows
    /// `CancellationError`; the next iteration must still observe `Task.isCancelled`.
    @Test(.timeLimit(.minutes(1)))
    func cancelledDuringThePaceSleepDoesNotDeleteTheOtherUser() async throws {
        let store = try makeStore()
        try await store.insertBookmarks([
            bookmark("pace-a1", url: "https://example.com/pace-a1", userId: "alice"),
            bookmark("pace-a2", url: "https://example.com/pace-a2", userId: "alice"),
            bookmark("pace-bob", url: "https://example.com/pace-bob", userId: "bob"),
        ])
        let firstHead = OSAllocatedUnfairLock(initialState: false)
        let log = RequestLog()
        StubURLProtocol.handler = { request in
            log.record(request)
            if request.httpMethod == "HEAD", request.url?.path == "/pace-a1" {
                firstHead.withLock { $0 = true }
            }
            return .status(404)
        }
        defer { StubURLProtocol.handler = nil }

        let suite = TestDefaultsSuite()
        let mirror = MirrorSpy(store: store)
        let sweeper = LinkSweeper(
            store: store, deleter: mirror, currentUserId: { "alice" }, defaultsSuite: suite.name,
            session: Self.stubbedSession(), interRequestDelayMs: 15_000, hostResolver: { _ in ["93.184.216.34"] }
        )
        let cycle = Task {
            await sweeper.runOneCycle(isStopped: { Task.isCancelled })
        }
        #expect(await waitUntil(timeout: .seconds(10)) { firstHead.withLock { $0 } }, "first check never started")
        cycle.cancel()
        await cycle.value

        #expect(await store.getBookmarkById(id: "pace-bob") != nil)
        #expect(!log.entries.contains { $0.contains("pace-bob") }, "other user was requested: \(log.entries)")
        #expect(!mirror.calls.contains { $0.id == "pace-bob" || $0.userId == "bob" })
        #expect(await store.getBookmarkById(id: "pace-a2") != nil, "later row of the same user was deleted after cancel")
        #expect(!log.entries.contains { $0.contains("pace-a2") }, "later row was probed after cancel: \(log.entries)")
        #expect(log.entries.contains { $0.hasPrefix("HEAD ") && $0.contains("pace-a1") })
    }

    @Test("Healthy link and URL-less rows are untouched")
    func healthyAndUrllessRowsUntouched() async throws {
        let store = try makeStore()
        try await store.insertBookmarks([
            bookmark("ok1", url: "https://example.com/fine"),
            bookmark("nourl", url: nil),
        ])
        StubURLProtocol.handler = { _ in .status(200) }
        defer { StubURLProtocol.handler = nil }

        let suite = TestDefaultsSuite()
        let mirror = MirrorSpy()
        let sweeper = LinkSweeper(store: store, deleter: mirror, currentUserId: { "u1" }, defaultsSuite: suite.name, session: Self.stubbedSession(), hostResolver: { _ in ["93.184.216.34"] })
        await sweeper.runOneCycle()

        let all = await store.getAllBookmarksDirect()
        #expect(all.count == 2)
        #expect(mirror.deleted.isEmpty)
    }

    @Test("Public vs private IP classification blocks loopback, RFC 1918, link-local, CGNAT, and ULA")
    func ipClassificationBlocksNonPublicRanges() {
        let blocked = [
            "127.0.0.1", "127.255.255.254",
            "10.0.0.1", "10.255.255.255",
            "172.16.0.1", "172.31.255.254",
            "192.168.1.1", "192.168.0.1",
            "169.254.169.254", "169.254.0.1",
            "100.64.0.1", "100.127.255.254",
            "0.0.0.0", "224.0.0.1", "255.255.255.255",
            "::1", "::", "fc00::1", "fd12:3456::1",
            "fe80::1", "ff02::1", "::ffff:127.0.0.1", "::ffff:10.0.0.1",
        ]
        for ip in blocked {
            #expect(!LinkSweeper.isPublicIPAddress(ip), "Expected \(ip) to be blocked")
        }

        let allowed = [
            "93.184.216.34", "8.8.8.8", "1.1.1.1",
            "100.63.255.255", "100.128.0.1",
            "172.15.255.255", "172.32.0.1",
            "2606:2800:220:1:248:1893:25c8:1946",
        ]
        for ip in allowed {
            #expect(LinkSweeper.isPublicIPAddress(ip), "Expected \(ip) to be allowed")
        }
    }

    @Test("Loopback, private IP, non-HTTP scheme, and private-DNS URLs are blocked without requests")
    func privateAndNonHttpUrlsBlockedWithoutNetworkHits() async throws {
        let store = try makeStore()
        try await store.insertBookmarks([
            bookmark("loopback4", url: "http://127.0.0.1:8080/marker-direct"),
            bookmark("localhost", url: "http://localhost:8080/marker-localhost"),
            bookmark("loopback6", url: "http://[::1]:8080/marker-ipv6"),
            bookmark("rfc1918_10", url: "http://10.0.0.1/internal"),
            bookmark("rfc1918_192", url: "http://192.168.1.1/admin"),
            bookmark("imds", url: "http://169.254.169.254/latest/meta-data/"),
            bookmark("file_scheme", url: "file:///etc/passwd"),
            bookmark("ftp_scheme", url: "ftp://example.com/archive.tar.gz"),
            bookmark("dns_private", url: "https://intranet.example/secret"),
        ])

        let hits = OSAllocatedUnfairLock(initialState: [String]())
        StubURLProtocol.handler = { request in
            hits.withLock { $0.append(request.url?.absoluteString ?? "") }
            return .status(404)
        }
        defer { StubURLProtocol.handler = nil }

        let suite = TestDefaultsSuite()
        let mirror = MirrorSpy()
        let sweeper = LinkSweeper(
            store: store,
            deleter: mirror,
            currentUserId: { "u1" },
            defaultsSuite: suite.name,
            session: Self.stubbedSession(),
            hostResolver: { host in
                host == "intranet.example" ? ["10.0.0.5"] : ["93.184.216.34"]
            }
        )
        await sweeper.runOneCycle()

        #expect(hits.withLock { $0 }.isEmpty, "No HTTP requests should be sent to blocked URLs")
        let all = await store.getAllBookmarksDirect()
        #expect(all.count == 9, "Blocked URLs must be preserved, never deleted")
        #expect(mirror.deleted.isEmpty)
    }

    @Test("302 redirect to loopback target is blocked and bookmark is preserved")
    func redirectToLoopbackIsBlocked() async throws {
        let store = try makeStore()
        try await store.insertBookmarks([
            bookmark("redir1", url: "https://public.example/start-redirect"),
        ])

        let hits = OSAllocatedUnfairLock(initialState: [String]())
        StubURLProtocol.handler = { request in
            let urlStr = request.url?.absoluteString ?? ""
            hits.withLock { $0.append(urlStr) }
            if urlStr.contains("/start-redirect"),
               let target = URL(string: "http://127.0.0.1:8080/marker-redirect") {
                return .redirect(target)
            }
            return .status(404)
        }
        defer { StubURLProtocol.handler = nil }

        let suite = TestDefaultsSuite()
        let mirror = MirrorSpy()
        let sweeper = LinkSweeper(
            store: store,
            deleter: mirror,
            currentUserId: { "u1" },
            defaultsSuite: suite.name,
            session: Self.stubbedSession(),
            hostResolver: { _ in ["93.184.216.34"] }
        )
        await sweeper.runOneCycle()

        let recordedHits = hits.withLock { $0 }
        #expect(recordedHits == ["https://public.example/start-redirect"])
        #expect(!recordedHits.contains { $0.contains("127.0.0.1") || $0.contains("marker-redirect") })
        let all = await store.getAllBookmarksDirect()
        #expect(all.contains { $0.id == "redir1" })
        #expect(mirror.deleted.isEmpty)
    }

    private static func stubbedSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 5
        return URLSession(configuration: config)
    }
}

// MARK: - Test doubles

/// URLProtocol stub mapping each request to a canned reply. Handler state is lock-guarded for
/// Swift 6 strict concurrency; requests arrive on URLSession's internal queues.
final class StubURLProtocol: URLProtocol {

    enum Reply {
        case status(Int)
        case fail(URLError) // transport failure
        case redirect(URL)  // 302 to another URL
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var _handler: (@Sendable (URLRequest) -> Reply)?

    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) -> Reply)? {
        get { lock.lock(); defer { lock.unlock() }; return _handler }
        set { lock.lock(); defer { lock.unlock() }; _handler = newValue }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let reply = Self.handler?(request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        switch reply {
        case .fail(let error):
            client?.urlProtocol(self, didFailWithError: error)
        case .redirect(let target):
            guard let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1",
                                                 headerFields: ["Location": target.absoluteString]) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
            // Nothing more to deliver: a declined redirect leaves the task waiting until its
            // timeout (completing it here crashes or hangs the loader), so tests that decline one
            // take the full request timeout.
        case .status(let code):
            guard let url = request.url else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            let response = HTTPURLResponse(
                url: url, statusCode: code, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "0"]
            )
            client?.urlProtocol(self, didReceive: response!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data())
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

/// Stands in for the repository's delete path: records the ids it is asked to delete and, when
/// given a store, removes them there too (as the real repository does). OSAllocatedUnfairLock's
/// `withLock` is the async-context-safe primitive Swift 6 complete checking requires here.
final class MirrorSpy: LinkSweeper.Deleter, @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: [String]())
    private let callState = OSAllocatedUnfairLock(initialState: [(id: String, userId: String)]())
    private let store: BookmarkStore?

    init(store: BookmarkStore? = nil) {
        self.store = store
    }

    var deleted: [String] {
        state.withLock { $0 }
    }

    /// Every call, including ones that remove nothing. `deleted` records only a row that was removed.
    var calls: [(id: String, userId: String)] {
        callState.withLock { $0 }
    }

    /// With a store: the real conditional delete, recording the id only when a row was removed (as
    /// the repository only cloud-deletes a removed row). Without one: records the request.
    func deleteIfStillSweepable(id: String, url: String, userId: String) async -> Bool {
        callState.withLock { $0.append((id, userId)) }
        guard let store else {
            state.withLock { $0.append(id) }
            return true
        }
        // A failed local delete is logged by the real repository, not surfaced to the sweeper.
        guard (try? await store.deleteIfStillSweepable(id: id, url: url, userId: userId)) != nil else { return false }
        state.withLock { $0.append(id) }
        return true
    }
}

/// `MirrorSpy.calls` is an array of labeled tuples, which is not `Equatable` (nor is an unlabeled
/// tuple array inside `#expect`). A missing or extra deleter call still fails this string form.
private func described(_ calls: [(id: String, userId: String)]) -> [String] {
    calls.map { "\($0.id)=\($0.userId)" }
}

/// Parks `LinkSweeper`'s user-id provider until the test releases it. A cancelled task does not
/// resume this continuation; `release` does.
private actor ParkGate {
    private var entered = false
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func park() async {
        if released { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if released {
                continuation.resume()
                return
            }
            waiters.append(continuation)
            entered = true
        }
    }

    func hasEntered() -> Bool { entered }

    func release() {
        released = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

/// A throwaway `UserDefaults` suite (the sweeper's persisted cursor lives there), removed when
/// the test that owns it finishes.
final class TestDefaultsSuite: Sendable {
    let name = "curio.sweeper.tests.\(UUID().uuidString)"

    deinit {
        UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
    }
}

/// Thread-safe log of "METHOD absolute-url" for every request the stub saw.
final class RequestLog: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: [String]())

    var entries: [String] { state.withLock { $0 } }

    func record(_ request: URLRequest) {
        let line = "\(request.httpMethod ?? "GET") \(request.url?.absoluteString ?? "")"
        state.withLock { $0.append(line) }
    }

    func reset() {
        state.withLock { $0.removeAll() }
    }
}
