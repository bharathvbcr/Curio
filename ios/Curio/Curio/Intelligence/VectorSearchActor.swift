import Foundation

/// Stateless background compute actor for vector decoding, cosine similarity top-K scoring,
/// bookmark matching, and MMR RAG context compression.
///
/// Offloads `O(N * D)` Float32 blob decoding + vDSP cosine scoring and `O(K^2 * D)` pairwise
/// MMR compression off `@MainActor` so `SearchController` and `ChatController` keep the UI
/// responsive as bookmark libraries grow. All inputs and outputs are `Sendable` value types
/// for strict Swift 6 concurrency safety.
actor VectorSearchActor {

    init() {}

    /// Decodes stored Float32 embedding blobs, scores them against `query`, and maps the top-K
    /// bookmark IDs to matching `Bookmark` values in ranked order.
    func searchBookmarks(
        query: [Float],
        storedEmbeddings: [(String, Data)],
        bookmarks: [Bookmark],
        k: Int = 20,
        minSimilarity: Float = VectorSearch.DEFAULT_MIN_SIMILARITY
    ) throws -> [Bookmark] {
        try Task.checkCancellation()
        if storedEmbeddings.isEmpty { return [] }

        let allEmbeddings = try decodeEmbeddings(storedEmbeddings)
        let topScored = try VectorSearch.topKScoredCancellable(
            query: query,
            candidates: allEmbeddings,
            k: k,
            minSimilarity: minSimilarity
        )
        try Task.checkCancellation()

        var seen = Set<String>()
        let topIds = topScored.map { $0.0 }.filter { seen.insert($0).inserted }
        // Kotlin `associateBy { it.id }` keeps the LAST value on key collision (ids are unique
        // here, so this is academic — preserved for fidelity).
        let bookmarkMap = Dictionary(bookmarks.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        return topIds.compactMap { bookmarkMap[$0] }
    }

    /// Decodes stored Float32 embedding blobs, selects the top-K scored candidates, and pairs
    /// each matched `Bookmark` with its decoded embedding for downstream MMR compression.
    /// Falls back to the first `k` bookmarks with empty embeddings when `storedEmbeddings` is empty.
    func retrieveRagContextScored(
        queryEmbedding: [Float],
        storedEmbeddings: [(String, Data)],
        bookmarks: [Bookmark],
        k: Int = 15,
        minSimilarity: Float = VectorSearch.DEFAULT_MIN_SIMILARITY
    ) throws -> [(bookmark: Bookmark, embedding: [Float])] {
        try Task.checkCancellation()
        if storedEmbeddings.isEmpty {
            return Array(bookmarks.prefix(k)).map { ($0, []) }
        }

        let allEmbeddings = try decodeEmbeddings(storedEmbeddings)
        let embById = Dictionary(allEmbeddings, uniquingKeysWith: { _, last in last })
        let topScored = try VectorSearch.topKScoredCancellable(
            query: queryEmbedding,
            candidates: allEmbeddings,
            k: k,
            minSimilarity: minSimilarity
        )
        try Task.checkCancellation()

        let bookmarkMap = Dictionary(bookmarks.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        return topScored.compactMap { pair in
            bookmarkMap[pair.0].map { ($0, embById[pair.0] ?? []) }
        }
    }

    /// Decodes stored Float32 embedding blobs and returns the top-K `(id, score)` pairs sorted
    /// descending by cosine similarity.
    func topKScored(
        query: [Float],
        storedEmbeddings: [(String, Data)],
        k: Int = 15,
        minSimilarity: Float = VectorSearch.DEFAULT_MIN_SIMILARITY
    ) throws -> [(String, Float)] {
        try Task.checkCancellation()
        if storedEmbeddings.isEmpty { return [] }

        let allEmbeddings = try decodeEmbeddings(storedEmbeddings)
        return try VectorSearch.topKScoredCancellable(
            query: query,
            candidates: allEmbeddings,
            k: k,
            minSimilarity: minSimilarity
        )
    }

    /// Executes Maximal-Marginal-Relevance compression off `@MainActor`.
    func compress(
        compressor: RagCompressor,
        queryEmbedding: [Float],
        scored: [(bookmark: Bookmark, embedding: [Float])]
    ) throws -> [Bookmark] {
        try Task.checkCancellation()
        let compressed = compressor.compress(queryEmbedding: queryEmbedding, scored: scored)
        try Task.checkCancellation()
        return compressed
    }

    /// Returns whether this actor's executor is currently running on the main thread.
    /// Used by unit tests to verify off-main-actor execution under Swift 6 strict concurrency.
    func isExecutingOnMainThread() -> Bool {
        Thread.isMainThread
    }

    // MARK: - Private helpers

    private func decodeEmbeddings(_ stored: [(String, Data)]) throws -> [(String, [Float])] {
        try Task.checkCancellation()
        var decoded: [(String, [Float])] = []
        decoded.reserveCapacity(stored.count)
        for (id, bytes) in stored {
            try Task.checkCancellation()
            decoded.append((id, VectorSearch.dataToFloatArray(bytes)))
        }
        return decoded
    }
}
