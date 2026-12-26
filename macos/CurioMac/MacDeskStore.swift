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

    /// Filters and sorts `bookmarks` for the active `scope`, `query`, `sort`, and `direction`
    /// (the same pass as `MacDeskLibrary.visible`, with cooperative cancellation checks).
    /// Returns `nil` if the current `Task` was cancelled before completion.
    func computeVisible(
        bookmarks: [Bookmark],
        scope: DeskScope,
        query: String,
        spaces: [Space] = [],
        sort: DeskSort,
        direction: DeskSortDirection = .descending
    ) async -> [Bookmark]? {
        if let beforeCompute { await beforeCompute() }
        return MacDeskLibrary.visible(
            bookmarks, scope: scope, query: query, spaces: spaces, sort: sort, direction: direction,
            isCancelled: { Task.isCancelled }
        )
    }

    /// Groups an already sorted list into its date sections.
    func computeSections(_ visible: [Bookmark], sort: DeskSort) -> [DeskSection] {
        MacDeskLibrary.sections(visible, sort: sort)
    }

    /// Computes all sidebar and per-Space counts in a single pass over `bookmarks`.
    /// Returns `nil` if the current `Task` was cancelled before completion.
    func computeScopeCounts(bookmarks: [Bookmark]) async -> ScopeCounts? {
        if let beforeCompute { await beforeCompute() }
        if Task.isCancelled { return nil }
        let counts = MacDeskLibrary.scopeCounts(bookmarks)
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
        return (ordered, MacDeskLibrary.spacesById(spaces))
    }
}

/// Where `MacDeskStore` runs its passes. The app uses `background`, so a keystroke never filters
/// the whole library on the main actor. `immediate` publishes before `update` returns.
enum MacDeskDerivationMode: Sendable {
    case immediate
    case background
}

/// `@MainActor @Observable` cache behind `MacDeskModel`: it holds the desk's source inputs
/// (bookmarks, spaces, scope, query, sort, direction) and caches derived library snapshots
/// (`visible`, `visibleIds`, `sections`, `orderedSpaces`, `spacesById`, `scopeCounts`).
///
/// Each derived output is recomputed only when its exact source inputs change, so unrelated
/// SwiftUI state changes (notes typing, selection, research draft) trigger zero full-library
/// filter, sort, or count passes. In `background` mode recomputation runs on `MacDeskDerivationWorker`
/// with monotonic generation guards, so a stale completion never overwrites a newer snapshot.
@MainActor
@Observable
final class MacDeskStore {

    // MARK: - Source inputs

    private(set) var rawBookmarks: [Bookmark] = []
    private(set) var rawSpaces: [Space] = []
    private(set) var scope: DeskScope = .library
    private(set) var query: String = ""
    private(set) var sort: DeskSort
    private(set) var direction: DeskSortDirection

    // MARK: - Cached derived snapshots

    private(set) var visible: [Bookmark] = []
    private(set) var visibleIds: [String] = []
    private(set) var sections: [DeskSection] = []
    private(set) var orderedSpaces: [Space] = []
    private(set) var spacesById: [String: Space] = [:]
    private(set) var scopeCounts: ScopeCounts = .empty

    /// Diagnostic derivation counters (non-observed) for regression and benchmark tests: each
    /// counts how many times its pipeline was (re)scheduled because an exact input changed.
    @ObservationIgnored private(set) var visibleRecomputeCount: Int = 0
    @ObservationIgnored private(set) var spacesRecomputeCount: Int = 0
    @ObservationIgnored private(set) var scopeCountsRecomputeCount: Int = 0

    // MARK: - Off-main-actor worker & generation-guarded pipelines

    @ObservationIgnored private let worker: MacDeskDerivationWorker

    @ObservationIgnored private var visibleGeneration: UInt64 = 0
    @ObservationIgnored private var visibleTask: Task<Void, Never>?

    @ObservationIgnored private var scopeCountsGeneration: UInt64 = 0
    @ObservationIgnored private var scopeCountsTask: Task<Void, Never>?

    @ObservationIgnored private var spacesGeneration: UInt64 = 0
    @ObservationIgnored private var spacesTask: Task<Void, Never>?

    /// Set by `cancelAll()`: cancelled pipelines may have left snapshots behind their inputs, so the
    /// next input update re-derives everything even if that particular input is unchanged.
    @ObservationIgnored private var derivationsInvalidated = false

    @ObservationIgnored private let mode: MacDeskDerivationMode

    /// Called after `visible` and `visibleIds` publish, with the ids now on screen.
    @ObservationIgnored var onVisiblePublished: (@MainActor ([String]) -> Void)?

    init(
        sort: DeskSort = .added,
        direction: DeskSortDirection = .descending,
        mode: MacDeskDerivationMode = .background,
        worker: MacDeskDerivationWorker = MacDeskDerivationWorker()
    ) {
        self.sort = sort
        self.direction = direction
        self.mode = mode
        self.worker = worker
    }

    deinit {
        visibleTask?.cancel()
        scopeCountsTask?.cancel()
        spacesTask?.cancel()
    }

    /// Returns the cached count for `scope` in `O(1)`.
    func count(for scope: DeskScope) -> Int {
        scopeCounts.count(for: scope)
    }

    // MARK: - Input updates

    func updateBookmarks(_ next: [Bookmark]) {
        update(bookmarks: next)
    }

    func updateSpaces(_ next: [Space]) {
        update(spaces: next)
    }

