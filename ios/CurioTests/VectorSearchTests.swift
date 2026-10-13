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

    /// Middle lane is NaN and the paired lane is 0, so the product is NaN * 0, not NaN * NaN.
    @Test("cosine similarity is 0 when NaN is in the middle of a zero vector")
    func cosineSimilarityIsZeroWhenNaNIsInTheMiddleOfZeros() {
        var poison = [Float](repeating: 0, count: 8)
        poison[3] = .nan
        let zeros = [Float](repeating: 0, count: 8)
        var partner = [Float](repeating: 1, count: 8)
        partner[3] = 0
        #expect(VectorSearch.cosineSimilarity(poison, zeros) == 0)
        #expect(VectorSearch.cosineSimilarity(zeros, poison) == 0)
        #expect(VectorSearch.cosineSimilarity(poison, partner) == 0)
        #expect(VectorSearch.cosineSimilarity(partner, poison) == 0)
    }

    @Test("cosine similarity is 0 when one vector holds +inf and -inf")
    func cosineSimilarityIsZeroWhenVectorHoldsBothInfinities() {
        let mixed: [Float] = [Float.infinity, -Float.infinity, 1]
        let finite: [Float] = [1, 1, 1]
        #expect(VectorSearch.cosineSimilarity(mixed, finite) == 0)
        #expect(VectorSearch.cosineSimilarity(finite, mixed) == 0)
        #expect(VectorSearch.cosineSimilarity(mixed, mixed) == 0)
    }

    @Test("cosine similarity is 0 when every component is +inf")
    func cosineSimilarityIsZeroWhenEveryComponentIsPositiveInfinity() {
        let all = [Float](repeating: Float.infinity, count: 8)
        let finite = [Float](repeating: 1, count: 8)
        #expect(VectorSearch.cosineSimilarity(all, all) == 0)
        #expect(VectorSearch.cosineSimilarity(all, finite) == 0)
    }

    /// Negative zero and a subnormal are finite. Self-cosine is 1 when the norm clears the
    /// existing 1e-10 floor, and exactly 0 when it does not (the squared subnormal underflows).
    @Test("negative zero and a subnormal stay on the finite path")
    func negativeZeroAndSubnormalStayOnTheFinitePath() {
        let sub = Float(1e-40)
        #expect(sub.isSubnormal)
        let negZero = Float(bitPattern: 0x8000_0000)
        #expect(negZero == 0)
        #expect(negZero.sign == .minus)

        let aboveScore = VectorSearch.cosineSimilarity([negZero, sub, 1], [negZero, sub, 1])
        #expect(aboveScore.isFinite)
        #expect(abs(aboveScore - 1) <= 1e-5)

        let underScore = VectorSearch.cosineSimilarity([negZero, sub], [negZero, sub])
        #expect(underScore.isFinite)
        #expect(underScore == 0)
    }

    @Test("cosine similarity is 0 for mismatched lengths when the extra component is NaN")
    func cosineSimilarityIsZeroForMismatchedLengthsWhenExtraComponentIsNaN() {
        #expect(VectorSearch.cosineSimilarity([1, 2], [1, 2, Float.nan]) == 0)
        #expect(VectorSearch.cosineSimilarity([1, 2, Float.nan], [1, 2]) == 0)
        #expect(VectorSearch.cosineSimilarity([Float.nan], [1, Float.nan]) == 0)
    }

    @Test("empty vectors score 0 and normalize to nil")
    func emptyVectorsScoreZeroAndNormalizeToNil() {
        let empty: [Float] = []
        #expect(VectorSearch.cosineSimilarity(empty, empty) == 0)
        #expect(VectorSearch.cosineSimilarity(empty, [1, 2]) == 0)
        #expect(VectorSearch.cosineSimilarity([1, 2], empty) == 0)
        #expect(VectorSearch.dotProduct(empty, empty) == 0)
        #expect(VectorSearch.normalizeL2(empty) == nil)
    }

    @Test("topK keeps only the finite neighbor that follows three non-finite candidates")
    func topKKeepsOnlyFiniteNeighborAfterThreeNonFiniteCandidates() throws {
        let scored = VectorSearch.topKScored(
            query: [1, 0],
            candidates: [
                ("nan", [Float.nan, 0]),
                ("pos-inf", [Float.infinity, 0]),
                ("neg-inf", [-Float.infinity, 0]),
                ("finite", [1, 0]),
            ],
            k: 1,
            minSimilarity: 0
        )
        try #require(scored.count == 1)
        #expect(scored[0].0 == "finite")
        #expect(scored[0].1.isFinite)
        #expect(abs(scored[0].1 - 1) <= 1e-5)
    }

    /// `score < NaN` is false, so a NaN floor must drop every row on its own.
    @Test("topKScored returns no ids when minSimilarity is NaN")
    func topKScoredReturnsNoIdsWhenMinSimilarityIsNaN() {
        let scored = VectorSearch.topKScored(
            query: [1, 0],
            candidates: [("perfect", [1, 0]), ("ortho", [0, 1])],
            k: 5,
            minSimilarity: Float.nan
        )
        #expect(scored.isEmpty)
    }

    /// A perfect cosine of 1 is not greater than +inf.
    @Test("topKScored returns no ids when minSimilarity is +inf")
    func topKScoredReturnsNoIdsWhenMinSimilarityIsPositiveInfinity() {
        let scored = VectorSearch.topKScored(
            query: [1, 0],
            candidates: [("perfect", [1, 0])],
            k: 5,
            minSimilarity: Float.infinity
        )
        #expect(scored.isEmpty)
    }

    /// `score < -inf` is false for every finite score, so the floor fails closed.
    @Test("topKScored returns no ids when minSimilarity is -inf")
    func topKScoredReturnsNoIdsWhenMinSimilarityIsNegativeInfinity() {
        let scored = VectorSearch.topKScored(
            query: [1, 0],
            candidates: [("perfect", [1, 0]), ("ortho", [0, 1])],
            k: 5,
            minSimilarity: -Float.infinity
        )
        #expect(scored.isEmpty)
    }

    @Test("topKScored with k of 0 is empty")
    func topKScoredWithKOfZeroIsEmpty() {
        let scored = VectorSearch.topKScored(
            query: [1, 0],
            candidates: [("a", [1, 0]), ("b", [0.7, 0.7]), ("c", [0, 1])],
            k: 0,
            minSimilarity: 0
        )
        #expect(scored.isEmpty)
        #expect(VectorSearch.topK(query: [1, 0], candidates: [("a", [1, 0])], k: 0).isEmpty)
    }

    @Test("cosine similarity is 1 for identical 32-dimensional ones")
    func cosineSimilarityIsOneForIdentical32DimensionalOnes() {
        let v = [Float](repeating: 1, count: 32)
        #expect(abs(VectorSearch.cosineSimilarity(v, v) - 1) <= 1e-5)
    }

    @Test("an orthogonal score is absent at the default threshold and present at zero")
    func orthogonalScoreIsAbsentAtDefaultThresholdAndPresentAtZero() throws {
        let query: [Float] = [1, 0]
        let candidates: [(String, [Float])] = [("ortho", [0, 1])]
        #expect(VectorSearch.topKScored(query: query, candidates: candidates, k: 5).isEmpty)
        let present = VectorSearch.topKScored(
            query: query,
            candidates: candidates,
            k: 5,
            minSimilarity: 0
        )
        try #require(present.count == 1)
        #expect(present[0].0 == "ortho")
        #expect(present[0].1 == 0)
    }

    @Test("unicode ids are returned unchanged for a finite hit")
    func unicodeIdsAreReturnedUnchangedForAFiniteHit() {
        let id = "λ-書籍・café"
        let top = VectorSearch.topK(query: [1, 0], candidates: [(id, [1, 0])], k: 1)
        #expect(top == [id])
    }
}
