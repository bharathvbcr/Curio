import Combine
import Foundation
import Synchronization
import Testing
@testable import Curio

@Suite struct DeskOverhaulTests {
    @Test func firstImportOrdersByXRankNotPostingTime() {
        let assigned = SavedAtAssigner.assign(
            orderedIds: ["old", "new"],
            existingSavedAt: [:],
            now: 5_000,
            loadingOlder: false
        )
        #expect(assigned["old"]! > assigned["new"]!)
    }

    @Test func existingSavedAtIsKeptAndNewRowsSlotBelowTheNeighbor() {
        let assigned = SavedAtAssigner.assign(
            orderedIds: ["kept", "fresh"],
            existingSavedAt: ["kept": 100],
            now: 9_000,
            loadingOlder: false
        )
        #expect(assigned["kept"] == 100)
        #expect(assigned["fresh"]! < 100)
    }

    @Test func loadOlderAnchorsBelowTheOldestSavedAt() {
        let assigned = SavedAtAssigner.assign(
            orderedIds: ["older"],
            existingSavedAt: ["already": 80],
            now: 9_000,
            loadingOlder: true
        )
        #expect(assigned["older"] == 79)
        #expect(assigned["already"] == nil || assigned["older"]! < 80)
    }

    @Test func zeroSavedAtFallsBackToCreatedAt() {
        let bookmark = Bookmark(id: "a", text: "t", createdAt: 42, userId: "u")
        #expect(bookmark.savedAt == 0)
        #expect(bookmark.addedAt == 42)
    }

    @Test func mergeKeepsNotesStarsTagsAndEarliestSavedAt() {
        let keeper = Bookmark(id: "k", text: "a", createdAt: 1, userId: "u", tags: ["ml"], sourceType: .ARXIV, sourceId: "1", notes: "one", savedAt: 50)
        let other = Bookmark(id: "d", text: "b", createdAt: 2, userId: "u", tags: ["ml", "nlp"], isFavorite: true, notes: "two", savedAt: 10)
        let merged = BookmarkMerge.fold(keeper: keeper, duplicates: [keeper, other])
        #expect(merged.isFavorite)
        #expect(merged.notes?.contains("one") == true)
        #expect(merged.notes?.contains("two") == true)
        #expect(merged.tags.contains("nlp"))
        #expect(merged.savedAt == 10)
        #expect(merged.referenceCount == 2)
    }

    @Test func unknownQueryTokensStayText() {
        let query = DeskQuery.parse("is:nope hello before:not-a-date")
        #expect(query.freeText.contains("is:nope"))
        #expect(query.freeText.contains("hello"))
        #expect(query.before == nil)
        #expect(query.starred == false)
    }

    @Test func chipsAndParserShareTokens() {
        let parsed = DeskQuery.parse("is:starred tag:diffusion source:arxiv rest")
        #expect(parsed.starred)
        #expect(parsed.tag == "diffusion")
        #expect(parsed.sources.contains("arxiv"))
        #expect(parsed.rendered().contains("is:starred"))
    }

    @Test func trackingParametersCollapseToOneLink() {
        let left = DuplicateDetector.normalizedURL("https://WWW.Example.com/a/?utm_source=x&fbclid=1")
        let right = DuplicateDetector.normalizedURL("https://example.com/a/#frag")
        #expect(left == right)
    }

    @Test func sameLinkClusterIsStableAcrossInputOrder() {
        let a = Bookmark(id: "b", text: "one", createdAt: 1, userId: "u", url: "https://example.com/p?utm_medium=email")
        let c = Bookmark(id: "a", text: "two", createdAt: 2, userId: "u", url: "https://example.com/p")
        let forward = DuplicateDetector.detect([DuplicateItem(bookmark: a, embedding: nil), DuplicateItem(bookmark: c, embedding: nil)])
        let backward = DuplicateDetector.detect([DuplicateItem(bookmark: c, embedding: nil), DuplicateItem(bookmark: a, embedding: nil)])
        #expect(forward.clusters.map(\.memberIds) == backward.clusters.map(\.memberIds))
        #expect(forward.clusters.first?.score == DuplicateDetector.sameLinkScore)
        #expect(forward.clusters.first?.isExact == false)
    }

    @Test func nanAndEmptyLibrariesDoNotCrash() {
        let lonely = Bookmark(id: "only", text: "x", createdAt: 1, userId: "u")
        let empty = DuplicateDetector.detect([])
        let one = DuplicateDetector.detect([DuplicateItem(bookmark: lonely, embedding: [Float.nan, 1])])
        #expect(empty.clusters.isEmpty)
        #expect(one.clusters.isEmpty)
        #expect(empty.cutShort == false)
    }

    @Test func ruleMatchCountCountsOnlyLiveMatches() {
        let rules = SpaceRules(match: .ANY, autoFile: false, rules: [
            SpaceRule(field: .KEYWORD, op: .CONTAINS, value: "diffusion")
        ])
        let items = [
            Bookmark(id: "a", text: "diffusion models", createdAt: 1, userId: "u"),
            Bookmark(id: "b", text: "unrelated", createdAt: 2, userId: "u")
        ]
        #expect(MacDeskLibrary.ruleMatchCount(rules, bookmarks: items) == 1)
    }

    @Test func suggestedNameUsesDistinctiveTerms() {
        let items = [
            Bookmark(id: "a", text: "x", createdAt: 1, userId: "u", title: "Diffusion Models", tags: ["diffusion"]),
            Bookmark(id: "b", text: "y", createdAt: 2, userId: "u", title: "Diffusion Sampling", tags: ["diffusion"])
        ]
        let name = MacDeskLibrary.suggestedSpaceName(from: items)
        #expect(name.localizedCaseInsensitiveContains("diffusion"))
    }

