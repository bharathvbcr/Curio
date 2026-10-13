import Foundation
import Testing
@testable import Curio

/// Pure tests for the RAG vector math + float<->byte codec.
///
/// Port of `app/src/test/java/com/example/VectorSearchTest.kt` (pure-JVM JUnit). Implementation
/// under test: `Curio/Intelligence/VectorSearch.swift`.
///
/// Naming note: the Kotlin `FloatArray.toByteArray()` / `ByteArray.toFloatArray()` extensions are
/// `VectorSearch.floatArrayToData(_:)` / `VectorSearch.dataToFloatArray(_:)` on iOS (little-endian
/// Float32 either way).
@Suite("VectorSearch (mirrors VectorSearchTest.kt)")
struct VectorSearchTests {

    /// Kotlin: `cosine similarity is 1 for identical vectors`.
    @Test("cosine similarity is 1 for identical vectors")
    func cosineSimilarityIsOneForIdenticalVectors() {
        let v: [Float] = [1, 2, 3]
        #expect(abs(VectorSearch.cosineSimilarity(v, v) - 1) <= 1e-5)
    }

    /// Kotlin: `cosine similarity is 0 for orthogonal vectors`.
    @Test("cosine similarity is 0 for orthogonal vectors")
    func cosineSimilarityIsZeroForOrthogonalVectors() {
        #expect(abs(VectorSearch.cosineSimilarity([1, 0], [0, 1])) <= 1e-5)
    }

    /// Kotlin: `cosine similarity is 0 for mismatched dimensions`.
    @Test("cosine similarity is 0 for mismatched dimensions")
    func cosineSimilarityIsZeroForMismatchedDimensions() {
        // Guards against mixing cloud and on-device embeddings of different sizes.
        // Kotlin used delta 0f — the mismatch short-circuit must return exactly 0.
        #expect(VectorSearch.cosineSimilarity([1, 2], [1, 2, 3]) == 0)
    }

    /// Kotlin: `topK orders by similarity and respects k`.
    @Test("topK orders by similarity and respects k")
    func topKOrdersBySimilarityAndRespectsK() {
        let query: [Float] = [1, 0]
        let candidates: [(String, [Float])] = [
            ("a", [1, 0]),        // identical -> 1.0
            ("b", [0.7, 0.7]),    // ~0.707
            ("c", [0, 1])         // orthogonal -> 0 (filtered by default threshold)
        ]
        let top = VectorSearch.topK(query: query, candidates: candidates, k: 2)
        #expect(top == ["a", "b"])
    }

    /// Kotlin: `topK drops candidates below the similarity threshold`.
    @Test("topK drops candidates below the similarity threshold")
    func topKDropsCandidatesBelowThreshold() {
        let query: [Float] = [1, 0]
        let candidates: [(String, [Float])] = [("orthogonal", [0, 1])]
        // Default threshold filters the irrelevant match instead of always returning k items.
        #expect(VectorSearch.topK(query: query, candidates: candidates, k: 5).isEmpty)
    }

    /// Kotlin: `topKScored returns scores in descending order`.
    @Test("topKScored returns scores in descending order")
    func topKScoredReturnsScoresInDescendingOrder() throws {
        let query: [Float] = [1, 0]
        let candidates: [(String, [Float])] = [("a", [1, 0]), ("b", [0.6, 0.8])]
        let scored = VectorSearch.topKScored(query: query, candidates: candidates, k: 2, minSimilarity: 0)
        try #require(scored.count == 2)
        #expect(scored[0].0 == "a")
        #expect(scored[0].1 >= scored[1].1)
    }

    /// Kotlin: `float-byte codec round-trips`.
    @Test("float-byte codec round-trips")
    func floatByteCodecRoundTrips() throws {
        let original: [Float] = [-1.5, 0, 3.14159, 42]
        let restored = VectorSearch.dataToFloatArray(VectorSearch.floatArrayToData(original))
        try #require(restored.count == original.count)
        for i in original.indices {
            #expect(abs(original[i] - restored[i]) <= 1e-6)
        }
    }

    /// A non-finite component must not produce a NaN score. `NaN < threshold` is false, so a NaN
    /// cosine would otherwise be offered into a non-full heap.
    @Test("cosine similarity is 0 when the query contains NaN")
    func cosineSimilarityIsZeroWhenQueryContainsNaN() {
        #expect(VectorSearch.cosineSimilarity([Float.nan, 1], [1, 0]) == 0)
    }

    @Test("cosine similarity is 0 when the candidate contains NaN")
    func cosineSimilarityIsZeroWhenCandidateContainsNaN() {
        #expect(VectorSearch.cosineSimilarity([1, 0], [Float.nan, 1]) == 0)
    }

    @Test("cosine similarity is 0 when a component is +inf")
    func cosineSimilarityIsZeroWhenComponentIsPositiveInfinity() {
        #expect(VectorSearch.cosineSimilarity([Float.infinity, 0], [1, 0]) == 0)
        #expect(VectorSearch.cosineSimilarity([1, 0], [0, Float.infinity]) == 0)
    }

    @Test("cosine similarity is 0 when a component is -inf")
    func cosineSimilarityIsZeroWhenComponentIsNegativeInfinity() {
        #expect(VectorSearch.cosineSimilarity([-Float.infinity, 0], [1, 0]) == 0)
        #expect(VectorSearch.cosineSimilarity([1, 0], [0, -Float.infinity]) == 0)
    }

    @Test("dot product is 0 for a non-finite component and unchanged for finite vectors")
    func dotProductRejectsNonFiniteAndKeepsFinite() {
        #expect(VectorSearch.dotProduct([1, 2, 3], [1, 2, 3]) == 14)
        #expect(VectorSearch.dotProduct([Float.nan, 1], [1, 1]) == 0)
        #expect(VectorSearch.dotProduct([1, 1], [Float.infinity, 1]) == 0)
        #expect(VectorSearch.dotProduct([-Float.infinity, 1], [1, 1]) == 0)
    }

    @Test("normalizeL2 returns nil for NaN and infinities and keeps a finite vector")
    func normalizeL2RejectsNonFinite() {
        #expect(VectorSearch.normalizeL2([Float.nan, 1]) == nil)
        #expect(VectorSearch.normalizeL2([Float.infinity, 1]) == nil)
        #expect(VectorSearch.normalizeL2([-Float.infinity, 0]) == nil)
        let unit = VectorSearch.normalizeL2([3, 4])
        #expect(unit?.count == 2)
        #expect(abs((unit?[0] ?? -1) - 0.6) <= 1e-6)
        #expect(abs((unit?[1] ?? -1) - 0.8) <= 1e-6)
    }

    /// k = 1, NaN candidate first: today the NaN comparison fails and the bad id takes the only slot.
    @Test("topK gives the only slot to the finite neighbor when the other candidate is non-finite")
    func topKFiniteNeighborOccupiesSlotNonFiniteWouldHaveTaken() {
        let query: [Float] = [1, 0]
        let poisons: [[Float]] = [
            [Float.nan, 0],
            [Float.infinity, 0],
            [-Float.infinity, 0],
        ]
        for poison in poisons {
            let scored = VectorSearch.topKScored(
                query: query,
                candidates: [("bad", poison), ("good", [1, 0])],
                k: 1,
                minSimilarity: 0
            )
            #expect(scored.count == 1)
            #expect(scored.first?.0 == "good")
            #expect(scored.first?.1.isFinite == true)
        }
    }
}
