import Foundation
import Observation

/// Background actor executing macOS desk filtering, sorting, single-pass sidebar scope counting,
/// and Space ordering/indexing off the main actor.
actor MacDeskDerivationWorker {

    /// Optional hook invoked before each derivation (used by concurrency tests to inject
    /// deterministic suspension points without wall-clock sleeps).
    private let beforeCompute: (@Sendable () async -> Void)?

    init(beforeCompute: (@Sendable () async -> Void)? = nil) {
        self.beforeCompute = beforeCompute
    }

    /// Filters and sorts `bookmarks` for the active `scope`, `query`, and `sort`.
    /// Returns `nil` if the current `Task` was cancelled before completion.
    func computeVisible(
        bookmarks: [Bookmark],
        scope: DeskScope,
        query: String,
        sort: DeskSort
    ) async -> [Bookmark]? {
        if let beforeCompute { await beforeCompute() }
        if Task.isCancelled { return nil }

        var matched: [Bookmark] = []
        matched.reserveCapacity(bookmarks.count)
        for (index, bookmark) in bookmarks.enumerated() {
            if (index & 255) == 0 && Task.isCancelled { return nil }
            if MacDeskLibrary.matches(bookmark, scope: scope) && MacDeskLibrary.matchesQuery(bookmark, query: query) {
                matched.append(bookmark)
            }
        }
        if Task.isCancelled { return nil }
        return MacDeskLibrary.sorted(matched, by: sort)
    }

    /// Computes all sidebar and per-Space counts in a single pass over `bookmarks`.
    /// Returns `nil` if the current `Task` was cancelled before completion.
    func computeScopeCounts(bookmarks: [Bookmark]) async -> [DeskScope: Int]? {
        if let beforeCompute { await beforeCompute() }
        if Task.isCancelled { return nil }

        var counts: [DeskScope: Int] = [
            .library: bookmarks.count,
            .favorites: 0,
            .later: 0,
            .unfiled: 0,
            .annotated: 0
        ]
        for (index, bookmark) in bookmarks.enumerated() {
            if (index & 255) == 0 && Task.isCancelled { return nil }
            if bookmark.isFavorite { counts[.favorites, default: 0] += 1 }
            if bookmark.isSavedForLater { counts[.later, default: 0] += 1 }
            if let spaceId = bookmark.spaceId {
                counts[.space(spaceId), default: 0] += 1
            } else {
                counts[.unfiled, default: 0] += 1
            }
            if MacDeskLibrary.nonempty(bookmark.notes) != nil {
                counts[.annotated, default: 0] += 1
            }
        }
        if Task.isCancelled { return nil }
        return counts
    }

    /// Computes both the display-ordered Spaces array and an `O(1)` lookup dictionary keyed by id.
    /// Returns `nil` if the current `Task` was cancelled before completion.
    func computeSpaces(spaces: [Space]) async -> (ordered: [Space], byId: [String: Space])? {
        if let beforeCompute { await beforeCompute() }
        if Task.isCancelled { return nil }
        let ordered = MacDeskLibrary.orderedSpaces(spaces)
        if Task.isCancelled { return nil }
        let byId = Dictionary(spaces.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        return (ordered, byId)
    }
}

/// `@MainActor @Observable` store for `MacDeskView` that caches derived library snapshots
/// (`visible`, `orderedSpaces`, `spacesById`, `scopeCounts`) and recomputes them asynchronously
/// on `MacDeskDerivationWorker` with monotonic generation guards.
@MainActor
@Observable
final class MacDeskStore {

    @ObservationIgnored private static let emptyScopeCounts: [DeskScope: Int] = [
        .library: 0,
        .favorites: 0,
        .later: 0,
        .unfiled: 0,
        .annotated: 0
    ]

    // MARK: - Source inputs

    private(set) var rawBookmarks: [Bookmark] = []
    private(set) var rawSpaces: [Space] = []
    private(set) var scope: DeskScope = .library
    private(set) var query: String = ""
    private(set) var sort: DeskSort = .newest

    // MARK: - Cached derived snapshots

    private(set) var visible: [Bookmark] = []
    private(set) var orderedSpaces: [Space] = []
    private(set) var spacesById: [String: Space] = [:]
    private(set) var scopeCounts: [DeskScope: Int] = MacDeskStore.emptyScopeCounts

    // MARK: - Off-main-actor worker & generation-guarded pipelines

    @ObservationIgnored private let worker: MacDeskDerivationWorker

    @ObservationIgnored private var visibleGeneration: UInt64 = 0
    @ObservationIgnored private var visibleTask: Task<Void, Never>?

    @ObservationIgnored private var scopeCountsGeneration: UInt64 = 0
    @ObservationIgnored private var scopeCountsTask: Task<Void, Never>?

    @ObservationIgnored private var spacesGeneration: UInt64 = 0
    @ObservationIgnored private var spacesTask: Task<Void, Never>?

    init(worker: MacDeskDerivationWorker = MacDeskDerivationWorker()) {
        self.worker = worker
    }

    deinit {
        visibleTask?.cancel()
        scopeCountsTask?.cancel()
        spacesTask?.cancel()
    }

    /// Returns the cached count for `scope` in `O(1)`.
    func count(for scope: DeskScope) -> Int {
        scopeCounts[scope] ?? 0
    }

    // MARK: - Input updates

    func updateBookmarks(_ bookmarks: [Bookmark]) {
        rawBookmarks = bookmarks
        scheduleVisibleDerivation()
        scheduleScopeCountsDerivation()
    }

    func updateSpaces(_ spaces: [Space]) {
        rawSpaces = spaces
        scheduleSpacesDerivation()
    }

    func updateScope(_ nextScope: DeskScope) {
        guard scope != nextScope else { return }
        scope = nextScope
        scheduleVisibleDerivation()
    }

    func updateQuery(_ nextQuery: String) {
        guard query != nextQuery else { return }
        query = nextQuery
        scheduleVisibleDerivation()
    }

    func updateSort(_ nextSort: DeskSort) {
        guard sort != nextSort else { return }
        sort = nextSort
        scheduleVisibleDerivation()
    }

    func updateFilter(scope nextScope: DeskScope, query nextQuery: String, sort nextSort: DeskSort) {
        guard scope != nextScope || query != nextQuery || sort != nextSort else { return }
        scope = nextScope
        query = nextQuery
        sort = nextSort
        scheduleVisibleDerivation()
    }

    // MARK: - Lifecycle

    /// Cancels all in-flight derivation tasks and advances generations so no late result publishes.
    func cancelAll() {
        visibleGeneration &+= 1
        scopeCountsGeneration &+= 1
        spacesGeneration &+= 1
        visibleTask?.cancel()
        visibleTask = nil
        scopeCountsTask?.cancel()
        scopeCountsTask = nil
        spacesTask?.cancel()
        spacesTask = nil
    }

    /// Cancels in-flight tasks and resets all source and derived state (e.g. on sign-out).
    func reset() {
        cancelAll()
        rawBookmarks = []
        rawSpaces = []
        scope = .library
        query = ""
        visible = []
        orderedSpaces = []
        spacesById = [:]
        scopeCounts = Self.emptyScopeCounts
    }

    /// Awaits all currently scheduled derivation tasks (used by unit tests for deterministic assertions).
    func waitForPendingDerivations() async {
        await visibleTask?.value
        await scopeCountsTask?.value
        await spacesTask?.value
    }

    // MARK: - Private pipeline schedulers

    private func scheduleVisibleDerivation() {
        visibleGeneration &+= 1
        let generation = visibleGeneration
        visibleTask?.cancel()
        let bookmarksSnapshot = rawBookmarks
        let currentScope = scope
        let currentQuery = query
        let currentSort = sort
        let worker = self.worker
        visibleTask = Task { [weak self] in
            guard let derived = await worker.computeVisible(
                bookmarks: bookmarksSnapshot,
                scope: currentScope,
                query: currentQuery,
                sort: currentSort
            ) else { return }
            guard let self, !Task.isCancelled, self.visibleGeneration == generation else { return }
            self.visible = derived
        }
    }

    private func scheduleScopeCountsDerivation() {
        scopeCountsGeneration &+= 1
        let generation = scopeCountsGeneration
        scopeCountsTask?.cancel()
        let bookmarksSnapshot = rawBookmarks
        let worker = self.worker
        scopeCountsTask = Task { [weak self] in
            guard let derived = await worker.computeScopeCounts(bookmarks: bookmarksSnapshot) else { return }
            guard let self, !Task.isCancelled, self.scopeCountsGeneration == generation else { return }
            self.scopeCounts = derived
        }
    }

    private func scheduleSpacesDerivation() {
        spacesGeneration &+= 1
        let generation = spacesGeneration
        spacesTask?.cancel()
        let spacesSnapshot = rawSpaces
        let worker = self.worker
        spacesTask = Task { [weak self] in
            guard let derived = await worker.computeSpaces(spaces: spacesSnapshot) else { return }
            guard let self, !Task.isCancelled, self.spacesGeneration == generation else { return }
            self.orderedSpaces = derived.ordered
            self.spacesById = derived.byId
        }
    }
}