    @Test func healthCountsSeparateTheFourBuckets() {
        let filed = Bookmark(id: "f", text: "x", createdAt: 1, userId: "u", url: "https://a.example/p", sourceType: .ARXIV, spaceId: "s")
        let loose = Bookmark(id: "u", text: "y", createdAt: 2, userId: "u", url: "https://b.example/q")
        let counts = MacDeskLibrary.healthCounts(
            bookmarks: [filed, loose], duplicateGroups: 3, embeddedIds: ["f"]
        )
        #expect(counts.unfiled == 1)
        #expect(counts.duplicates == 3)
        #expect(counts.unresolved == 1)
        #expect(counts.unembedded == 1)
    }

    @Test func tagTokenRoundTripsThroughTheParser() {
        let rendered = DeskQuery.parse("notes").replacingTag("diffusion")
        let parsed = DeskQuery.parse(rendered)
        #expect(parsed.tag == "diffusion")
        #expect(parsed.freeText == "notes")
    }

    @Test func sectionsUseAddedTimeWhenSortingByDateAdded() {
        let now = Date()
        let today = Bookmark(id: "t", text: "t", createdAt: 1, userId: "u", savedAt: Int64(now.timeIntervalSince1970 * 1000))
        let old = Bookmark(id: "e", text: "e", createdAt: Int64(now.timeIntervalSince1970 * 1000), userId: "u", savedAt: 1_000)
        let sections = MacDeskLibrary.sections([today, old], sort: .added, now: now)
        #expect(sections.first?.title == "Today")
        #expect(sections.first?.bookmarks.first?.id == "t")
    }

    @Test @MainActor func undoFilesBookmarksIntoTheRecreatedSpace() async throws {
        let repo = UndoSpaceRepository()
        let source = Space(id: "space-source", userId: "u", name: "Lab", color: 1, icon: "folder", createdAt: 1)
        let destination = Space(id: "space-dest", userId: "u", name: "Archive", color: 2, icon: "archivebox", createdAt: 2)
        let bookmark = Bookmark(
            id: "b", text: "paper", createdAt: 1, userId: "u", isFavorite: true, spaceId: source.id, notes: "keep"
        )
        repo.seed(bookmarks: [bookmark], spaces: [source, destination])
        let defaults = UserDefaults(suiteName: "curio.desk.undo." + UUID().uuidString)!
        let model = MacDeskModel(
            repository: repo,
            hooks: DeskHooks(loadSpaces: { _ in repo.currentSpaces() }, defaults: defaults)
        )
        model.signedInId = "u"
        model.bookmarks = [bookmark]
        model.spaces = [source, destination]

        await model.deleteSpace(source)
        await model.performUndo()
        let filedAfterDelete = try #require(repo.currentBookmarks().first)
        #expect(filedAfterDelete.notes == "keep")
        #expect(filedAfterDelete.isFavorite)
        let recreated = try #require(filedAfterDelete.spaceId)
        #expect(repo.currentSpaces().contains { $0.id == recreated && $0.name == "Lab" })

        repo.seed(bookmarks: [bookmark], spaces: [source, destination])
        model.bookmarks = [bookmark]
        model.spaces = [source, destination]
        await model.mergeSpaces(source: source, into: destination)
        await model.performUndo()
        let filedAfterMerge = try #require(repo.currentBookmarks().first)
        #expect(filedAfterMerge.notes == "keep")
        #expect(filedAfterMerge.isFavorite)
        let restored = try #require(filedAfterMerge.spaceId)
        #expect(restored != destination.id)
        #expect(repo.currentSpaces().contains { $0.id == restored && $0.name == "Lab" })
    }

    @Test @MainActor func oneUndoRestoresEveryExactMerge() async throws {
        let repo = UndoSpaceRepository()
        func row(_ id: String, _ sourceId: String?, notes: String? = nil, favorite: Bool = false, url: String? = nil) -> Bookmark {
            Bookmark(
                id: id, text: id, createdAt: 1, userId: "u", url: url,
                sourceType: sourceId == nil ? nil : .ARXIV, sourceId: sourceId,
                isFavorite: favorite, notes: notes
            )
        }
        let items = [
            row("a1", "2401.00001"),
            row("a2", "2401.00001", notes: "note-a", favorite: true),
            row("b1", "2401.00002"),
            row("b2", "2401.00002", notes: "note-b", favorite: true),
            row("c1", nil, url: "https://example.com/shared"),
            row("c2", nil, url: "https://example.com/shared?utm_source=x")
        ]
        repo.seed(bookmarks: items, spaces: [])
        let defaults = UserDefaults(suiteName: "curio.desk.merge-undo." + UUID().uuidString)!
        let model = MacDeskModel(repository: repo, hooks: DeskHooks(defaults: defaults))
        model.signedInId = "u"
        model.bookmarks = items
        await model.refreshDuplicates()
        await model.mergeAllExact()
        #expect(Set(repo.currentBookmarks().map(\.id)) == Set(["a2", "b2", "c1", "c2"]))
        await model.performUndo()
        let restored = repo.currentBookmarks()
        #expect(Set(restored.map(\.id)) == Set(["a1", "a2", "b1", "b2", "c1", "c2"]))
        #expect(restored.first { $0.id == "a2" }?.notes == "note-a")
        #expect(restored.first { $0.id == "b1" }?.notes == nil)
        #expect(restored.first { $0.id == "a2" }?.isFavorite == true)
        #expect(restored.first { $0.id == "b2" }?.notes == "note-b")
    }

