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
        let sweeper = LinkSweeper(store: store, deleter: mirror, currentUserId: { "u1" }, defaultsSuite: suite.name, session: Self.stubbedSession())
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
        let sweeper = LinkSweeper(store: store, deleter: mirror, currentUserId: { "u1" }, defaultsSuite: suite.name, session: Self.stubbedSession())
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
        let sweeper = LinkSweeper(store: store, deleter: spy, currentUserId: { "u1" }, defaultsSuite: suite.name, session: Self.stubbedSession())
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
                                  session: Self.stubbedSession(), interRequestDelayMs: 0)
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
                                  session: Self.stubbedSession(), interRequestDelayMs: 0)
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
                                  session: Self.stubbedSession(), interRequestDelayMs: 0)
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
                                  session: Self.stubbedSession(), interRequestDelayMs: 0)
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
                                  session: Self.stubbedSession(), interRequestDelayMs: 0)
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
                                  session: Self.stubbedSession(), interRequestDelayMs: 0)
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
                                  session: Self.stubbedSession(), interRequestDelayMs: 0)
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
                                  session: Self.stubbedSession(), interRequestDelayMs: 0)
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
                                      session: Self.stubbedSession(), interRequestDelayMs: 0)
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
                                      session: Self.stubbedSession(), maxChecksPerCycle: 2, interRequestDelayMs: 0)
            await sweeper.runOneCycle()
        }

        await cycle() // checks 8001, 8002 (deleted); cursor points at the deleted row
        log.reset()
        await cycle()

        let heads = log.entries.filter { $0.hasPrefix("HEAD") }.map { $0.components(separatedBy: "/").last ?? "" }
        #expect(heads == ["8003", "8001"], "resumes after the deleted row, then wraps: \(heads)")
    }

    @Test("Transport failure keeps the bookmark")
    func transportFailureKeepsBookmark() async throws {
        let store = try makeStore()
        try await store.insertBookmarks([bookmark("offline1", url: "https://example.com/offline")])
        StubURLProtocol.handler = { _ in .fail(URLError(.notConnectedToInternet)) }
        defer { StubURLProtocol.handler = nil }

        let suite = TestDefaultsSuite()
        let mirror = MirrorSpy()
        let sweeper = LinkSweeper(store: store, deleter: mirror, currentUserId: { "u1" }, defaultsSuite: suite.name, session: Self.stubbedSession())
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
                                  session: Self.stubbedSession(), interRequestDelayMs: 0)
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
                session: Self.stubbedSession(), interRequestDelayMs: 0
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
                              session: Self.stubbedSession(), maxChecksPerCycle: 1, interRequestDelayMs: 0)
        await asA.runOneCycle()
        let defaults = UserDefaults(suiteName: suite.name)
        #expect(defaults?.string(forKey: "curio.sweeper.cursor.v2.u1") == "b-halfway")

        // A's cursor sits between B's ids, and the legacy key names B's first row. Either one,
        // if honored, would start B on b-late.
        defaults?.set("b-early", forKey: "curio.sweeper.cursor")
        log.reset()
        let asB = LinkSweeper(store: store, deleter: MirrorSpy(), currentUserId: { "uB" }, defaultsSuite: suite.name,
                              session: Self.stubbedSession(), maxChecksPerCycle: 1, interRequestDelayMs: 0)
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
            defaultsSuite: suite.name, session: Self.stubbedSession(), interRequestDelayMs: 0
        )
        await sweeper.runOneCycle()

        #expect(reads.withLock { $0 } == 1, "the signed-in id is read once per cycle")
        #expect(mirror.deleted == ["a-dead"])
        #expect(mirror.calls.allSatisfy { $0.userId == "u1" })
        #expect(await store.getBookmarkById(id: "b-dead") != nil)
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
        let sweeper = LinkSweeper(store: store, deleter: mirror, currentUserId: { "u1" }, defaultsSuite: suite.name, session: Self.stubbedSession())
        await sweeper.runOneCycle()

        let all = await store.getAllBookmarksDirect()
        #expect(all.count == 2)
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
