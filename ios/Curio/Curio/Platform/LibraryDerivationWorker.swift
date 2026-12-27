import Foundation

/// Immutable, `Sendable` snapshot of all inputs required to compute the iOS filtered bookmark feed.
struct LibraryFeedFilterInput: Sendable, Equatable {
    let rawBookmarks: [Bookmark]
    let searchQuery: String
    let selectedCategory: String?
    let selectedTag: String?
    let searchMode: SearchMode
    let semanticResults: [Bookmark]
    let quickFilter: QuickFilter
    let libraryFilter: LibraryFilter
    let selectedSpaceId: String?
}

/// Off-main-actor worker that computes derived library views (`bookmarks`, `spaces`, `stats`,
/// `rediscoverPicks`) for `BookmarkViewModel`. All inputs and outputs are `Sendable` value types
/// and every pipeline checks cooperative `Task` cancellation so superseded work exits early.
actor LibraryDerivationWorker {

    /// Optional hook invoked before each derivation (used by concurrency tests to inject
    /// deterministic suspension points without relying on wall-clock sleeps).
    private let beforeCompute: (@Sendable () async -> Void)?

    init(beforeCompute: (@Sendable () async -> Void)? = nil) {
        self.beforeCompute = beforeCompute
    }

    /// Computes the filtered feed matching `BookmarkViewModel`'s 5-input predicate.
    /// Returns `nil` if the current `Task` was cancelled before completion.
    func computeBookmarks(input: LibraryFeedFilterInput) async -> [Bookmark]? {
        if let beforeCompute { await beforeCompute() }
        if Task.isCancelled { return nil }
        return Self.filterBookmarks(input, checkCancellation: true)
    }

    /// Computes user-created Spaces with live membership counts.
    /// Returns `nil` if the current `Task` was cancelled before completion.
    func computeSpaces(
        userId: String?,
        rawBookmarks: [Bookmark],
        rawSpaces: [Space]
    ) async -> [Space]? {
        if let beforeCompute { await beforeCompute() }
        if Task.isCancelled { return nil }
        return Self.deriveSpaces(
            userId: userId,
            rawBookmarks: rawBookmarks,
            rawSpaces: rawSpaces,
            checkCancellation: true
        )
    }

    /// Computes aggregated `CurioStats` in a single pass over `rawBookmarks`.
    /// Returns `nil` if the current `Task` was cancelled before completion.
    func computeStats(rawBookmarks: [Bookmark]) async -> CurioStats? {
        if let beforeCompute { await beforeCompute() }
        if Task.isCancelled { return nil }
        return Self.aggregateStats(rawBookmarks: rawBookmarks, checkCancellation: true)
    }

    /// Computes the rotating rediscovery picks window.
    /// Returns `nil` if the current `Task` was cancelled before completion.
    func computeRediscoverPicks(
        rawBookmarks: [Bookmark],
        offset: Int,
        nowMillis: Int64,
        minAgeMs: Int64,
        batchSize: Int
    ) async -> [Bookmark]? {
        if let beforeCompute { await beforeCompute() }
        if Task.isCancelled { return nil }
        return Self.deriveRediscoverPicks(
            rawBookmarks: rawBookmarks,
            offset: offset,
            nowMillis: nowMillis,
            minAgeMs: minAgeMs,
            batchSize: batchSize,
            checkCancellation: true
        )
    }

    // MARK: - Pure derivation helpers (shared between actor methods and tests)

    /// Verbatim port of the Kotlin 5-input feed filter predicate.
    nonisolated static func filterBookmarks(
        _ input: LibraryFeedFilterInput,
        checkCancellation: Bool = false
    ) -> [Bookmark]? {
        let query = input.searchQuery
        let isQueryBlank = query.isBlank
        let category = input.selectedCategory
        let tag = input.selectedTag
        let mode = input.searchMode
        let quick = input.quickFilter
        let library = input.libraryFilter
        let spaceId = input.selectedSpaceId

        let base = (mode == .semantic && !isQueryBlank) ? input.semanticResults : input.rawBookmarks
        var filtered: [Bookmark] = []
        filtered.reserveCapacity(base.count)

        for (index, item) in base.enumerated() {
            if checkCancellation && (index & 255) == 0 && Task.isCancelled {
                return nil
            }

            let matchQuery = mode == .semantic || isQueryBlank ||
                item.text.containsCI(query) ||
                (item.title?.containsCI(query) ?? false) ||
                (item.url?.containsCI(query) ?? false) ||
                (item.summary?.containsCI(query) ?? false) ||
                (item.ocrText?.containsCI(query) ?? false) ||
                (item.sourceTitle?.containsCI(query) ?? false) ||
                (item.sourceAbstract?.containsCI(query) ?? false) ||
                item.tags.contains { $0.containsCI(query) }

            if !matchQuery { continue }

            let matchCategory = category == nil || (item.category?.caseInsensitiveEquals(category!) ?? false)
            if !matchCategory { continue }

            let matchTag = tag == nil || item.tags.contains { $0.caseInsensitiveEquals(tag!) }
            if !matchTag { continue }

            let matchQuick: Bool
            switch quick {
            case .all: matchQuick = true
            case .favorites: matchQuick = item.isFavorite
            // The Kotlin `READ_LATER` case maps to the Swift enum's `.saved`.
            case .saved: matchQuick = item.isSavedForLater
            // The Swift `QuickFilter` defines three extra pills the Kotlin VM never had
            // (`.unread`/`.papers`/`.code`), with parity-preserving definitions.
            case .unread: matchQuick = !item.isAnalyzed
            case .papers: matchQuick = item.sourceType == .ARXIV || item.sourceType == .DOI
            case .code: matchQuick = item.sourceType == .GITHUB || item.sourceType == .HUGGING_FACE
            }
            if !matchQuick { continue }

            if let spaceId, item.spaceId != spaceId { continue }

            let matchLibrary: Bool
            switch library {
            case .all: matchLibrary = true
            case .hasOCR: matchLibrary = !(item.ocrText?.isBlank ?? true)
            case .hasSource: matchLibrary = item.sourceType != nil
            case .deepAnalyzed: matchLibrary = item.isDeepAnalyzed
            }
            if !matchLibrary { continue }

            filtered.append(item)
        }

        return filtered
    }

    /// Combines `rawSpaces` with live membership counts from `rawBookmarks`.
    nonisolated static func deriveSpaces(
        userId: String?,
        rawBookmarks: [Bookmark],
        rawSpaces: [Space],
        checkCancellation: Bool = false
    ) -> [Space]? {
        if userId == nil { return [] }
        var counts: [String: Int] = [:]
        for (index, bookmark) in rawBookmarks.enumerated() {
            if checkCancellation && (index & 255) == 0 && Task.isCancelled {
                return nil
            }
            if let sid = bookmark.spaceId {
                counts[sid, default: 0] += 1
            }
        }
        if checkCancellation && Task.isCancelled { return nil }
        return rawSpaces.map { space in
            Space(
                id: space.id, userId: space.userId, name: space.name, color: space.color,
                icon: space.icon, createdAt: space.createdAt, count: counts[space.id] ?? 0,
                description: space.description, isPinned: space.isPinned,
                sortIndex: space.sortIndex, rules: space.rules
            )
        }
    }

    /// Single-pass aggregation of all `CurioStats` counters, category counts, and insertion-ordered
    /// top tags (preserving Kotlin `LinkedHashMap` + stable `sortedByDescending` tie-breaking).
    nonisolated static func aggregateStats(
        rawBookmarks: [Bookmark],
        checkCancellation: Bool = false
    ) -> CurioStats? {
        var curated = 0
        var ocr = 0
        var withSource = 0
        var deepAnalyzed = 0
        var favorites = 0
        var readLater = 0
        var counts: [String: Int] = [:]
        var tagsMap: [String: Int] = [:]
        var tagOrder: [String] = []

        for (index, item) in rawBookmarks.enumerated() {
            if checkCancellation && (index & 255) == 0 && Task.isCancelled {
                return nil
            }
            if item.isAnalyzed { curated += 1 }
            if !(item.ocrText?.isBlank ?? true) { ocr += 1 }
            if item.sourceType != nil { withSource += 1 }
            if item.isDeepAnalyzed { deepAnalyzed += 1 }
            if item.isFavorite { favorites += 1 }
            if item.isSavedForLater { readLater += 1 }

            if let cat = item.category?.trimmingCharacters(in: .whitespacesAndNewlines), !cat.isEmpty {
                counts[cat, default: 0] += 1
            }
            for tag in item.tags {
                let normalized = tag.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
                if normalized.isEmpty { continue }
                if tagsMap[normalized] == nil { tagOrder.append(normalized) }
                tagsMap[normalized, default: 0] += 1
            }
        }

        if checkCancellation && Task.isCancelled { return nil }

        let topTags = tagOrder.enumerated()
            .sorted { a, b in
                let ca = tagsMap[a.element] ?? 0
                let cb = tagsMap[b.element] ?? 0
                if ca != cb { return ca > cb }
                return a.offset < b.offset
            }
            .prefix(8)
            .map { ($0.element, tagsMap[$0.element] ?? 0) }

        return CurioStats(
            totalCount: rawBookmarks.count,
            curatedCount: curated,
            ocrCount: ocr,
            categoryCounts: counts,
            topTags: Array(topTags),
            sourceCount: withSource,
            deepAnalyzedCount: deepAnalyzed,
            favoriteCount: favorites,
            readLaterCount: readLater
        )
    }

    /// The saves worth resurfacing: not starred, with a source link, saved at least `minAgeMs` ago,
    /// oldest first. "Saved" is `addedAt` (the date the card shows), not the post's `createdAt`.
    nonisolated static func rediscoverCandidates(
        _ rawBookmarks: [Bookmark],
        nowMillis: Int64,
        minAgeMs: Int64,
        checkCancellation: Bool = false
    ) -> [Bookmark]? {
        let cutoff = nowMillis - minAgeMs
        var candidates: [Bookmark] = []
        for (index, item) in rawBookmarks.enumerated() {
            if checkCancellation && (index & 255) == 0 && Task.isCancelled {
                return nil
            }
            if !item.isFavorite && !(item.url?.isBlank ?? true) && item.addedAt <= cutoff {
                candidates.append(item)
            }
        }
        if checkCancellation && Task.isCancelled { return nil }
        candidates.sort { $0.addedAt < $1.addedAt }
        return candidates
    }

    /// Selects a rotating batch of `rediscoverCandidates`.
    nonisolated static func deriveRediscoverPicks(
        rawBookmarks: [Bookmark],
        offset: Int,
        nowMillis: Int64,
        minAgeMs: Int64,
        batchSize: Int,
        checkCancellation: Bool = false
    ) -> [Bookmark]? {
        guard let candidates = rediscoverCandidates(
            rawBookmarks, nowMillis: nowMillis, minAgeMs: minAgeMs, checkCancellation: checkCancellation
        ) else { return nil }
        if candidates.isEmpty || batchSize <= 0 { return [] }
        let start = ((offset % candidates.count) + candidates.count) % candidates.count
        return (0..<min(batchSize, candidates.count)).map {
            candidates[(start + $0) % candidates.count]
        }
    }
}

// MARK: - Local string helpers
//
// Kotlin `contains(query, ignoreCase = true)` / `equals(x, ignoreCase = true)` are ASCII/locale-
// independent case-insensitive comparisons. Mirror with `.caseInsensitive` (NOT
// `localizedStandardContains`, per CONVENTIONS §6 search semantics). Blankness uses the shared
// `String.isBlank` helper (`Domain/String+Blank.swift`).

private extension String {
    /// Mirrors Kotlin `contains(other, ignoreCase = true)`.
    func containsCI(_ other: String) -> Bool {
        range(of: other, options: .caseInsensitive) != nil
    }

    /// Mirrors Kotlin `equals(other, ignoreCase = true)`.
    func caseInsensitiveEquals(_ other: String) -> Bool {
        compare(other, options: .caseInsensitive) == .orderedSame
    }
}