    /// The second `runPipeline` cancels an embed that sleeps until cancelled. Its `mergeDuplicates`
    /// must not start until that first task has returned, including a merge the first task already entered.
    @Test @MainActor func aSecondPipelineDoesNotMergeUntilTheFirstTaskStops() async throws {
        let repo = MergeProbeRepository()
        let calls = Mutex(0)
        let inFirst = Mutex(false)
        let violation = Mutex(false)
        let embedStarted = Mutex(false)
        let mergeGate = EnterGate()
        let defaults = UserDefaults(suiteName: "curio.desk.pipeline-flight." + UUID().uuidString)!
        var hooks = DeskHooks(defaults: defaults)
        hooks.pipeline = { _, _ in
            let n = calls.withLock { $0 += 1; return $0 }
            if n == 1 { inFirst.withLock { $0 = true } }
            defer {
                if n == 1 { inFirst.withLock { $0 = false } }
            }
            if n == 1 {
                embedStarted.withLock { $0 = true }
                try? await Task.sleep(for: .seconds(30))
                await mergeGate.enter()
            }
            if n > 1, inFirst.withLock({ $0 }) {
                violation.withLock { $0 = true }
            }
            _ = await repo.mergeDuplicates(keeperId: "k", duplicateIds: ["d"])
            return LibraryPipelineReport()
        }
        let model = MacDeskModel(repository: repo, hooks: hooks)
        model.signedInId = "u"
        model.runPipeline()
        try await waitUntil { embedStarted.withLock { $0 } }
        model.runPipeline()
        let deadline = ContinuousClock().now.advanced(by: .milliseconds(500))
        while ContinuousClock().now < deadline {
            if violation.withLock({ $0 }) || repo.merges.withLock({ $0 }) > 0 { break }
            await Task.yield()
        }
        #expect(violation.withLock { $0 } == false)
        #expect(repo.merges.withLock { $0 } == 0)
        await mergeGate.releaseAll()
        try await waitUntil { repo.merges.withLock { $0 } >= 2 }
        #expect(violation.withLock { $0 } == false)
        #expect(repo.merges.withLock { $0 } == 2)
    }

    @Test @MainActor func aSecondReindexDoesNotStartAnotherPipeline() async throws {
        let flight = LibraryReindexFlight()
        let pipelines = Mutex(0)
        let gate = EnterGate()
        let first = Task { @MainActor in
            await runLibraryReindex(flight: flight, userId: { "u" }, note: { _ in }) { _ in
                pipelines.withLock { $0 += 1 }
                await gate.enter()
                return LibraryPipelineReport()
            }
        }
        try await waitUntilEntered(gate, atLeast: 1)
        let second = Task { @MainActor in
            await runLibraryReindex(flight: flight, userId: { "u" }, note: { _ in }) { _ in
                pipelines.withLock { $0 += 1 }
                return LibraryPipelineReport()
            }
        }
        await Task.yield()
        try await Task.sleep(for: .milliseconds(100))
        #expect(pipelines.withLock { $0 } == 1)
        #expect(flight.isInFlight)
        await gate.releaseAll()
        await first.value
        await second.value
        #expect(pipelines.withLock { $0 } == 1)
        #expect(flight.isInFlight == false)
    }

    @Test @MainActor func reindexFlightClearsWhenTheRunIsCancelled() async throws {
        let flight = LibraryReindexFlight()
        let gate = EnterGate()
        let task = Task { @MainActor in
            await runLibraryReindex(flight: flight, userId: { "u" }, note: { _ in }) { _ in
                await gate.enter()
                return LibraryPipelineReport()
            }
        }
        try await waitUntilEntered(gate, atLeast: 1)
        #expect(flight.isInFlight)
        task.cancel()
        await gate.releaseAll()
        await task.value
        #expect(flight.isInFlight == false)
    }

    private func waitUntilEntered(_ gate: EnterGate, atLeast count: Int) async throws {
        let deadline = ContinuousClock().now.advanced(by: .seconds(30))
        while ContinuousClock().now < deadline {
            if await gate.enteredCount() >= count { return }
            await Task.yield()
        }
        throw DeskSignOutWaitError.timedOut
    }

    @MainActor
    private func waitUntil(_ ready: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock().now.advanced(by: .seconds(30))
        while ContinuousClock().now < deadline {
            if ready() { return }
            await Task.yield()
        }
        throw DeskSignOutWaitError.timedOut
    }
}

/// Records space identity. `createSpace` always mints a new id, matching the real repository.
class UndoSpaceRepository: BookmarkRepository, @unchecked Sendable {
    private struct Box {
        var bookmarks: [Bookmark] = []
        var spaces: [Space] = []
    }

    private let state = Mutex(Box())

    func seed(bookmarks: [Bookmark], spaces: [Space]) {
        state.withLock {
            $0.bookmarks = bookmarks
            $0.spaces = spaces
        }
    }

    func currentBookmarks() -> [Bookmark] {
        state.withLock { $0.bookmarks }
    }

    func currentSpaces() -> [Space] {
        state.withLock { $0.spaces }
    }

    func getBookmarksFlow(userId: String) -> AnyPublisher<[Bookmark], Never> {
        Just([]).eraseToAnyPublisher()
    }

