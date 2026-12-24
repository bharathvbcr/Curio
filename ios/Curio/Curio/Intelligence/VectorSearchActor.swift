import Foundation

/// Stateless background compute actor for one-shot vector work that is not backed by the
/// incremental bookmark `VectorIndex`: decoding + cosine top-K scoring of ad-hoc embedding blobs
/// (e.g. `OnDeviceSemanticLayer`'s semantic response-cache lookup) and MMR RAG context
/// compression (`OnDeviceSemanticLayer.compress`, called from `ChatController`).
///
/// Bookmark semantic search / RAG retrieval goes through `VectorIndex` (via
/// `BookmarkRepository.semanticTopK` / `semanticTopKScored`) instead, which keeps pre-decoded
/// vectors in memory. Offloads `O(N * D)` Float32 blob decoding + vDSP cosine scoring and
/// `O(K^2 * D)` pairwise MMR compression off `@MainActor`. All inputs and outputs are `Sendable`
/// value types for strict Swift 6 concurrency safety.
actor VectorSearchActor {

    init() {}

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
