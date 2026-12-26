import Foundation
import Testing
@testable import Curio

@Suite("MacDeskStoreTests")
struct MacDeskStoreTests {

    private func makeBookmark(
        id: String,
        text: String = "Bookmark body",
        createdAt: Int64 = 1_000,
        title: String? = nil,
        favorite: Bool = false,
        later: Bool = false,
        notes: String? = nil,
        spaceId: String? = nil
    ) -> Bookmark {
        Bookmark(
            id: id,
            text: text,
            createdAt: createdAt,
            userId: "mac-user",
            title: title,
            isFavorite: favorite,
            isSavedForLater: later,
            spaceId: spaceId,
            notes: notes
        )
    }

    private func makeSpace(
        id: String,
        name: String,
        pinned: Bool = false,
        sort: Int = 0
    ) -> Space {
        Space(
            id: id,
            userId: "mac-user",
            name: name,
            color: 0xFF1E88E5,
            icon: "folder",
            createdAt: 100,
            isPinned: pinned,
            sortIndex: sort
        )
    }

    private func makeDataset(bookmarkCount: Int = 5_000, spaceCount: Int = 20) -> ([Bookmark], [Space]) {
        var spaces: [Space] = []
        spaces.reserveCapacity(spaceCount)
        for s in 0..<spaceCount {
            spaces.append(makeSpace(
                id: "space_\(s)",
                name: "Space \(s)",
                pinned: s < 3,
                sort: spaceCount - s
            ))
        }

        var items: [Bookmark] = []
        items.reserveCapacity(bookmarkCount)
        for i in 0..<bookmarkCount {
            let timestamp = Int64(i / 5)
            let id = String(format: "bm_%05d", i)
            let isFav = (i % 7 == 0)
            let isLater = (i % 11 == 0)
            let notes: String? = (i % 9 == 0) ? "Research note \(i)" : nil
            let spaceId: String? = (i % 4 == 0) ? nil : "space_\(i % spaceCount)"
            items.append(makeBookmark(
                id: id,
                text: "Post content for item \(i) discussing artificial intelligence and systems topic_\(i % 25)",
                createdAt: timestamp,
                title: "Title \(i)",
                favorite: isFav,
                later: isLater,
                notes: notes,
                spaceId: spaceId
            ))
        }
        return (items, spaces)
    }

    @Test("single-pass scopeCounts matches MacDeskLibrary.count across all scopes and 20 spaces")
    func scopeCountsMatchesSingleScopeCounts() {
        let (items, spaces) = makeDataset(bookmarkCount: 1_000, spaceCount: 20)
        let counts = MacDeskLibrary.scopeCounts(items)

        for scope in DeskScope.sidebar {
            #expect(counts.count(for: scope) == MacDeskLibrary.count(items, scope: scope))
        }
        for space in spaces {
            #expect(counts.count(for: .space(space.id)) == MacDeskLibrary.count(items, scope: .space(space.id)))
        }
        let byId = Dictionary(uniqueKeysWithValues: spaces.map { ($0.id, $0) })
        #expect(MacDeskLibrary.scopeTitle(.space("space_5"), spacesById: byId) == MacDeskLibrary.scopeTitle(.space("space_5"), spaces: spaces))
        #expect(MacDeskLibrary.scopePhrase(.space("space_5"), spacesById: byId) == MacDeskLibrary.scopePhrase(.space("space_5"), spaces: spaces))
        #expect(MacDeskLibrary.scopeSymbol(.space("space_5"), spacesById: byId) == MacDeskLibrary.scopeSymbol(.space("space_5"), spaces: spaces))
        #expect(MacDeskLibrary.librarySummary(scopeCounts: counts, spaceCount: spaces.count) == MacDeskLibrary.librarySummary(bookmarks: items, spaces: spaces))
    }