    func getBookmarkById(id: String) async -> Bookmark? {
        currentBookmarks().first { $0.id == id }
    }

    func searchBookmarks(userId: String, query: String) async -> [Bookmark] {
        currentBookmarks().filter { $0.userId == userId }
    }

    func syncBookmarks(userId: String, fetchNextPage: Bool) async throws {}
    func clearAll(userId: String) async {}
    func updateAnalysisAndTags(id: String, summary: String?, category: String?, tags: [String], entities: String?) async {}
    func updateOcrContent(id: String, ocrText: String?, isOcrScheduled: Bool) async {}
    func addBookmark(userId: String, text: String) async throws -> Bookmark {
        let url = text.split(whereSeparator: \.isWhitespace).first { $0.hasPrefix("http") }.map(String.init)
        let added = Bookmark(id: "manual-\(UUID().uuidString)", text: text, createdAt: 0, userId: userId, url: url)
        state.withLock { $0.bookmarks.append(added) }
        return added
    }
    func deleteBookmarks(ids: [String]) async {
        let removed = Set(ids)
        state.withLock { box in
            box.bookmarks.removeAll { removed.contains($0.id) }
        }
    }
    func deleteBookmarks(ids: [String], awaitingCloud: Bool) async { await deleteBookmarks(ids: ids) }
    func deleteIfStillSweepable(id: String, url: String, userId: String, awaitingCloud: Bool) async -> Bool { false }
    func updateCategoryForIds(ids: [String], category: String) async {}
    func updateCreatedAt(id: String, createdAt: Int64) async {}
    func swapAddedAt(id1: String, ts1: Int64, id2: String, ts2: Int64) async {}
    func updateSourceInfo(
        id: String, sourceType: SourceType?, sourceId: String?, sourceTitle: String?,
        sourceAuthors: String?, sourceAbstract: String?, sourceExtra: String?, referenceCount: Int
    ) async {}
    func incrementReferenceCount(sourceId: String, userId: String) async {}
    func deduplicateBySource(userId: String) async {}
    func updateEmbedding(id: String, embedding: Data) async {}
    func updateEmbeddings(updates: [(String, Data)]) async {}
    func getBookmarksWithEmbeddings(userId: String) async -> [(String, Data)] { [] }
    func semanticTopK(userId: String, query: [Float], k: Int, minSimilarity: Float) async throws -> [String] { [] }
    func semanticTopKScored(userId: String, query: [Float], k: Int, minSimilarity: Float) async throws -> [VectorMatch] { [] }
    func hasIndexedEmbeddings(userId: String) async throws -> Bool { false }
    func getUnembeddedAnalyzed(userId: String) async -> [Bookmark] { [] }
    func clearAllEmbeddings() async {}
    func updateDeepSummary(id: String, deepSummary: String) async {}
    func setFavorite(id: String, isFavorite: Bool) async {}
    func setSavedForLater(id: String, isSavedForLater: Bool) async {}
    func setFavorite(ids: [String], isFavorite: Bool) async {}
    func setSavedForLater(ids: [String], isSavedForLater: Bool) async {}
    func restoreBookmarks(_ bookmarks: [Bookmark], embeddings: [String: Data]) async {
        state.withLock { box in
            for bookmark in bookmarks {
                if let index = box.bookmarks.firstIndex(where: { $0.id == bookmark.id }) {
                    box.bookmarks[index] = bookmark
                } else {
                    box.bookmarks.append(bookmark)
                }
            }
        }
    }

    func mergeDuplicates(keeperId: String, duplicateIds: [String]) async -> Bookmark? {
        state.withLock { box in
            guard let keeper = box.bookmarks.first(where: { $0.id == keeperId }) else { return nil }
            let others = box.bookmarks.filter { duplicateIds.contains($0.id) && $0.id != keeperId }
            guard !others.isEmpty else { return keeper }
            let merged = BookmarkMerge.fold(keeper: keeper, duplicates: others)
            let removed = Set(others.map(\.id))
            box.bookmarks.removeAll { removed.contains($0.id) }
            if let index = box.bookmarks.firstIndex(where: { $0.id == keeperId }) {
                box.bookmarks[index] = merged
            }
            return merged
        }
    }
    func embedding(for id: String) async -> Data? { nil }
    func updateNotes(id: String, notes: String?) async {}
    func getSpacesFlow(userId: String) -> AnyPublisher<[Space], Never> { Just([]).eraseToAnyPublisher() }

    func createSpace(
        userId: String, name: String, color: Int64, icon: String, description: String,
        rules: SpaceRules, isPinned: Bool
    ) async -> Space {
        let space = Space(
            id: "space-\(UUID().uuidString)", userId: userId, name: name, color: color, icon: icon,
            createdAt: 0, description: description, isPinned: isPinned, rules: rules
        )
        state.withLock { $0.spaces.append(space) }
        return space
    }

    func updateSpace(
        id: String, name: String, color: Int64, icon: String, description: String,
        rules: SpaceRules, isPinned: Bool
    ) async {}

    func deleteSpace(id: String) async {
        state.withLock { box in
            box.spaces.removeAll { $0.id == id }
            box.bookmarks = box.bookmarks.map { bookmark in
                guard bookmark.spaceId == id else { return bookmark }
                return Bookmark(
                    id: bookmark.id, text: bookmark.text, createdAt: bookmark.createdAt, userId: bookmark.userId,
                    isFavorite: bookmark.isFavorite, spaceId: nil, notes: bookmark.notes, savedAt: bookmark.savedAt
                )
            }
        }
    }

