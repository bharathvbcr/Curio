import Combine
import Foundation
import SwiftData
import Testing
@testable import Curio

@Suite("BookmarkViewModel derived-state caching")
@MainActor
struct BookmarkViewModelCacheTests {

    // MARK: - Helpers

    private func makeViewModel(
        repository: FakeCacheBookmarkRepository,
        embedder: FakeCacheEmbeddingProvider = FakeCacheEmbeddingProvider()
    ) throws -> BookmarkViewModel {
        let env = AppEnvironment()
        let schema = Schema([BookmarkModel.self, SpaceModel.self, SemanticCacheEntry.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])
        let semanticLayer = OnDeviceSemanticLayer(cacheStore: SemanticCacheStore(modelContainer: container))
        return BookmarkViewModel(
            repository: repository,
            ocrAnalyzer: env.ocrAnalyzer,
            aiAnalyzer: env.aiAnalyzer,
            embeddingService: embedder,
            sourceResolver: env.sourceResolver,
            textGenerator: env.textGenerator,
            grokImageService: env.grokImageService,
            embeddingModelManager: env.embeddingModelManager,
            tokenStore: env.tokenStore,
            chronosFlowBridge: env.chronosFlowBridge,
            liveActivityManager: env.liveActivityManager,
            reminderScheduler: env.reminderScheduler,
            semanticLayer: semanticLayer
        )
    }

    private func flushMainQueue() async {
        // Combine `.receive(on: DispatchQueue.main)` delivers on the next main-queue turn.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
    }

    /// Delivers pending Combine emissions, then awaits the off-main-actor derivations they scheduled.
    private func settle(_ vm: BookmarkViewModel) async {
        await flushMainQueue()
        await vm.waitForPendingDerivations()
    }

    private func makeBookmark(
        id: String,
        text: String = "Bookmark text",
        createdAt: Int64 = 1_000,
        title: String? = nil,
        url: String? = nil,
        summary: String? = nil,
        tags: [String] = [],
        category: String? = nil,
        ocrText: String? = nil,
        isAnalyzed: Bool = false,
        sourceType: SourceType? = nil,
        isDeepAnalyzed: Bool = false,
        isFavorite: Bool = false,
        isSavedForLater: Bool = false,
        spaceId: String? = nil
    ) -> Bookmark {
        Bookmark(
            id: id,
            text: text,
            createdAt: createdAt,
            userId: "u1",
            title: title,
            url: url,
            summary: summary,
            tags: tags,
            category: category,
            ocrText: ocrText,
            isAnalyzed: isAnalyzed,
            sourceType: sourceType,
            isDeepAnalyzed: isDeepAnalyzed,
            isFavorite: isFavorite,
            isSavedForLater: isSavedForLater,
            spaceId: spaceId
        )
    }

    private func makeSpace(id: String, name: String) -> Space {
        Space(
            id: id,
            userId: "u1",
            name: name,
            color: 0xFF1E88E5,
            icon: "folder",
            createdAt: 100
        )
    }

    // MARK: - 1. Caching & Invalidation Regression

