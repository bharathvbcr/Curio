import Foundation
import Accelerate

/// Cosine-similarity vector search + little-endian Float32 ⇄ `Data` blob serialization.
///
/// Ports `object VectorSearch` from `data/embedding/VectorSearch.kt`. Caseless namespace enum
/// (CONVENTIONS §1). Determinism rules (CONVENTIONS §10):
/// - cosine on L2-normalised vectors; differing-dimension vectors score `0` (also guards against
///   mixing cloud and on-device embeddings of different sizes);
/// - any non-finite component, or a non-finite dot/norm/denominator/result, scores `0`;
/// - `denom < 1e-10` → `0`;
/// - `[Float] ⇄ Data` is **explicit little-endian** (`UInt32(bitPattern:).littleEndian`), byte-stable
///   and consistent across read/write.
///
/// `topKScored` reproduces the Kotlin `PriorityQueue` min-heap behaviour: keep at most `k` items with
/// score `>= minSimilarity`, evicting the smallest when full, then return sorted descending by score.
enum VectorSearch {

    /// Cosine similarity. Returns `0` for differing dimensions, a non-finite component or
    /// aggregate, or a near-zero denominator. Port of `cosineSimilarity(a:b:)`.
    static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        if a.count != b.count { return 0 }
        if a.isEmpty { return 0 }
        var dot: Float = 0
        var normA: Float = 0
        var normB: Float = 0
        // vDSP for dot/norm (Accelerate). Equivalent to the Kotlin element-wise loop.
        vDSP_dotpr(a, 1, b, 1, &dot, vDSP_Length(a.count))
        vDSP_svesq(a, 1, &normA, vDSP_Length(a.count))
        vDSP_svesq(b, 1, &normB, vDSP_Length(b.count))
        let denom = sqrt(normA) * sqrt(normB)
        // A NaN or infinity component makes `dot` or a sum of squares non-finite (vDSP
        // propagates both, including NaN*0). `denom < 1e-10` is false for NaN, so that
        // test is not enough — reject before the division. Exponent bits are the `isFinite`
        // predicate without a second pass over the components.
        let mask = nonFiniteExponent
        let left = UInt64((dot.bitPattern & mask) ^ mask) * UInt64((normA.bitPattern & mask) ^ mask)
        let right = UInt64((normB.bitPattern & mask) ^ mask) * UInt64((denom.bitPattern & mask) ^ mask)
        if left == 0 || right == 0 || denom < 1e-10 { return 0 }
        return dot / denom
    }

    /// Dot product for same-dimension vectors (used after L2 normalization → cosine).
    /// Returns `0` for differing dimensions or a non-finite component or sum.
    static func dotProduct(_ a: [Float], _ b: [Float]) -> Float {
        if a.count != b.count { return 0 }
        var dot: Float = 0
        vDSP_dotpr(a, 1, b, 1, &dot, vDSP_Length(a.count))
        return isFiniteNumber(dot) ? dot : 0
    }

    /// L2-normalised copy; nil when the vector is empty, non-finite, or near-zero.
    static func normalizeL2(_ v: [Float]) -> [Float]? {
        if v.isEmpty { return nil }
        var norm: Float = 0
        vDSP_svesq(v, 1, &norm, vDSP_Length(v.count))
        if !isFiniteNumber(norm) { return nil }
        let d = sqrt(norm)
        if !isFiniteNumber(d) || d < 1e-10 { return nil }
        return v.map { $0 / d }
    }

    /// Same predicate as `FloatingPoint.isFinite`: exponent bits are not all ones.
    @inline(__always)
    private static func isFiniteNumber(_ value: Float) -> Bool {
        (value.bitPattern & nonFiniteExponent) != nonFiniteExponent
    }

    private static let nonFiniteExponent: UInt32 = 0x7f80_0000

    /// Default cosine floor below which a candidate is considered irrelevant to the query.
    /// Port of `const val DEFAULT_MIN_SIMILARITY = 0.30f`.
    static let DEFAULT_MIN_SIMILARITY: Float = 0.30

    /// Top-k most similar candidate ids. `minSimilarity` drops irrelevant matches so an empty /
    /// off-topic query no longer always returns `k` items. Candidates whose vector dimension differs
    /// from `query` score `0` and are filtered out. Port of `topK(...)`.
    static func topK(
        query: [Float],
        candidates: [(String, [Float])],
        k: Int = 15,
        minSimilarity: Float = DEFAULT_MIN_SIMILARITY
    ) -> [String] {
        topKScored(query: query, candidates: candidates, k: k, minSimilarity: minSimilarity).map { $0.0 }
    }

    /// Same as `topK` but keeps the similarity score for each id (e.g. for ranking / citations).
    /// Port of `topKScored(...)`. Mirrors the Kotlin `PriorityQueue` min-heap semantics: offer when
    /// the heap has room or the score beats the current minimum, then poll if over capacity.
    static func topKScored(
        query: [Float],
        candidates: [(String, [Float])],
        k: Int = 15,
        minSimilarity: Float = DEFAULT_MIN_SIMILARITY
    ) -> [(String, Float)] {
        // `score < NaN` is false, and `score < -inf` is false for every finite score.
        // A non-finite floor therefore matches nothing. `+inf` already excludes every finite score.
        if !isFiniteNumber(minSimilarity) { return [] }
        var heap = MinScoreHeap(capacity: max(k + 1, 1))
        for (id, emb) in candidates {
            let score = cosineSimilarity(query, emb)
            // Skip before the heap test. `score < minSimilarity` is false for NaN, and
            // `heap.count < k` would then offer that id while the heap still has room.
            if !isFiniteNumber(score) { continue }
            if score < minSimilarity { continue }
            // Kotlin: `heap.size < k || score > (heap.peek()?.second ?: Float.MIN_VALUE)`.
            // Float.MIN_VALUE in Kotlin is the smallest POSITIVE float, not -inf; reproduce exactly.
            let threshold = heap.peek()?.score ?? Float.leastNormalMagnitude
            if heap.count < k || score > threshold {
                heap.offer((id, score))
                if heap.count > k { _ = heap.poll() }
            }
        }
        return heap.elements.sorted { $0.score > $1.score }.map { ($0.id, $0.score) }
    }

    /// Cancellation-aware variant of `topKScored` for background compute loops (`VectorIndex`,
    /// `VectorSearchActor`). Produces identical output to `topKScored` while checking
    /// `Task.checkCancellation()` before and during candidate scoring. Generic over any sequence of
    /// `(id, vector)` pairs so `VectorIndex` can scan its dictionary lazily without copying.
    static func topKScoredCancellable<Candidates: Sequence>(
        query: [Float],
        candidates: Candidates,
        k: Int = 15,
        minSimilarity: Float = DEFAULT_MIN_SIMILARITY
    ) throws -> [(String, Float)] where Candidates.Element == (String, [Float]) {
        try Task.checkCancellation()
        // Same non-finite guards as `topKScored`.
        if !isFiniteNumber(minSimilarity) { return [] }
        var heap = MinScoreHeap(capacity: max(k + 1, 1))
        for (id, emb) in candidates {
            try Task.checkCancellation()
            let score = cosineSimilarity(query, emb)
            if !isFiniteNumber(score) { continue }
            if score < minSimilarity { continue }
            let threshold = heap.peek()?.score ?? Float.leastNormalMagnitude
            if heap.count < k || score > threshold {
                heap.offer((id, score))
                if heap.count > k { _ = heap.poll() }
            }
        }
        try Task.checkCancellation()
        return heap.elements.sorted { $0.score > $1.score }.map { ($0.id, $0.score) }
    }

    // MARK: - Little-endian Float32 blob

    /// Serializes `[Float]` to a little-endian Float32 `Data` blob. Port of `FloatArray.toByteArray()`.
    static func floatArrayToData(_ values: [Float]) -> Data {
        var data = Data(capacity: values.count * 4)
        for v in values {
            let bits = v.bitPattern.littleEndian
            withUnsafeBytes(of: bits) { data.append(contentsOf: $0) }
        }
        return data
    }

    /// Deserializes a little-endian Float32 `Data` blob to `[Float]`. Port of `ByteArray.toFloatArray()`.
    static func dataToFloatArray(_ data: Data) -> [Float] {
        let count = data.count / 4
        var result = [Float]()
        result.reserveCapacity(count)
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for i in 0..<count {
                // Read 4 bytes at offset i*4 as a little-endian UInt32, then reinterpret as Float.
                let bits = raw.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self)
                result.append(Float(bitPattern: UInt32(littleEndian: bits)))
            }
        }
        return result
    }
}

/// A small fixed-capacity min-heap on score, reproducing the subset of `java.util.PriorityQueue`
/// behaviour used by `VectorSearch.topKScored` (`peek`/`offer`/`poll`, ordered by ascending score).
private struct MinScoreHeap {
    struct Entry { let id: String; let score: Float }

    private(set) var storage: [Entry] = []
    private let capacityHint: Int

    init(capacity: Int) {
        capacityHint = max(capacity, 1)
        storage.reserveCapacity(capacityHint)
    }

    var count: Int { storage.count }
    var elements: [Entry] { storage }

    /// Smallest-score element (the eviction candidate), or nil when empty.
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
