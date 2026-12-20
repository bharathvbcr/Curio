import Foundation
import Dispatch
#if canImport(UIKit)
import UIKit
#endif

/// A single top-K match returned by `VectorIndex.topKScored`, carrying the bookmark id, cosine
/// similarity score, and pre-decoded Float32 embedding vector so callers (e.g. `ChatController`
/// feeding `RagCompressor`) never touch raw `Data` blobs or re-decode vectors on `@MainActor`.
struct VectorMatch: Sendable, Equatable {
    let id: String
    let score: Float
    let embedding: [Float]
}

/// Lazily loaded, incrementally maintained in-memory Float32 vector index actor.
///
/// Keyed by `userId` (`[userId: [bookmarkId: [Float]]]`) for strict per-user isolation:
/// - **Lazy hydration:** On the first query for a given `userId`, loads `(id, Data)` pairs once
///   from `BookmarkStore` (or an injected `EmbeddingLoader`) and decodes each blob once via
///   `VectorSearch.dataToFloatArray` inside this actor (off `@MainActor`).
/// - **Incremental maintenance:** `BookmarkRepositoryImpl` calls `upsert`, `upsertBatch`, `remove`,
///   `clear(userId:)`, and `clearAll()` on every mutation affecting stored embeddings, keeping the
///   in-memory index coherent with `BookmarkStore` without full reloads.
/// - **Memory pressure & teardown:** Clears all cached vectors on `clearAll()` (called from
///   `BookmarkRepositoryImpl.close()`) and on system memory pressure (`evictAll()`), transparently
///   reloading lazily on the next query.
/// - **Cooperative cancellation:** Honors `Task.checkCancellation()` during both hydration and
///   scoring so cancelled searches exit promptly.
actor VectorIndex {

    typealias EmbeddingLoader = @Sendable (_ userId: String) async -> [(String, Data)]

    /// Per-user pre-decoded vectors. Key absence means "not yet hydrated"; empty dictionary means
    /// "hydrated with 0 embedded bookmarks" (avoids repeated store reads for unembedded libraries).
    private var entriesByUser: [String: [String: [Float]]] = [:]

    /// Monotonically incremented on every mutation, invalidation, or eviction to guard against
    /// actor-reentrancy stale overwrites while `ensureLoaded(userId:)` is suspended in `loader`.
    private var mutationVersion: UInt64 = 0

    private let loader: EmbeddingLoader
    private var memoryPressureMonitor: MemoryPressureMonitor?

    /// Production initializer backed directly by `BookmarkStore` (single source of truth on disk).
    init(store: BookmarkStore, observeMemoryPressure: Bool = true) {
        let loader: EmbeddingLoader = { userId in
            let rows = await store.getIdsAndEmbeddings(userId: userId)
            return rows.compactMap { row in
                guard let bytes = row.embedding else { return nil }
                return (row.id, bytes)
            }
        }
        self.loader = loader
        if observeMemoryPressure {
            self.memoryPressureMonitor = MemoryPressureMonitor { [weak self] in
                Task { await self?.evictAll() }
            }
        }
    }

    /// General initializer with an injectable `EmbeddingLoader` (used in unit tests to verify
    /// lazy-load counts, cancellation, and off-main-actor execution).
    init(loader: @escaping EmbeddingLoader, observeMemoryPressure: Bool = true) {
        self.loader = loader
        if observeMemoryPressure {
            self.memoryPressureMonitor = MemoryPressureMonitor { [weak self] in
                Task { await self?.evictAll() }
            }
        }
    }

    // MARK: - Queries (off @MainActor)

    /// Returns the top-`k` most similar bookmark IDs for `userId` with cosine similarity
    /// `>= minSimilarity`, ordered descending by score.
    func topK(
        userId: String,
        query: [Float],
        k: Int = 15,
        minSimilarity: Float = VectorSearch.DEFAULT_MIN_SIMILARITY
    ) async throws -> [String] {
        try await topKScored(
            userId: userId,
            query: query,
            k: k,
            minSimilarity: minSimilarity
        ).map(\.id)
    }

    /// Returns the top-`k` most similar `(id, score, embedding)` matches for `userId` with cosine
    /// similarity `>= minSimilarity`, preserving exact `VectorSearch.topKScored` min-heap semantics.
    func topKScored(
        userId: String,
        query: [Float],
        k: Int = 15,
        minSimilarity: Float = VectorSearch.DEFAULT_MIN_SIMILARITY
    ) async throws -> [VectorMatch] {
        try Task.checkCancellation()
        guard k > 0 else { return [] }
        let userVectors = try await ensureLoaded(userId: userId)
        try Task.checkCancellation()
        if userVectors.isEmpty { return [] }

        var heap = IndexMinScoreHeap(capacity: max(k + 1, 1))
        var scanned = 0
        for (id, emb) in userVectors {
            if scanned & 127 == 0 {
                try Task.checkCancellation()
            }
            scanned += 1

            let score = VectorSearch.cosineSimilarity(query, emb)
            if score < minSimilarity { continue }
            // Mirror VectorSearch.topKScored: Kotlin Float.MIN_VALUE is smallest positive normal.
            let threshold = heap.peek()?.score ?? Float.leastNormalMagnitude
            if heap.count < k || score > threshold {
                heap.offer((id, score))
                if heap.count > k { _ = heap.poll() }
            }
        }
        try Task.checkCancellation()

        return heap.elements
            .sorted { $0.score > $1.score }
            .map { entry in
                VectorMatch(
                    id: entry.id,
                    score: entry.score,
                    embedding: userVectors[entry.id] ?? []
                )
            }
    }

    /// Returns `true` when `userId` has at least one indexed embedding (hydrating lazily if needed).
    func hasEmbeddings(userId: String) async throws -> Bool {
        let userVectors = try await ensureLoaded(userId: userId)
        return !userVectors.isEmpty
    }

    // MARK: - Incremental mutations

    /// Incrementally upserts a single encoded embedding for `userId`. Only decodes when `userId`
    /// is already hydrated; otherwise leaves `userId` unhydrated for lazy load on the next query.
    func upsert(userId: String, id: String, embeddingData: Data) {
        mutationVersion &+= 1
        guard entriesByUser[userId] != nil else { return }
        let decoded = VectorSearch.dataToFloatArray(embeddingData)
        entriesByUser[userId]?[id] = decoded
    }

    /// Incrementally upserts a batch of encoded embeddings for `userId`.
    func upsertBatch(userId: String, updates: [(String, Data)]) {
        guard !updates.isEmpty else { return }
        mutationVersion &+= 1
        guard var userMap = entriesByUser[userId] else { return }
        for (id, data) in updates {
            userMap[id] = VectorSearch.dataToFloatArray(data)
        }
        entriesByUser[userId] = userMap
    }

    /// Removes the given bookmark IDs from `userId`'s cached index (if hydrated).
    func remove(userId: String, ids: [String]) {
        guard !ids.isEmpty else { return }
        mutationVersion &+= 1
        guard var userMap = entriesByUser[userId] else { return }
        for id in ids {
            userMap.removeValue(forKey: id)
        }
        entriesByUser[userId] = userMap
    }

    /// Removes the given bookmark IDs across all hydrated users (fallback when `userId` is unknown).
    func remove(ids: [String]) {
        guard !ids.isEmpty else { return }
        mutationVersion &+= 1
        for userId in Array(entriesByUser.keys) {
            for id in ids {
                entriesByUser[userId]?.removeValue(forKey: id)
            }
        }
    }

    /// Drops `userId`'s in-memory index (e.g. `clearAll(userId:)`).
    func clear(userId: String) {
        mutationVersion &+= 1
        entriesByUser.removeValue(forKey: userId)
    }

    /// Drops all users' cached vectors (e.g. `clearAllEmbeddings()` or `BookmarkRepositoryImpl.close()`).
    func clearAll() {
        mutationVersion &+= 1
        entriesByUser.removeAll()
    }

    /// Evicts all in-memory vectors on memory pressure. The next query transparently reloads
    /// lazily from `BookmarkStore`.
    func evictAll() {
        clearAll()
    }

    // MARK: - Internal inspection helpers (tests)

    func isLoaded(userId: String) -> Bool {
        entriesByUser[userId] != nil
    }

    func loadedCount(userId: String) -> Int {
        entriesByUser[userId]?.count ?? 0
    }

    #if DEBUG
    /// Confirms this actor runs off the main thread (used by off-main-actor regression tests).
    func isExecutingOnMainThread() -> Bool {
        Self.checkIsMainThread()
    }

    private nonisolated static func checkIsMainThread() -> Bool {
        Thread.isMainThread
    }
    #endif

    // MARK: - Lazy hydration

    private func ensureLoaded(userId: String) async throws -> [String: [Float]] {
        while true {
            try Task.checkCancellation()
            if let existing = entriesByUser[userId] {
                return existing
            }
            let startVersion = mutationVersion
            let rows = await loader(userId)
            try Task.checkCancellation()

            var decoded: [String: [Float]] = [:]
            decoded.reserveCapacity(rows.count)
            for (idx, row) in rows.enumerated() {
                if idx & 63 == 0 {
                    try Task.checkCancellation()
                }
                decoded[row.0] = VectorSearch.dataToFloatArray(row.1)
            }
            try Task.checkCancellation()

            if let existing = entriesByUser[userId] {
                return existing
            }
            if mutationVersion == startVersion {
                entriesByUser[userId] = decoded
                return decoded
            }
            // A mutation, clear, or memory-pressure eviction happened while suspended in `loader`;
            // re-read from `BookmarkStore` to avoid caching stale vectors.
        }
    }
}