    @Test("Repeated reads and unrelated state mutations trigger zero recomputations")
    func repeatedReadsAndUnrelatedMutationsDoNotRecompute() async throws {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let oldMs = nowMs - (20 * 24 * 60 * 60 * 1000)
        let initialBookmarks = [
            makeBookmark(
                id: "b1", text: "Transformers attention paper", createdAt: oldMs,
                url: "https://arxiv.org/abs/1706.03762", tags: ["AI", "ML"],
                category: "Research", ocrText: "Figure 1", isAnalyzed: true,
                sourceType: .ARXIV, isDeepAnalyzed: true, isFavorite: false,
                isSavedForLater: true, spaceId: "sp1"
            ),
            makeBookmark(
                id: "b2", text: "Swift concurrency guide", createdAt: oldMs + 100,
                url: "https://swift.org", tags: ["Swift", "ML"],
                category: "Engineering", isAnalyzed: true,
                sourceType: .GITHUB, isFavorite: true, spaceId: "sp2"
            ),
            makeBookmark(
                id: "b3", text: "Older unstarred link", createdAt: oldMs + 200,
                url: "https://example.com/old", tags: ["Reading"],
                isFavorite: false, spaceId: "sp1"
            ),
            makeBookmark(
                id: "b4", text: "Recent unstarred link", createdAt: nowMs - 1_000,
                url: "https://example.com/recent", tags: ["Swift"],
                isFavorite: false, spaceId: nil
            )
        ]
        let initialSpaces = [
            makeSpace(id: "sp1", name: "Papers"),
            makeSpace(id: "sp2", name: "Code")
        ]

        let repo = FakeCacheBookmarkRepository(bookmarks: initialBookmarks, spaces: initialSpaces)
        let vm = try makeViewModel(repository: repo)
        defer { vm.close() }

        vm.setUserId("u1")
        await settle(vm)

        #expect(vm.bookmarks.count == 4)
        #expect(vm.spaces.first(where: { $0.id == "sp1" })?.count == 2)
        #expect(vm.spaces.first(where: { $0.id == "sp2" })?.count == 1)
        #expect(vm.stats.totalCount == 4)
        #expect(vm.stats.curatedCount == 2)
        #expect(vm.stats.ocrCount == 1)
        #expect(vm.stats.sourceCount == 2)
        #expect(vm.stats.deepAnalyzedCount == 1)
        #expect(vm.stats.favoriteCount == 1)
        #expect(vm.stats.readLaterCount == 1)
        #expect(vm.rediscoverPicks.map(\.id) == ["b1", "b3"])

        let bmCountBefore = vm.bookmarksRecomputeCount
        let spCountBefore = vm.spacesRecomputeCount
        let stCountBefore = vm.statsRecomputeCount
        let rdCountBefore = vm.rediscoverPicksRecomputeCount

        // Repeated reads (simulating multiple SwiftUI body evaluations) must do zero extra work.
        for _ in 0..<10 {
            #expect(vm.bookmarks.count == 4)
            #expect(vm.stats.totalCount == 4)
            #expect(vm.spaces.count == 2)
            #expect(vm.rediscoverPicks.count == 2)
        }

        // Unrelated VM state mutations must not invalidate derived caches.
        vm.dismissSyncBanner()
        vm.clearAnalysisError()
        vm.setThemeSetting(.light)
        vm.setThemeSetting(.dark)
        vm.setAllowAgentWrites(false)
        vm.setAllowAgentWrites(true)

        #expect(vm.bookmarksRecomputeCount == bmCountBefore)
        #expect(vm.spacesRecomputeCount == spCountBefore)
        #expect(vm.statsRecomputeCount == stCountBefore)
        #expect(vm.rediscoverPicksRecomputeCount == rdCountBefore)

        // Filter change recomputes ONLY `bookmarks`.
        vm.setQuickFilter(.favorites)
        await vm.waitForPendingDerivations()
        #expect(vm.bookmarks.map(\.id) == ["b2"])
        #expect(vm.bookmarksRecomputeCount == bmCountBefore + 1)
        #expect(vm.spacesRecomputeCount == spCountBefore)
        #expect(vm.statsRecomputeCount == stCountBefore)
        #expect(vm.rediscoverPicksRecomputeCount == rdCountBefore)

        vm.clearAllFilters()
        vm.updateSearchQuery("transformers")
        await vm.waitForPendingDerivations()
        #expect(vm.bookmarks.map(\.id) == ["b1"])
        #expect(vm.bookmarksRecomputeCount == bmCountBefore + 3)
        #expect(vm.spacesRecomputeCount == spCountBefore)
        #expect(vm.statsRecomputeCount == stCountBefore)
        #expect(vm.rediscoverPicksRecomputeCount == rdCountBefore)

        // `shuffleRediscover` recomputes ONLY `rediscoverPicks`.
        vm.shuffleRediscover()
        await vm.waitForPendingDerivations()
        #expect(vm.rediscoverPicksRecomputeCount == rdCountBefore + 1)
        #expect(vm.bookmarksRecomputeCount == bmCountBefore + 3)
        #expect(vm.spacesRecomputeCount == spCountBefore)
        #expect(vm.statsRecomputeCount == stCountBefore)

        // Updating spaces stream recomputes ONLY `spaces`.
        repo.spacesSubject.send(initialSpaces + [makeSpace(id: "sp3", name: "Notes")])
        await settle(vm)
        #expect(vm.spaces.count == 3)
        #expect(vm.spacesRecomputeCount == spCountBefore + 1)
        #expect(vm.bookmarksRecomputeCount == bmCountBefore + 3)
        #expect(vm.statsRecomputeCount == stCountBefore)
        #expect(vm.rediscoverPicksRecomputeCount == rdCountBefore + 1)
    }

    // MARK: - 2. Single-pass stats parity & tag tie-breaking