    func setSpacePinned(id: String, pinned: Bool) async {}
    func reorderSpaces(ids: [String]) async {}

    func assignToSpace(ids: [String], spaceId: String?) async {
        let wanted = Set(ids)
        state.withLock { box in
            box.bookmarks = box.bookmarks.map { bookmark in
                guard wanted.contains(bookmark.id) else { return bookmark }
                return Bookmark(
                    id: bookmark.id, text: bookmark.text, createdAt: bookmark.createdAt, userId: bookmark.userId,
                    isFavorite: bookmark.isFavorite, spaceId: spaceId, notes: bookmark.notes, savedAt: bookmark.savedAt
                )
            }
        }
    }

    func fileByRules(bookmark: Bookmark) async -> String? { nil }
    func applySpaceRules(spaceId: String) async -> Int { 0 }
    func applyRulesToLibrary(userId: String) async -> Int { 0 }
    func ensureCategorySpace(userId: String, category: String) async -> String? { nil }
    func backfillCategorySpaces(userId: String) async {}
    func organizeByEmbedding(userId: String) async -> OrganizeResult {
        OrganizeResult(autoFiled: 0, newSpaces: 0, suggestions: [])
    }
    func getAllUnembedded(userId: String) async -> [Bookmark] { [] }
}

/// Counts `mergeDuplicates` entries. The desk pipeline test uses this to see a second run start
/// merging while the first task is still inside its hook.
fileprivate final class MergeProbeRepository: UndoSpaceRepository, @unchecked Sendable {
    fileprivate let merges = Mutex(0)

    override func mergeDuplicates(keeperId: String, duplicateIds: [String]) async -> Bookmark? {
        merges.withLock { $0 += 1 }
        return await super.mergeDuplicates(keeperId: keeperId, duplicateIds: duplicateIds)
    }
}

/// Parks inside `searchBookmarks` so a test can sign out or switch users before rows are delivered.
fileprivate final class PausingSearchRepository: UndoSpaceRepository, @unchecked Sendable {
    fileprivate let searches = EnterGate()

    override func searchBookmarks(userId: String, query: String) async -> [Bookmark] {
        await searches.enter()
        return await super.searchBookmarks(userId: userId, query: query)
    }
}

/// Parks inside the repository insert and the sign-out note flush. The real repository writes the
/// row as soon as `addBookmark` is entered, so a gate here is the sign-out window the model must close.
fileprivate struct NoteWrite: Equatable, Sendable {
    var id: String
    var notes: String?
}

fileprivate final class SignOutRaceRepository: UndoSpaceRepository, @unchecked Sendable {
    fileprivate let searches = EnterGate()
    fileprivate let inserts = EnterGate()
    fileprivate let noteWritesGate = EnterGate()
    fileprivate let noteWrites = Mutex<[NoteWrite]>([])

    override func searchBookmarks(userId: String, query: String) async -> [Bookmark] {
        await searches.enter()
        return await super.searchBookmarks(userId: userId, query: query)
    }

    override func addBookmark(userId: String, text: String) async throws -> Bookmark {
        await inserts.enter()
        return try await super.addBookmark(userId: userId, text: text)
    }

    override func updateNotes(id: String, notes: String?) async {
        noteWrites.withLock { $0.append(NoteWrite(id: id, notes: notes)) }
        await noteWritesGate.enter()
        await super.updateNotes(id: id, notes: notes)
    }
}