    func updateScope(_ next: DeskScope) {
        update(scope: next)
    }

    func updateQuery(_ next: String) {
        update(query: next)
    }

    func updateSort(_ next: DeskSort, direction: DeskSortDirection? = nil) {
        update(sort: next, direction: direction)
    }

    /// Applies several input changes at once, scheduling each derived pipeline at most once.
    func update(
        bookmarks: [Bookmark]? = nil,
        spaces: [Space]? = nil,
        scope: DeskScope? = nil,
        query: String? = nil,
        sort: DeskSort? = nil,
        direction: DeskSortDirection? = nil
    ) {
        var bookmarksChanged = false
        var spacesChanged = false
        var filterOrSortChanged = false

        if let bookmarks, bookmarks != rawBookmarks {
            rawBookmarks = bookmarks
            bookmarksChanged = true
        }
        if let spaces, spaces != rawSpaces {
            rawSpaces = spaces
            spacesChanged = true
        }
        if let scope, scope != self.scope {
            self.scope = scope
            filterOrSortChanged = true
        }
        if let query, query != self.query {
            self.query = query
            filterOrSortChanged = true
        }
        if let sort, sort != self.sort {
            self.sort = sort
            filterOrSortChanged = true
        }
        if let direction, direction != self.direction {
            self.direction = direction
            filterOrSortChanged = true
        }
        // Only `in:"Name"` reads the spaces, so any other query leaves the list alone.
        if spacesChanged, DeskQuery.parse(self.query).spaceName != nil {
            filterOrSortChanged = true
        }

        if derivationsInvalidated {
            derivationsInvalidated = false
            scheduleScopeCountsDerivation()
            scheduleSpacesDerivation()
            scheduleVisibleDerivation()
            return
        }
        if bookmarksChanged { scheduleScopeCountsDerivation() }
        if spacesChanged { scheduleSpacesDerivation() }
        if bookmarksChanged || filterOrSortChanged { scheduleVisibleDerivation() }
    }

    /// Re-derives the list although no input changed. `Today` and `Yesterday` move at midnight.
    func refreshVisible() {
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
        derivationsInvalidated = true
    }

    /// Cancels in-flight tasks and resets all source and derived state (e.g. on sign-out).
    /// The `sort` and `direction` preferences are kept.
    func reset() {
        cancelAll()
        rawBookmarks = []
        rawSpaces = []
        scope = .library
        query = ""
        visible = []
        visibleIds = []
        sections = []
        orderedSpaces = []
        spacesById = [:]
        scopeCounts = .empty
        // Every snapshot now matches its (empty) inputs again.
        derivationsInvalidated = false
    }

    /// Awaits all currently scheduled derivation tasks (used by unit tests for deterministic assertions).
    func waitForPendingDerivations() async {
        await visibleTask?.value
        await scopeCountsTask?.value
        await spacesTask?.value
    }

    // MARK: - Private pipeline schedulers

    private func scheduleVisibleDerivation() {
        visibleRecomputeCount += 1
        visibleGeneration &+= 1
        let generation = visibleGeneration
        visibleTask?.cancel()
        if mode == .immediate {
            let derived = MacDeskLibrary.visible(
                rawBookmarks, scope: scope, query: query, spaces: rawSpaces, sort: sort, direction: direction
            )
            publishVisible(derived, sections: MacDeskLibrary.sections(derived, sort: sort))
            return
        }
        let bookmarksSnapshot = rawBookmarks
        let spacesSnapshot = rawSpaces
        let currentScope = scope
        let currentQuery = query
        let currentSort = sort
        let currentDirection = direction
        let worker = self.worker
        visibleTask = Task { [weak self] in
            guard let derived = await worker.computeVisible(
                bookmarks: bookmarksSnapshot,
                scope: currentScope,
                query: currentQuery,
                spaces: spacesSnapshot,
                sort: currentSort,
                direction: currentDirection
            ) else { return }
            let sections = await worker.computeSections(derived, sort: currentSort)
            guard let self, !Task.isCancelled, self.visibleGeneration == generation else { return }
            self.publishVisible(derived, sections: sections)
        }
    }

    private func publishVisible(_ derived: [Bookmark], sections: [DeskSection]) {
        visible = derived
        self.sections = sections
        visibleIds = derived.map(\.id)
        onVisiblePublished?(visibleIds)
    }

    private func scheduleScopeCountsDerivation() {
        scopeCountsRecomputeCount += 1
        scopeCountsGeneration &+= 1
        let generation = scopeCountsGeneration
        scopeCountsTask?.cancel()
        if mode == .immediate {
            scopeCounts = MacDeskLibrary.scopeCounts(rawBookmarks)
            return
        }
        let bookmarksSnapshot = rawBookmarks
        let worker = self.worker
        scopeCountsTask = Task { [weak self] in
            guard let derived = await worker.computeScopeCounts(bookmarks: bookmarksSnapshot) else { return }
            guard let self, !Task.isCancelled, self.scopeCountsGeneration == generation else { return }
            self.scopeCounts = derived
        }
    }

    private func scheduleSpacesDerivation() {
        spacesRecomputeCount += 1
        spacesGeneration &+= 1
        let generation = spacesGeneration
        spacesTask?.cancel()
        if mode == .immediate {
            orderedSpaces = MacDeskLibrary.orderedSpaces(rawSpaces)
            spacesById = MacDeskLibrary.spacesById(rawSpaces)
            return
        }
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