    @Test("Single-pass stats preserves insertion-ordered tag tie-breaking and top-8 cap")
    func statsPreservesTagOrderTieBreaking() async throws {
        let items = [
            makeBookmark(id: "1", tags: [" Zebra ", "alpha", "  "], category: "CatA", isAnalyzed: true),
            makeBookmark(id: "2", tags: ["ALPHA", "beta", "gamma", "delta"], category: " CatA "),
            makeBookmark(id: "3", tags: ["epsilon", "zeta", "eta", "theta", "iota"], ocrText: "   "),
            makeBookmark(id: "4", tags: ["beta"], ocrText: "real ocr", sourceType: .DOI, isDeepAnalyzed: true, isFavorite: true, isSavedForLater: true)
        ]
        let repo = FakeCacheBookmarkRepository(bookmarks: items, spaces: [])
        let vm = try makeViewModel(repository: repo)
        defer { vm.close() }

        vm.setUserId("u1")
        await settle(vm)

        let stats = vm.stats
        #expect(stats.totalCount == 4)
        #expect(stats.curatedCount == 1)
        #expect(stats.ocrCount == 1)
        #expect(stats.sourceCount == 1)
        #expect(stats.deepAnalyzedCount == 1)
        #expect(stats.favoriteCount == 1)
        #expect(stats.readLaterCount == 1)
        #expect(stats.categoryCounts == ["CatA": 2])
        #expect(stats.topTags.count == 8)
        // `alpha` (2) before `beta` (2) because `alpha` was first seen in item 1;
        // then count-1 tags in exact first-seen order: zebra, gamma, delta, epsilon, zeta, eta.
        #expect(stats.topTags.map(\.0) == ["alpha", "beta", "zebra", "gamma", "delta", "epsilon", "zeta", "eta"])
        #expect(stats.topTags.map(\.1) == [2, 2, 1, 1, 1, 1, 1, 1])
    }

    // MARK: - 3. Before-and-after 5,000-bookmark benchmark

    @Test("Benchmark: 50 simulated render passes over 5,000 bookmarks and 20 spaces")
    func benchmark5000Bookmarks50RenderPasses() async throws {
        var items: [Bookmark] = []
        items.reserveCapacity(5_000)
        for i in 0..<5_000 {
            items.append(makeBookmark(
                id: String(format: "bm_%05d", i),
                text: "Post content for item \(i) discussing artificial intelligence and systems",
                createdAt: Int64(i / 5),
                title: "Title \(i)",
                url: "https://example.com/\(i)",
                tags: ["tag\(i % 12)", "systems"],
                category: "Cat\(i % 5)",
                ocrText: (i % 6 == 0) ? "OCR \(i)" : nil,
                isAnalyzed: (i % 2 == 0),
                sourceType: (i % 5 == 0) ? .ARXIV : nil,
                isDeepAnalyzed: (i % 9 == 0),
                isFavorite: (i % 7 == 0),
                isSavedForLater: (i % 11 == 0),
                spaceId: (i % 4 == 0) ? nil : "space_\(i % 20)"
            ))
        }
        let spaces = (0..<20).map { makeSpace(id: "space_\($0)", name: "Space \($0)") }

        let repo = FakeCacheBookmarkRepository(bookmarks: items, spaces: spaces)
        let vm = try makeViewModel(repository: repo)
        defer { vm.close() }

        vm.setUserId("u1")
        await settle(vm)
        vm.updateSearchQuery("systems")
        await vm.waitForPendingDerivations()

        // Baseline: uncached computation mirroring the old BookmarkViewModel getters
        // (4 bookmarks + 4 stats + 2 spaces per pass across 50 render passes).
        let baselineStart = ContinuousClock.now
        var baselineChecksum = 0
        for _ in 0..<50 {
            for _ in 0..<4 {
                let filtered = items.filter { item in
                    item.text.range(of: "systems", options: .caseInsensitive) != nil
                }
                baselineChecksum += filtered.count
            }
            for _ in 0..<4 {
                let curated = items.reduce(0) { $1.isAnalyzed ? $0 + 1 : $0 }
                let ocr = items.reduce(0) { !($1.ocrText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) ? $0 + 1 : $0 }
                let src = items.reduce(0) { $1.sourceType != nil ? $0 + 1 : $0 }
                let deep = items.reduce(0) { $1.isDeepAnalyzed ? $0 + 1 : $0 }
                let fav = items.reduce(0) { $1.isFavorite ? $0 + 1 : $0 }
                let later = items.reduce(0) { $1.isSavedForLater ? $0 + 1 : $0 }
                var tagCounts: [String: Int] = [:]
                for b in items {
                    for t in b.tags { tagCounts[t.lowercased(), default: 0] += 1 }
                }
                baselineChecksum += curated + ocr + src + deep + fav + later + tagCounts.count
            }
            for _ in 0..<2 {
                var counts: [String: Int] = [:]
                for b in items { if let sid = b.spaceId { counts[sid, default: 0] += 1 } }
                baselineChecksum += spaces.reduce(0) { $0 + (counts[$1.id] ?? 0) }
            }
        }
        let baselineDuration = ContinuousClock.now - baselineStart

        // Cached: 50 render passes reading BookmarkViewModel cached properties.
        let bmBefore = vm.bookmarksRecomputeCount
        let stBefore = vm.statsRecomputeCount
        let spBefore = vm.spacesRecomputeCount

        let cachedStart = ContinuousClock.now
        var cachedChecksum = 0
        for _ in 0..<50 {
            for _ in 0..<4 { cachedChecksum += vm.bookmarks.count }
            for _ in 0..<4 {
                let s = vm.stats
                cachedChecksum += s.curatedCount + s.ocrCount + s.sourceCount + s.deepAnalyzedCount + s.favoriteCount + s.readLaterCount + s.topTags.count
            }
            for _ in 0..<2 {
                cachedChecksum += vm.spaces.reduce(0) { $0 + $1.count }
            }
        }
        let cachedDuration = ContinuousClock.now - cachedStart

        print("iOS BookmarkViewModel 50-pass benchmark (5,000 bookmarks, 20 spaces): baseline=\(baselineDuration), cached=\(cachedDuration)")

        #expect(vm.bookmarksRecomputeCount == bmBefore)
        #expect(vm.statsRecomputeCount == stBefore)
        #expect(vm.spacesRecomputeCount == spBefore)
        #expect(baselineChecksum > 0)
        #expect(cachedChecksum > 0)
        #expect(cachedDuration < baselineDuration / 5)
    }
}