// MARK: - Memory pressure monitor (iOS + macOS)

/// Cross-platform memory pressure observer (`DispatchSourceMemoryPressure` on iOS & macOS, plus
/// `UIApplication.didReceiveMemoryWarningNotification` on iOS). Automatically cancels in `deinit`.
private final class MemoryPressureMonitor: @unchecked Sendable {
    private let source: any DispatchSourceMemoryPressure
    #if canImport(UIKit)
    private let notificationObserver: any NSObjectProtocol
    #endif

    init(onPressure: @escaping @Sendable () -> Void) {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler(handler: onPressure)
        source.resume()
        self.source = source

        #if canImport(UIKit)
        self.notificationObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { _ in
            onPressure()
        }
        #endif
    }

    deinit {
        source.cancel()
        #if canImport(UIKit)
        NotificationCenter.default.removeObserver(notificationObserver)
        #endif
    }
}

// MARK: - Min-heap (mirrors VectorSearch.MinScoreHeap)

private struct IndexMinScoreHeap {
    struct Entry { let id: String; let score: Float }

    private(set) var storage: [Entry] = []

    init(capacity: Int) {
        storage.reserveCapacity(max(capacity, 1))
    }

    var count: Int { storage.count }
    var elements: [Entry] { storage }

    func peek() -> Entry? { storage.first }

    mutating func offer(_ value: (String, Float)) {
        storage.append(Entry(id: value.0, score: value.1))
        siftUp(from: storage.count - 1)
    }

    @discardableResult
    mutating func poll() -> Entry? {
        guard !storage.isEmpty else { return nil }
        let root = storage[0]
        let last = storage.removeLast()
        if !storage.isEmpty {
            storage[0] = last
            siftDown(from: 0)
        }
        return root
    }

    private mutating func siftUp(from index: Int) {
        var child = index
        var parent = (child - 1) / 2
        while child > 0 && storage[child].score < storage[parent].score {
            storage.swapAt(child, parent)
            child = parent
            parent = (child - 1) / 2
        }
    }

    private mutating func siftDown(from index: Int) {
        var parent = index
        let n = storage.count
        while true {
            let left = 2 * parent + 1
            let right = 2 * parent + 2
            var smallest = parent
            if left < n && storage[left].score < storage[smallest].score { smallest = left }
            if right < n && storage[right].score < storage[smallest].score { smallest = right }
            if smallest == parent { break }
            storage.swapAt(parent, smallest)
            parent = smallest
        }
    }
}