    @Test("repeated reads of MacDeskStore derived properties perform zero recomputation")
    @MainActor
    func cachedReadsTriggerZeroRecomputation() async {
        let counter = InvocationCounter()
        let worker = MacDeskDerivationWorker(beforeCompute: {
            await counter.increment()
        })
        let store = MacDeskStore(worker: worker)
        let (items, spaces) = makeDataset(bookmarkCount: 500, spaceCount: 10)

        store.updateBookmarks(items)
        store.updateSpaces(spaces)
        await store.waitForPendingDerivations()

        let invocationsAfterLoad = await counter.value()
        #expect(invocationsAfterLoad == 3) // visible + scopeCounts + spaces

        // Simulate 50 SwiftUI redraw passes reading all derived properties
        for _ in 0..<50 {
            #expect(store.visible.count == 500)
            #expect(store.orderedSpaces.count == 10)
            #expect(store.spacesById["space_3"]?.name == "Space 3")
            #expect(store.count(for: .library) == 500)
            #expect(store.count(for: .favorites) == MacDeskLibrary.count(items, scope: .favorites))
        }

        let invocationsAfterRedraws = await counter.value()
        #expect(invocationsAfterRedraws == invocationsAfterLoad)
    }

    @Test("rapid sequential query and bookmark updates converge on the latest input state")
    @MainActor
    func rapidQueryAndBookmarkUpdatesConverge() async {
        let store = MacDeskStore()
        let (items, spaces) = makeDataset(bookmarkCount: 1_000, spaceCount: 10)
        store.updateSpaces(spaces)
        store.updateBookmarks(items)

        // Fire 20 rapid queries without awaiting intermediate derivations
        for step in 0..<20 {
            store.updateQuery("topic_\(step)")
        }
        await store.waitForPendingDerivations()

        let expected = MacDeskLibrary.visible(items, scope: .library, query: "topic_19", sort: .added)
        #expect(store.visible.map(\.id) == expected.map(\.id))

        // Rapid bookmark stream bursts also converge on the last emitted snapshot
        let trimmed = Array(items.prefix(120))
        store.updateBookmarks(Array(items.prefix(400)))
        store.updateBookmarks(Array(items.prefix(250)))
        store.updateBookmarks(trimmed)
        await store.waitForPendingDerivations()

        let expectedAfterBurst = MacDeskLibrary.visible(trimmed, scope: .library, query: "topic_19", sort: .added)
        #expect(store.visible.map(\.id) == expectedAfterBurst.map(\.id))
        #expect(store.count(for: .library) == 120)
    }

    @Test("stale older generation cannot overwrite newer filter state")
    @MainActor
    func generationGuardDiscardsStaleCompletion() async {
        let controller = StagedGate()
        let worker = MacDeskDerivationWorker(beforeCompute: {
            await controller.waitIfArmed()
        })
        let store = MacDeskStore(worker: worker)
        let items = [
            makeBookmark(id: "alpha", text: "alpha research"),
            makeBookmark(id: "beta", text: "beta research")
        ]

        // Populate initial bookmarks first so scopeCounts is already settled.
        store.updateBookmarks(items)
        await store.waitForPendingDerivations()
        #expect(store.visible.count == 2)

        // Arm the gate so the next visible derivation ("alpha") suspends before computing.
        await controller.armNextCall()
        store.updateQuery("alpha")
        await controller.waitUntilArmedCallEntered()

        // While "alpha" is suspended, issue a newer query ("beta") which runs immediately.
        store.updateQuery("beta")
        await store.waitForPendingDerivations()
        #expect(store.visible.map(\.id) == ["beta"])

        // Release the older "alpha" task and verify it cannot overwrite "beta".
        await controller.release()
        await Task.yield()
        #expect(store.visible.map(\.id) == ["beta"])
    }

