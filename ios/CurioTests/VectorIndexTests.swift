import Foundation
import SwiftData
import Testing
@testable import Curio

/// Thread-safe counter / recorder for unit tests under Swift 6 strict concurrency.
private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ initial: Value) {
        self.value = initial
    }

    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }

    var current: Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// Synchronous helper to read `Thread.isMainThread` without triggering Swift 6's
/// `@available(*, noasync)` error on direct `Thread.isMainThread` calls in async contexts.
private func currentThreadIsMain() -> Bool {
    Thread.isMainThread
}

/// Unit tests covering the incremental in-memory `VectorIndex` actor, `BookmarkRepositoryImpl`
/// mutation coherence, multi-user isolation, memory-pressure eviction, cooperative cancellation,
/// and off-`@MainActor` execution for both vector search and MMR compression.
@Suite("VectorIndex & Off-MainActor Semantic Pipeline")
struct VectorIndexTests {

    // MARK: - Helpers

    private func makeStack() throws -> (BookmarkStore, BookmarkRepositoryImpl, LockedBox<[String: Int]>) {
        let schema = Schema([BookmarkModel.self, SpaceModel.self])
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let store = BookmarkStore(modelContainer: container)
        let spaceStore = SpaceStore(modelContainer: container)
        let tokenStore = TokenStore()
        let loadCounts = LockedBox<[String: Int]>([:])

        let index = VectorIndex(
            loader: { userId in
                loadCounts.withLock { $0[userId, default: 0] += 1 }
                let rows = await store.getIdsAndEmbeddings(userId: userId)
                return rows.compactMap { row in
                    guard let bytes = row.embedding else { return nil }
                    return (row.id, bytes)
                }
            },
            observeMemoryPressure: false
        )

        let http = HTTPClient()
        let baseURL = URL(string: "https://mock.test/")!
        let repo = BookmarkRepositoryImpl(
            api: XBookmarksApiClient(http: http, baseURL: baseURL),
            store: store,
            spaceStore: spaceStore,
            tokenStore: tokenStore,
            firebaseSyncManager: NoOpBookmarkCloudMirror(),
            authApi: XAuthApiClient(http: http, baseURL: baseURL),
            vectorIndex: index
        )
        return (store, repo, loadCounts)
    }

    private func seedBookmarks(
        _ items: [(bookmark: Bookmark, embedding: [Float]?)],
        into store: BookmarkStore
    ) async {
        await store.insertBookmarks(items.map(\.bookmark))
        let updates: [(String, Data)] = items.compactMap { item in
            guard let emb = item.embedding else { return nil }
            return (item.bookmark.id, VectorSearch.floatArrayToData(emb))
        }
        if !updates.isEmpty {
            await store.updateEmbeddings(updates: updates)
        }
    }

    private func makeBookmark(
        id: String,
        userId: String,
        createdAt: Int64 = 1000,
        sourceId: String? = nil
    ) -> Bookmark {
        Bookmark(
            id: id,
            text: "Bookmark \(id)",
            createdAt: createdAt,
            userId: userId,
            title: "Title \(id)",
            sourceId: sourceId
        )
    }

    /// Reference fresh scan directly from `BookmarkStore` using `VectorSearch.topKScored`.
    private func freshScan(
        store: BookmarkStore,
        userId: String,
        query: [Float],
        k: Int = 15,
        minSimilarity: Float = VectorSearch.DEFAULT_MIN_SIMILARITY
    ) async -> [(String, Float)] {
        let rows = await store.getIdsAndEmbeddings(userId: userId)
        let decoded: [(String, [Float])] = rows.compactMap { row in
            guard let bytes = row.embedding else { return nil }
            return (row.id, VectorSearch.dataToFloatArray(bytes))
        }
        return VectorSearch.topKScored(
            query: query,
            candidates: decoded,
            k: k,
            minSimilarity: minSimilarity
        )
    }

    // MARK: - 1. Lazy hydration & warm-up reuse