/// A one-by-one latch. `entered` is published only after the caller is parked, so a release
/// cannot land before the continuation exists.
fileprivate actor EnterGate {
    private var entered = 0
    private var permits = 0
    private var open = false
    private var parked: [CheckedContinuation<Void, Never>] = []

    func enteredCount() -> Int { entered }

    func enter() async {
        if open { 
            entered += 1
            return
        }
        if permits > 0 {
            permits -= 1
            entered += 1
            return
        }
        await withCheckedContinuation { continuation in
            parked.append(continuation)
            entered += 1
        }
    }

    func releaseOne() {
        guard let next = parked.first else {
            permits += 1
            return
        }
        parked.removeFirst()
        next.resume()
    }

    func releaseAll() {
        open = true
        let pending = parked
        parked.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

private enum DeskSignOutWaitError: Error {
    case timedOut
}

@Suite struct DeskSignOutTests {
    @Test @MainActor func signOutDuringReloadDoesNotAssignTheOldAccount() async throws {
        let repo = PausingSearchRepository()
        let alice = bookmark("alice-row", user: "alice", url: "https://alice.example/a")
        repo.seed(bookmarks: [alice], spaces: [])
        let model = deskModel(repository: repo)
        model.signedInId = "alice"
        let reload = Task { @MainActor in
            await model.reload()
        }
        try await waitUntilEntered(repo.searches, atLeast: 1)
        await model.signOut()
        await repo.searches.releaseOne()
        await reload.value
        #expect(model.bookmarks.isEmpty)
        #expect(model.signedInId.isEmpty)
    }

    @Test @MainActor func startOtherUserDuringReloadDoesNotAssignTheFirstAccount() async throws {
        let repo = PausingSearchRepository()
        let alice = bookmark("alice-row", user: "alice", url: "https://alice.example/a")
        let bob = bookmark("bob-row", user: "bob", url: "https://bob.example/b")
        repo.seed(bookmarks: [alice, bob], spaces: [])
        let model = deskModel(repository: repo)
        model.signedInId = "alice"
        let first = Task { @MainActor in
            await model.reload()
        }
        try await waitUntilEntered(repo.searches, atLeast: 1)
        model.start(userId: "bob")
        try await waitUntilEntered(repo.searches, atLeast: 2)
        await repo.searches.releaseOne()
        await first.value
        #expect(model.bookmarks.contains { $0.id == "alice-row" } == false)
        await repo.searches.releaseOne()
    }

    @Test @MainActor func saveWhoseTitleFetchSpansSignOutDoesNotInsert() async throws {
        let repo = UndoSpaceRepository()
        let titles = EnterGate()
        let model = deskModel(repository: repo, title: { _ in
            await titles.enter()
            return "Example"
        })
        model.signedInId = "alice"
        let save = Task { @MainActor in
            await model.addBookmark("https://example.com/a")
        }
        try await waitUntilEntered(titles, atLeast: 1)
        await model.signOut()
        await titles.releaseAll()
        await save.value
        #expect(repo.currentBookmarks().isEmpty)
        #expect(model.bookmarks.isEmpty)
    }

    @Test @MainActor func overlappingSavesOfOneURLInsertOneRow() async throws {
        let repo = UndoSpaceRepository()
        let titles = EnterGate()
        let model = deskModel(repository: repo, title: { _ in
            await titles.enter()
            return "Example"
        })
        model.signedInId = "alice"
        let first = Task { @MainActor in
            await model.addBookmark("https://example.com/a")
        }
        try await waitUntilEntered(titles, atLeast: 1)
        let finished = Mutex(false)
        let second = Task { @MainActor in
            await model.addBookmark("https://www.example.com/a/")
            finished.withLock { $0 = true }
        }
        let deadline = ContinuousClock().now.advanced(by: .seconds(30))
        while ContinuousClock().now < deadline {
            let done = finished.withLock { $0 }
            let titlesEntered = await titles.enteredCount()
            if done || titlesEntered >= 2 { break }
            await Task.yield()
        }
        await titles.releaseAll()
        await first.value
        await second.value
        #expect(repo.currentBookmarks().count == 1)
        await model.addBookmark("https://example.com/other")
        #expect(repo.currentBookmarks().count == 2)
    }

    @Test @MainActor func saveWhileStillSignedInInsertsOneRow() async throws {
        let repo = UndoSpaceRepository()
        let titles = EnterGate()
        let model = deskModel(repository: repo, title: { _ in
            await titles.enter()
            return "Example"
        })
        model.signedInId = "alice"
        let save = Task { @MainActor in
            await model.addBookmark("https://example.com/a")
        }
        try await waitUntilEntered(titles, atLeast: 1)
        await titles.releaseAll()
        await save.value
        #expect(model.signedInId == "alice")
        #expect(repo.currentBookmarks().count == 1)
        #expect(model.bookmarks.count == 1)
        #expect(repo.currentBookmarks().first?.userId == "alice")
    }

    @Test @MainActor func signOutDuringInsertDoesNotKeepTheRow() async throws {
        let repo = SignOutRaceRepository()
        let model = deskModel(repository: repo, title: { _ in nil })
        model.signedInId = "alice"
        let save = model.beginSave("https://example.com/during-insert")
        try await waitUntilEntered(repo.inserts, atLeast: 1)
        await model.signOut()
        await repo.inserts.releaseAll()
        await save.value
        #expect(repo.currentBookmarks().isEmpty)
        #expect(model.bookmarks.isEmpty)
        #expect(model.signedInId.isEmpty)
    }

    @Test @MainActor func switchUserDuringInsertDoesNotStoreTheRow() async throws {
        let repo = SignOutRaceRepository()
        let bob = bookmark("bob-row", user: "bob", url: "https://bob.example/b")
        repo.seed(bookmarks: [bob], spaces: [])
        let model = deskModel(repository: repo, title: { _ in nil })
        model.signedInId = "alice"
        let save = model.beginSave("https://example.com/during-insert")
        try await waitUntilEntered(repo.inserts, atLeast: 1)
        model.start(userId: "bob")
        try await waitUntilEntered(repo.searches, atLeast: 1)
        await repo.inserts.releaseAll()
        await save.value
        await repo.searches.releaseAll()
        try await waitUntil { model.bookmarks.contains { $0.id == "bob-row" } }
        #expect(model.visibleBookmarks.contains { $0.text.contains("during-insert") } == false)
        #expect(model.bookmarks.contains { $0.userId != "bob" } == false)
        #expect(repo.currentBookmarks().contains { $0.userId == "bob" && $0.text.contains("during-insert") } == false)
        #expect(repo.currentBookmarks().filter { $0.text.contains("during-insert") }.map(\.userId) == [])
    }

    @Test @MainActor func lateBookmarkStreamAfterSignOutStaysEmpty() async {
        let repo = UndoSpaceRepository()
        let alice = bookmark("alice-row", user: "alice", url: "https://alice.example/a")
        let model = deskModel(repository: repo)
        model.signedInId = "alice"
        model.bookmarks = [alice]
        await model.signOut()
        model.acceptBookmarkStream([alice])
        #expect(model.bookmarks.isEmpty)
        #expect(model.signedInId.isEmpty)
    }

    @Test @MainActor func lateBookmarkStreamDoesNotReplaceTheSignedInUser() async throws {
        let repo = PausingSearchRepository()
        let alice = bookmark("alice-row", user: "alice", url: "https://alice.example/a")
        let bob = bookmark("bob-row", user: "bob", url: "https://bob.example/b")
        repo.seed(bookmarks: [alice, bob], spaces: [])
        let model = deskModel(repository: repo)
        model.start(userId: "bob")
        try await waitUntilEntered(repo.searches, atLeast: 1)
        await repo.searches.releaseAll()
        try await waitUntil { model.bookmarks.contains { $0.id == "bob-row" } }
        model.acceptBookmarkStream([alice])
        #expect(model.signedInId == "bob")
        #expect(model.bookmarks.map(\.id) == ["bob-row"])
    }

    @Test @MainActor func lateSpaceStreamAfterSignOutStaysEmpty() async {
        let repo = UndoSpaceRepository()
        let alice = makeSpace("alice-space", user: "alice")
        let model = deskModel(repository: repo)
        model.signedInId = "alice"
        model.spaces = [alice]
        await model.signOut()
        model.acceptSpaceStream([alice])
        #expect(model.spaces.isEmpty)
        #expect(model.signedInId.isEmpty)
    }

    @Test @MainActor func lateSpaceStreamDoesNotReplaceTheSignedInUser() async throws {
        let repo = PausingSearchRepository()
        let alice = makeSpace("alice-space", user: "alice")
        let bob = makeSpace("bob-space", user: "bob")
        let model = deskModel(repository: repo, loadSpaces: { userId in
            userId == "bob" ? [bob] : [alice]
        })
        model.start(userId: "bob")
        try await waitUntilEntered(repo.searches, atLeast: 1)
        await repo.searches.releaseAll()
        try await waitUntil { model.spaces.contains { $0.id == "bob-space" } }
        model.acceptSpaceStream([alice])
        #expect(model.signedInId == "bob")
        #expect(model.spaces.map(\.id) == ["bob-space"])
    }

    @Test @MainActor func signOutDuringReloadSpacesDoesNotAssignSpaces() async throws {
        let repo = UndoSpaceRepository()
        let gate = EnterGate()
        let alice = bookmark("alice-row", user: "alice", url: "https://alice.example/a")
        repo.seed(bookmarks: [alice], spaces: [])
        let model = deskModel(repository: repo, loadSpaces: { _ in
            await gate.enter()
            return [makeSpace("alice-space", user: "alice")]
        })
        model.signedInId = "alice"
        let reload = Task { @MainActor in
            await model.reload()
        }
        try await waitUntilEntered(gate, atLeast: 1)
        await model.signOut()
        await gate.releaseAll()
        await reload.value
        #expect(model.spaces.isEmpty)
        #expect(model.bookmarks.isEmpty)
        #expect(model.signedInId.isEmpty)
    }

    @Test @MainActor func emptyWhitespaceUserAndSecondSignOutLeaveBookmarksEmpty() async throws {
        let repo = UndoSpaceRepository()
        let alice = bookmark("alice-row", user: "alice", url: "https://alice.example/a")
        repo.seed(bookmarks: [alice], spaces: [])
        let model = deskModel(repository: repo, title: { _ in nil })
        model.signedInId = "alice"
        model.bookmarks = [alice]
        await model.signOut()
        await model.signOut()
        #expect(model.bookmarks.isEmpty)
        #expect(model.signedInId.isEmpty)

        model.bookmarks = [alice]
        model.signedInId = ""
        await model.reload()
        await model.addBookmark("https://example.com/empty-user")
        #expect(model.bookmarks.isEmpty)
        #expect(repo.currentBookmarks().contains { $0.text.contains("empty-user") } == false)

        model.start(userId: "")
        await Task.yield()
        await Task.yield()
        #expect(model.bookmarks.isEmpty)
        #expect(model.signedInId.isEmpty)

        model.signedInId = " \n"
        await model.addBookmark("https://example.com/blank-user")
        #expect(repo.currentBookmarks().contains { $0.text.contains("blank-user") } == false)
        #expect(model.bookmarks.isEmpty)

        let blank = bookmark("blank-row", user: " \n", url: "https://blank.example/b")
        repo.seed(bookmarks: [alice, blank], spaces: [])
        model.bookmarks = []
        model.start(userId: " \n")
        let deadline = ContinuousClock().now.advanced(by: .seconds(2))
        while ContinuousClock().now < deadline, model.bookmarks.isEmpty {
            await Task.yield()
        }
        #expect(model.bookmarks.isEmpty)
    }

    @Test @MainActor func signOutBeforeTitleReturnsLeavesNoRows() async throws {
        let repo = UndoSpaceRepository()
        let titles = EnterGate()
        let model = deskModel(repository: repo, title: { _ in
            await titles.enter()
            return "Example"
        })
        model.signedInId = "alice"
        let first = model.beginSave("https://example.com/a")
        try await waitUntilEntered(titles, atLeast: 1)
        let secondDone = Mutex(false)
        let second = Task { @MainActor in
            await model.beginSave("https://www.example.com/a/").value
            secondDone.withLock { $0 = true }
        }
        let deadline = ContinuousClock().now.advanced(by: .seconds(30))
        while ContinuousClock().now < deadline {
            if secondDone.withLock({ $0 }) { break }
            await Task.yield()
        }
        #expect(secondDone.withLock { $0 })
        let third = model.beginSave("https://example.com/other")
        try await waitUntilEntered(titles, atLeast: 2)
        await model.signOut()
        #expect(first.isCancelled)
        #expect(third.isCancelled)
        await titles.releaseAll()
        await first.value
        await second.value
        await third.value
        #expect(repo.currentBookmarks().isEmpty)
        #expect(model.bookmarks.isEmpty)
    }

    @Test @MainActor func signOutDuringNoteInsertLeavesNoRow() async throws {
        let repo = SignOutRaceRepository()
        let model = deskModel(repository: repo, title: { _ in nil })
        model.signedInId = "alice"
        let save = model.beginSave("a private note")
        try await waitUntilEntered(repo.inserts, atLeast: 1)
        await model.signOut()
        #expect(save.isCancelled)
        await repo.inserts.releaseAll()
        await save.value
        #expect(repo.currentBookmarks().isEmpty)
        #expect(model.bookmarks.isEmpty)
    }

    @Test @MainActor func unicodeAndPortSavesDedupeWhileSignedIn() async throws {
        #expect(try await overlappingSaveCount("https://example.com/café", "https://EXAMPLE.com/caf%C3%A9/") == 1)
        #expect(try await overlappingSaveCount("https://example.com/a", "https://example.com/a#frag") == 1)
        // DuplicateDetector keeps an explicit port, so :443 is not paired with the portless URL.
        #expect(try await overlappingSaveCount("https://example.com:8443/a", "https://EXAMPLE.com:8443/a/") == 1)
    }

    @Test @MainActor func signOutFinishesTheSaveTaskBeforeTheGateOpens() async throws {
        let repo = UndoSpaceRepository()
        let titles = EnterGate()
        let model = deskModel(repository: repo, title: { _ in
            await titles.enter()
            return "Example"
        })
        model.signedInId = "alice"
        let save = model.beginSave("https://example.com/a")
        try await waitUntilEntered(titles, atLeast: 1)
        await model.signOut()
        #expect(save.isCancelled)
        await titles.releaseAll()
        await save.value
        #expect(repo.currentBookmarks().isEmpty)
        #expect(model.bookmarks.isEmpty)
    }

    @Test @MainActor func signOutFlushesTheDirtyNoteForTheOldBookmark() async throws {
        let repo = SignOutRaceRepository()
        let row = bookmark("n1", user: "alice", url: "https://alice.example/n")
        repo.seed(bookmarks: [row], spaces: [])
        let model = deskModel(repository: repo)
        model.signedInId = "alice"
        model.bookmarks = [row]
        model.selection = [row.id]
        model.notesDraft = "kept for alice"
        let reload = Task { @MainActor in
            await model.reload()
        }
        try await waitUntilEntered(repo.searches, atLeast: 1)
        let signingOut = Task { @MainActor in
            await model.signOut()
        }
        do {
            try await waitUntilEntered(repo.noteWritesGate, atLeast: 1)
        } catch {
            await repo.searches.releaseAll()
            await repo.noteWritesGate.releaseAll()
            await signingOut.value
            await reload.value
            throw error
        }
        #expect(repo.noteWrites.withLock { $0 } == [NoteWrite(id: row.id, notes: "kept for alice")])
        await repo.searches.releaseAll()
        await repo.noteWritesGate.releaseAll()
        await signingOut.value
        await reload.value
        #expect(model.bookmarks.isEmpty)
        #expect(model.spaces.isEmpty)
        #expect(model.signedInId.isEmpty)
    }

    @MainActor
    private func deskModel(
        repository: UndoSpaceRepository,
        title: (@MainActor (String) async -> String?)? = nil,
        loadSpaces: (@MainActor (String) async -> [Space])? = nil
    ) -> MacDeskModel {
        let defaults = UserDefaults(suiteName: "curio.desk.signout." + UUID().uuidString)!
        var hooks = DeskHooks(defaults: defaults)
        if let title { hooks.title = title }
        if let loadSpaces { hooks.loadSpaces = loadSpaces }
        return MacDeskModel(repository: repository, hooks: hooks)
    }

    private func bookmark(_ id: String, user: String, url: String) -> Bookmark {
        Bookmark(id: id, text: url, createdAt: 1, userId: user, url: url)
    }

    private func makeSpace(_ id: String, user: String) -> Space {
        Space(id: id, userId: user, name: id, color: 1, icon: "folder", createdAt: 1)
    }

    @MainActor
    private func overlappingSaveCount(_ left: String, _ right: String) async throws -> Int {
        let repo = UndoSpaceRepository()
        let titles = EnterGate()
        let model = deskModel(repository: repo, title: { _ in
            await titles.enter()
            return "Title"
        })
        model.signedInId = "alice"
        let first = Task { @MainActor in
            await model.addBookmark(left)
        }
        try await waitUntilEntered(titles, atLeast: 1)
        let finished = Mutex(false)
        let second = Task { @MainActor in
            await model.addBookmark(right)
            finished.withLock { $0 = true }
        }
        let deadline = ContinuousClock().now.advanced(by: .seconds(30))
        while ContinuousClock().now < deadline {
            let done = finished.withLock { $0 }
            let titlesEntered = await titles.enteredCount()
            if done || titlesEntered >= 2 { break }
            await Task.yield()
        }
        await titles.releaseAll()
        await first.value
        await second.value
        return repo.currentBookmarks().count
    }

    private func waitUntilEntered(_ gate: EnterGate, atLeast count: Int) async throws {
        let deadline = ContinuousClock().now.advanced(by: .seconds(30))
        while ContinuousClock().now < deadline {
            if await gate.enteredCount() >= count { return }
            await Task.yield()
        }
        throw DeskSignOutWaitError.timedOut
    }

    @MainActor
    private func waitUntil(_ ready: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock().now.advanced(by: .seconds(30))
        while ContinuousClock().now < deadline {
            if ready() { return }
            await Task.yield()
        }
        throw DeskSignOutWaitError.timedOut
    }
}