    @Test("cancelAll and reset prevent in-flight derivations from mutating state")
    @MainActor
    func cancelAllAndResetPreventLatePublication() async {
        let controller = StagedGate()
        let worker = MacDeskDerivationWorker(beforeCompute: {
            await controller.waitIfArmed()
        })
        let store = MacDeskStore(worker: worker)
        let items = [makeBookmark(id: "one", text: "first")]

        await controller.armNextCall()
        store.updateBookmarks(items)
        await controller.waitUntilArmedCallEntered()
        store.reset()
        await controller.release()
        await store.waitForPendingDerivations()

        #expect(store.rawBookmarks.isEmpty)
        #expect(store.visible.isEmpty)
        #expect(store.count(for: .library) == 0)
    }

    @Test("immediate mode publishes before the update returns")
    @MainActor
    func immediateModePublishesSynchronously() {
        let (items, spaces) = makeDataset(bookmarkCount: 200, spaceCount: 4)
        let store = MacDeskStore(mode: .immediate)
        store.update(bookmarks: items, spaces: spaces, query: "topic_3", sort: .title, direction: .ascending)

        let expected = MacDeskLibrary.visible(
            items, scope: .library, query: "topic_3", spaces: spaces, sort: .title, direction: .ascending
        )
        #expect(store.visible == expected)
        #expect(store.visibleIds == expected.map(\.id))
        #expect(store.sections == MacDeskLibrary.sections(expected, sort: .title))
        #expect(store.scopeCounts == MacDeskLibrary.scopeCounts(items))
        #expect(store.orderedSpaces == MacDeskLibrary.orderedSpaces(spaces))
    }

    @Test("renaming a space refreshes the list only while the query names a space")
    @MainActor
    func spaceNameQueryFollowsSpaces() async {
        let store = MacDeskStore()
        let item = Bookmark(id: "a", text: "alpha", createdAt: 1, userId: "u", spaceId: "s")
        func named(_ name: String) -> [Space] {
            [Space(id: "s", userId: "u", name: name, color: 0, icon: "folder", createdAt: 0)]
        }
        store.update(bookmarks: [item], spaces: named("Old"), query: "in:\"New\"")
        await store.waitForPendingDerivations()
        #expect(store.visibleIds.isEmpty)

        store.updateSpaces(named("New"))
        await store.waitForPendingDerivations()
        #expect(store.visibleIds == ["a"])

        store.updateQuery("")
        await store.waitForPendingDerivations()
        let settled = store.visibleRecomputeCount
        store.updateSpaces(named("Other"))
        await store.waitForPendingDerivations()
        #expect(store.visibleRecomputeCount == settled)
    }

    @Test("a model on a background store filters off the main actor and drops hidden selections")
    @MainActor
    func modelUsesBackgroundStore() async {
        let store = MacDeskStore(mode: .background)
        let defaults = UserDefaults(suiteName: "curio.desk.background." + UUID().uuidString)!
        let model = MacDeskModel(
            repository: UndoSpaceRepository(), hooks: DeskHooks(defaults: defaults), derived: store
        )
        model.signedInId = "u"
        model.acceptBookmarkStream([
            Bookmark(id: "a", text: "alpha", createdAt: 1, userId: "u"),
            Bookmark(id: "b", text: "beta", createdAt: 2, userId: "u")
        ])
        await store.waitForPendingDerivations()
        #expect(Set(model.visibleBookmarks.map(\.id)) == ["a", "b"])

        model.selection = ["a", "b"]
        model.setQuery("beta")
        await store.waitForPendingDerivations()
        #expect(model.visibleBookmarks.map(\.id) == ["b"])
        #expect(model.selection == ["b"])
        #expect(model.deskSubtitle() == "1 of 2")
    }

    @Test("a session that ends without signOut leaves nothing on the desk")
    @MainActor
    func endedSessionClearsTheDesk() async {
        let defaults = UserDefaults(suiteName: "curio.desk.ended." + UUID().uuidString)!
        let model = MacDeskModel(repository: UndoSpaceRepository(), hooks: DeskHooks(defaults: defaults))
        model.signedInId = "alice"
        model.acceptBookmarkStream([
            Bookmark(id: "a", text: "alpha", createdAt: 1, userId: "alice", isFavorite: true)
        ])
        model.setScope(.favorites)
        model.selection = ["a"]
        model.notesDraft = "private"
        model.researchQuestion = "private question"

        model.start(userId: "")

        #expect(model.bookmarks.isEmpty)
        #expect(model.visibleBookmarks.isEmpty)
        #expect(model.selection.isEmpty)
        #expect(model.scope == .library)
        #expect(model.notesDraft.isEmpty)
        #expect(model.researchQuestion.isEmpty)
        #expect(model.count(.favorites) == 0)
    }