    @Test("Consecutive searches hydrate once per user and reuse pre-decoded vectors")
    func consecutiveSearchesReusePreDecodedVectors() async throws {
        let (store, repo, loadCounts) = try makeStack()
        await seedBookmarks([
            (makeBookmark(id: "b1", userId: "u1"), [1, 0, 0]),
            (makeBookmark(id: "b2", userId: "u1"), [0.8, 0.6, 0]),
            (makeBookmark(id: "b3", userId: "u1"), [0, 1, 0])
        ], into: store)

        // Not hydrated until first query.
        #expect(await repo.vectorIndex.isLoaded(userId: "u1") == false)
        #expect(loadCounts.current["u1", default: 0] == 0)

        let first = try await repo.semanticTopK(userId: "u1", query: [1, 0, 0], k: 2)
        #expect(first == ["b1", "b2"])
        #expect(loadCounts.current["u1", default: 0] == 1)

        // Repeated queries execute zero BookmarkStore reads.
        let second = try await repo.semanticTopKScored(userId: "u1", query: [0, 1, 0], k: 2)
        #expect(second.map(\.id) == ["b3", "b2"])
        #expect(loadCounts.current["u1", default: 0] == 1)

        let third = try await repo.semanticTopK(userId: "u1", query: [1, 0, 0], k: 5)
        #expect(third == ["b1", "b2"])
        #expect(loadCounts.current["u1", default: 0] == 1)

        await repo.close()
    }

    // MARK: - 2. Exact parity with VectorSearch

    @Test("VectorIndex matches VectorSearch scores, minSimilarity=0.30, and top-K ordering")
    func exactParityWithVectorSearch() async throws {
        let (store, repo, _) = try makeStack()
        await seedBookmarks([
            (makeBookmark(id: "exact", userId: "u1"), [1, 0, 0, 0]),
            (makeBookmark(id: "high", userId: "u1"), [0.9, 0.43589, 0, 0]),
            (makeBookmark(id: "mid", userId: "u1"), [0.5, 0.86603, 0, 0]),
            (makeBookmark(id: "below", userId: "u1"), [0.2, 0.9798, 0, 0]),
            (makeBookmark(id: "wrongDim", userId: "u1"), [1, 0])
        ], into: store)

        let query: [Float] = [1, 0, 0, 0]
        let indexed = try await repo.semanticTopKScored(userId: "u1", query: query, k: 2)
        let baseline = await freshScan(store: store, userId: "u1", query: query, k: 2)

        try #require(indexed.count == baseline.count)
        for (lhs, rhs) in zip(indexed, baseline) {
            #expect(lhs.id == rhs.0)
            #expect(abs(lhs.score - rhs.1) <= 1e-6)
        }
        // Verify returned embedding matches stored vector.
        #expect(indexed[0].embedding == [1, 0, 0, 0])

        await repo.close()
    }

    // MARK: - 3. Incremental mutation coherence