// MARK: - Test Doubles

private final class FakeCacheBookmarkRepository: BookmarkRepository, @unchecked Sendable {
    let bookmarksSubject: CurrentValueSubject<[Bookmark], Never>
    let spacesSubject: CurrentValueSubject<[Space], Never>

    init(bookmarks: [Bookmark], spaces: [Space]) {
        self.bookmarksSubject = CurrentValueSubject(bookmarks)
        self.spacesSubject = CurrentValueSubject(spaces)
    }

    func getBookmarksFlow(userId: String) -> AnyPublisher<[Bookmark], Never> {
        bookmarksSubject.eraseToAnyPublisher()
    }
    func getBookmarkById(id: String) async -> Bookmark? {
        bookmarksSubject.value.first { $0.id == id }
    }
    func searchBookmarks(userId: String, query: String) async -> [Bookmark] {
        bookmarksSubject.value
    }
    func syncBookmarks(userId: String, fetchNextPage: Bool) async throws {}
    func clearAll(userId: String) async {}
    func updateAnalysisAndTags(id: String, summary: String?, category: String?, tags: [String], entities: String?) async {}
    func updateOcrContent(id: String, ocrText: String?, isOcrScheduled: Bool) async {}
    func addBookmark(userId: String, text: String) async throws -> Bookmark {
        Bookmark(id: "manual", text: text, createdAt: 0, userId: userId)
    }
    func deleteBookmarks(ids: [String]) async {}
    func deleteBookmarks(ids: [String], awaitingCloud: Bool) async {}
    func deleteIfStillSweepable(id: String, url: String, userId: String, awaitingCloud: Bool) async -> Bool { false }
    func updateCategoryForIds(ids: [String], category: String) async {}
    func updateCreatedAt(id: String, createdAt: Int64) async {}
    func swapAddedAt(id1: String, ts1: Int64, id2: String, ts2: Int64) async {}
    func updateSourceInfo(id: String, sourceType: SourceType?, sourceId: String?, sourceTitle: String?, sourceAuthors: String?, sourceAbstract: String?, sourceExtra: String?, referenceCount: Int) async {}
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
    func restoreBookmarks(_ bookmarks: [Bookmark], embeddings: [String: Data]) async {}
    func mergeDuplicates(keeperId: String, duplicateIds: [String]) async -> Bookmark? { nil }
    func embedding(for id: String) async -> Data? { nil }
    func updateNotes(id: String, notes: String?) async {}
    func getSpacesFlow(userId: String) -> AnyPublisher<[Space], Never> {
        spacesSubject.eraseToAnyPublisher()
    }
    func createSpace(userId: String, name: String, color: Int64, icon: String, description: String, rules: SpaceRules, isPinned: Bool) async -> Space {
        Space(id: UUID().uuidString, userId: userId, name: name, color: color, icon: icon, createdAt: 0)
    }
    func updateSpace(id: String, name: String, color: Int64, icon: String, description: String, rules: SpaceRules, isPinned: Bool) async {}
    func deleteSpace(id: String) async {}
    func setSpacePinned(id: String, pinned: Bool) async {}
    func reorderSpaces(ids: [String]) async {}
    func assignToSpace(ids: [String], spaceId: String?) async {}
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

private struct FakeCacheEmbeddingProvider: EmbeddingProvider {
    func embedDocument(_ bookmark: Bookmark) async -> [Float]? { nil }
    func embedQuery(_ query: String) async -> [Float]? { nil }
    func isOnDevice() -> Bool { true }
}