    @Test("before-and-after benchmark: 50 redraws + 20 rapid queries over 5,000 bookmarks and 20 spaces")
    @MainActor
    func benchmark50RedrawsAnd20RapidQueries() async {
        let (items, spaces) = makeDataset(bookmarkCount: 5_000, spaceCount: 20)
        let queries = (0..<20).map { "topic_\($0)" }

        // BEFORE: Synchronous main-thread recomputation on every redraw + every query keystroke
        let beforeStart = ContinuousClock.now
        var beforeChecksum = 0
        for _ in 0..<50 {
            let visible = MacDeskLibrary.visible(items, scope: .library, query: "", sort: .added)
            let ordered = MacDeskLibrary.orderedSpaces(spaces)
            for s in DeskScope.sidebar {
                beforeChecksum += MacDeskLibrary.count(items, scope: s)
            }
            for sp in ordered {
                beforeChecksum += MacDeskLibrary.count(items, scope: .space(sp.id))
            }
            for row in visible.prefix(50) {
                if let sid = row.spaceId, let sp = spaces.first(where: { $0.id == sid }) {
                    beforeChecksum += sp.name.count
                }
            }
        }
        for q in queries {
            let visible = MacDeskLibrary.visible(items, scope: .library, query: q, sort: .added)
            beforeChecksum += visible.count
        }
        let beforeDuration = ContinuousClock.now - beforeStart

        // AFTER: MacDeskStore cached snapshots + single-pass scopeCounts + O(1) spacesById + cancellable async queries
        let store = MacDeskStore()
        store.updateBookmarks(items)
        store.updateSpaces(spaces)
        await store.waitForPendingDerivations()

        let afterMainStart = ContinuousClock.now
        var afterChecksum = 0
        for _ in 0..<50 {
            let visible = store.visible
            let ordered = store.orderedSpaces
            for s in DeskScope.sidebar {
                afterChecksum += store.count(for: s)
            }
            for sp in ordered {
                afterChecksum += store.count(for: .space(sp.id))
            }
            for row in visible.prefix(50) {
                if let sid = row.spaceId, let sp = store.spacesById[sid] {
                    afterChecksum += sp.name.count
                }
            }
        }
        for q in queries {
            store.updateQuery(q)
        }
        let afterMainDuration = ContinuousClock.now - afterMainStart
        await store.waitForPendingDerivations()

        let expectedFinal = MacDeskLibrary.visible(items, scope: .library, query: queries.last!, sort: .added)
        #expect(store.visible.count == expectedFinal.count)
        #expect(beforeChecksum > 0 && afterChecksum > 0)
        // Main-thread work with cached snapshots and async dispatch must be dramatically lower than synchronous recomputation.
        #expect(afterMainDuration < beforeDuration)
    }
}

private actor InvocationCounter {
    private var count = 0
    func increment() { count += 1 }
    func value() -> Int { count }
}

private actor StagedGate {
    private var armed = false
    private var entered = false
    private var released = false
    private var enterWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func armNextCall() {
        armed = true
        entered = false
        released = false
    }

    func waitIfArmed() async {
        guard armed else { return }
        armed = false
        entered = true
        for w in enterWaiters { w.resume() }
        enterWaiters.removeAll()
        if released { return }
        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }

    func waitUntilArmedCallEntered() async {
        if entered { return }
        await withCheckedContinuation { continuation in
            enterWaiters.append(continuation)
        }
    }

    func release() {
        released = true
        for w in releaseWaiters { w.resume() }
        releaseWaiters.removeAll()
    }
}