    @Test("updateEmbedding, updateEmbeddings, deleteBookmarks, deduplicateBySource, clearAll, clearAllEmbeddings stay coherent with BookmarkStore")
    func mutationPathsMaintainIndexCoherence() async throws {
        let (store, repo, loadCounts) = try makeStack()
        await seedBookmarks([
            (makeBookmark(id: "b1", userId: "u1", createdAt: 100, sourceId: "arxiv:1234"), [1, 0]),
            (makeBookmark(id: "b2", userId: "u1", createdAt: 200, sourceId: "arxiv:1234"), [0.95, 0.31]),
            (makeBookmark(id: "b3", userId: "u1", createdAt: 300), nil),
            (makeBookmark(id: "b4", userId: "u1", createdAt: 400), nil),
            (makeBookmark(id: "b5", userId: "u1", createdAt: 500), [0, 1])
        ], into: store)

        let query: [Float] = [1, 0]

        // Warm up index.
        let initial = try await repo.semanticTopKScored(userId: "u1", query: query, k: 10)
        #expect(initial.map(\.id) == ["b1", "b2"])
        #expect(loadCounts.current["u1", default: 0] == 1)

        // 1) updateEmbedding: add embedding for b3 and update b1's vector.
        await repo.updateEmbedding(id: "b3", embedding: VectorSearch.floatArrayToData([0.99, 0.14]))
        await repo.updateEmbedding(id: "b1", embedding: VectorSearch.floatArrayToData([0.6, 0.8]))
        let afterSingle = try await repo.semanticTopKScored(userId: "u1", query: query, k: 10)
        let baselineSingle = await freshScan(store: store, userId: "u1", query: query, k: 10)
        #expect(afterSingle.map(\.id) == baselineSingle.map(\.0))
        #expect(loadCounts.current["u1", default: 0] == 1) // no reload!

        // 2) updateEmbeddings (batch): embed b4.
        await repo.updateEmbeddings(updates: [
            ("b4", VectorSearch.floatArrayToData([0.85, 0.52]))
        ])
        let afterBatch = try await repo.semanticTopKScored(userId: "u1", query: query, k: 10)
        let baselineBatch = await freshScan(store: store, userId: "u1", query: query, k: 10)
        #expect(afterBatch.map(\.id) == baselineBatch.map(\.0))
        #expect(loadCounts.current["u1", default: 0] == 1)

        // 3) deduplicateBySource: b1 (createdAt 100) is canonical, b2 (createdAt 200) is deleted.
        await repo.deduplicateBySource(userId: "u1")
        let afterDedupe = try await repo.semanticTopKScored(userId: "u1", query: query, k: 10)
        let baselineDedupe = await freshScan(store: store, userId: "u1", query: query, k: 10)
        #expect(afterDedupe.map(\.id) == baselineDedupe.map(\.0))
        #expect(!afterDedupe.map(\.id).contains("b2"))
        #expect(loadCounts.current["u1", default: 0] == 1)

        // 4) deleteBookmarks: remove b3.
        await repo.deleteBookmarks(ids: ["b3"])
        let afterDelete = try await repo.semanticTopKScored(userId: "u1", query: query, k: 10)
        let baselineDelete = await freshScan(store: store, userId: "u1", query: query, k: 10)
        #expect(afterDelete.map(\.id) == baselineDelete.map(\.0))
        #expect(!afterDelete.map(\.id).contains("b3"))
        #expect(loadCounts.current["u1", default: 0] == 1)

        // 5) clearAllEmbeddings (model switch): all embeddings cleared across store + index.
        await repo.clearAllEmbeddings()
        #expect(await repo.vectorIndex.isLoaded(userId: "u1") == false)
        let afterClearEmb = try await repo.semanticTopKScored(userId: "u1", query: query, k: 10)
        #expect(afterClearEmb.isEmpty)
        #expect(try await repo.hasIndexedEmbeddings(userId: "u1") == false)

        // Re-embed b1, warm up, then test clearAll(userId:).
        await repo.updateEmbedding(id: "b1", embedding: VectorSearch.floatArrayToData([1, 0]))
        let reEmbedded = try await repo.semanticTopK(userId: "u1", query: query, k: 10)
        #expect(reEmbedded == ["b1"])

        await repo.clearAll(userId: "u1")
        #expect(await repo.vectorIndex.isLoaded(userId: "u1") == false)
        let afterClearAll = try await repo.semanticTopK(userId: "u1", query: query, k: 10)
        #expect(afterClearAll.isEmpty)

        await repo.close()
    }

    // MARK: - 4. Multi-user isolation

    @Test("Strict per-user isolation across queries and user-scoped clears")
    func multiUserIsolation() async throws {
        let (store, repo, _) = try makeStack()
        await seedBookmarks([
            (makeBookmark(id: "a1", userId: "userA"), [1, 0]),
            (makeBookmark(id: "b1", userId: "userB"), [1, 0])
        ], into: store)

        let resA = try await repo.semanticTopK(userId: "userA", query: [1, 0], k: 5)
        let resB = try await repo.semanticTopK(userId: "userB", query: [1, 0], k: 5)
        #expect(resA == ["a1"])
        #expect(resB == ["b1"])

        // Clearing userA must never disturb userB's cached index.
        await repo.clearAll(userId: "userA")
        #expect(await repo.vectorIndex.isLoaded(userId: "userA") == false)
        #expect(await repo.vectorIndex.isLoaded(userId: "userB") == true)
        #expect(try await repo.semanticTopK(userId: "userB", query: [1, 0], k: 5) == ["b1"])

        await repo.close()
    }

    // MARK: - 5. Memory pressure eviction & close() teardown

    @Test("Memory pressure eviction and close() clear memory and transparently reload lazily")
    func memoryPressureEvictionAndClose() async throws {
        let (store, repo, loadCounts) = try makeStack()
        await seedBookmarks([
            (makeBookmark(id: "m1", userId: "u1"), [1, 0])
        ], into: store)

        #expect(try await repo.semanticTopK(userId: "u1", query: [1, 0], k: 5) == ["m1"])
        #expect(loadCounts.current["u1", default: 0] == 1)

        // Simulate memory pressure eviction.
        await repo.vectorIndex.evictAll()
        #expect(await repo.vectorIndex.isLoaded(userId: "u1") == false)

        // Next query transparently reloads from BookmarkStore.
        #expect(try await repo.semanticTopK(userId: "u1", query: [1, 0], k: 5) == ["m1"])
        #expect(loadCounts.current["u1", default: 0] == 2)

        // close() clears the in-memory index.
        await repo.close()
        #expect(await repo.vectorIndex.isLoaded(userId: "u1") == false)
    }

    // MARK: - 6. Cooperative cancellation

    @Test("Cancelled search exits promptly with CancellationError without caching partial state")
    func cooperativeCancellationDuringHydration() async {
        let index = VectorIndex(
            loader: { _ in
                try? await Task.sleep(for: .milliseconds(50))
                return [("c1", VectorSearch.floatArrayToData([1, 0]))]
            },
            observeMemoryPressure: false
        )

        let task = Task {
            try await index.topK(userId: "u1", query: [1, 0], k: 5)
        }
        task.cancel()

        do {
            _ = try await task.value
            Issue.record("Expected CancellationError to be thrown")
        } catch is CancellationError {
            // Expected.
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(await index.isLoaded(userId: "u1") == false)
    }

    // MARK: - 7. Off-@MainActor execution regression tests

    @Test("VectorIndex hydration, scoring, and MMR compression execute off @MainActor")
    @MainActor
    func semanticSearchAndMmrCompressionRunOffMainActor() async throws {
        #expect(currentThreadIsMain() == true)

        let loaderRanOnMain = LockedBox<Bool?>(nil)
        let index = VectorIndex(
            loader: { _ in
                loaderRanOnMain.withLock { $0 = currentThreadIsMain() }
                return [
                    ("v1", VectorSearch.floatArrayToData([1, 0])),
                    ("v2", VectorSearch.floatArrayToData([0.8, 0.6]))
                ]
            },
            observeMemoryPressure: false
        )

        let matches = try await index.topKScored(userId: "u1", query: [1, 0], k: 2)
        #expect(matches.map(\.id) == ["v1", "v2"])
        #expect(loaderRanOnMain.current == false)
        #if DEBUG
        #expect(await index.isExecutingOnMainThread() == false)
        #endif

        // Verify RagCompressor async execution hops off @MainActor.
        let mmrRanOnMain = LockedBox<Bool?>(nil)
        let scored: [(bookmark: Bookmark, embedding: [Float])] = [
            (Bookmark(id: "v1", text: "alpha", createdAt: 0, userId: "u1", title: "A"), [1, 0]),
            (Bookmark(id: "v2", text: "beta", createdAt: 0, userId: "u1", title: "B"), [0, 1])
        ]
        let compressed = await RagCompressor().compress(
            queryEmbedding: [1, 0],
            scored: scored,
            onExecute: {
                mmrRanOnMain.withLock { $0 = currentThreadIsMain() }
            }
        )
        #expect(compressed.map(\.id) == ["v1"])
        #expect(mmrRanOnMain.current == false)

        // Verify OnDeviceSemanticLayer.compress async produces identical MMR result.
        let schema = Schema([BookmarkModel.self, SpaceModel.self, SemanticCacheEntry.self])
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        let layer = OnDeviceSemanticLayer(cacheStore: SemanticCacheStore(modelContainer: container))
        let layerCompressed = await layer.compress(queryEmbedding: [1, 0], scored: scored)
        #expect(layerCompressed.map(\.id) == ["v1"])
    }
}
