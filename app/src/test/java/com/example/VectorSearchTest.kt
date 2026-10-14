package com.example

import com.example.data.embedding.VectorSearch
import com.example.data.embedding.VectorSearch.toByteArray
import com.example.data.embedding.VectorSearch.toFloatArray
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Pure-JVM tests for the RAG vector math + float<->byte codec. */
class VectorSearchTest {

    @Test
    fun `cosine similarity is 1 for identical vectors`() {
        val v = floatArrayOf(1f, 2f, 3f)
        assertEquals(1f, VectorSearch.cosineSimilarity(v, v), 1e-5f)
    }

    @Test
    fun `cosine similarity is 0 for orthogonal vectors`() {
        assertEquals(0f, VectorSearch.cosineSimilarity(floatArrayOf(1f, 0f), floatArrayOf(0f, 1f)), 1e-5f)
    }

    @Test
    fun `cosine similarity is 0 for mismatched dimensions`() {
        // Guards against mixing cloud and on-device embeddings of different sizes.
        assertEquals(0f, VectorSearch.cosineSimilarity(floatArrayOf(1f, 2f), floatArrayOf(1f, 2f, 3f)), 0f)
    }

    @Test
    fun `topK orders by similarity and respects k`() {
        val query = floatArrayOf(1f, 0f)
        val candidates = listOf(
            "a" to floatArrayOf(1f, 0f),     // identical -> 1.0
            "b" to floatArrayOf(0.7f, 0.7f), // ~0.707
            "c" to floatArrayOf(0f, 1f)      // orthogonal -> 0 (filtered by default threshold)
        )
        val top = VectorSearch.topK(query, candidates, k = 2)
        assertEquals(listOf("a", "b"), top)
    }

    @Test
    fun `topK drops candidates below the similarity threshold`() {
        val query = floatArrayOf(1f, 0f)
        val candidates = listOf("orthogonal" to floatArrayOf(0f, 1f))
        // Default threshold filters the irrelevant match instead of always returning k items.
        assertTrue(VectorSearch.topK(query, candidates, k = 5).isEmpty())
    }

    @Test
    fun `topKScored returns scores in descending order`() {
        val query = floatArrayOf(1f, 0f)
        val candidates = listOf("a" to floatArrayOf(1f, 0f), "b" to floatArrayOf(0.6f, 0.8f))
        val scored = VectorSearch.topKScored(query, candidates, k = 2, minSimilarity = 0f)
        assertEquals("a", scored[0].first)
        assertTrue(scored[0].second >= scored[1].second)
    }

    @Test
    fun `float-byte codec round-trips`() {
        val original = floatArrayOf(-1.5f, 0f, 3.14159f, 42f)
        val restored = original.toByteArray().toFloatArray()
        assertEquals(original.size, restored.size)
        for (i in original.indices) assertEquals(original[i], restored[i], 1e-6f)
    }

    @Test
    fun `cosine similarity is 0 when the query contains NaN`() {
        assertEquals(0f, VectorSearch.cosineSimilarity(floatArrayOf(Float.NaN, 1f), floatArrayOf(1f, 0f)), 0f)
    }

    @Test
    fun `cosine similarity is 0 when the candidate contains NaN`() {
        assertEquals(0f, VectorSearch.cosineSimilarity(floatArrayOf(1f, 0f), floatArrayOf(Float.NaN, 1f)), 0f)
    }

    @Test
    fun `cosine similarity is 0 when a component is positive infinity`() {
        assertEquals(0f, VectorSearch.cosineSimilarity(floatArrayOf(Float.POSITIVE_INFINITY, 0f), floatArrayOf(1f, 0f)), 0f)
        assertEquals(0f, VectorSearch.cosineSimilarity(floatArrayOf(1f, 0f), floatArrayOf(0f, Float.POSITIVE_INFINITY)), 0f)
    }

    @Test
    fun `cosine similarity is 0 when a component is negative infinity`() {
        assertEquals(0f, VectorSearch.cosineSimilarity(floatArrayOf(Float.NEGATIVE_INFINITY, 0f), floatArrayOf(1f, 0f)), 0f)
        assertEquals(0f, VectorSearch.cosineSimilarity(floatArrayOf(1f, 0f), floatArrayOf(0f, Float.NEGATIVE_INFINITY)), 0f)
    }

    @Test
    fun `dot product is 0 for a non-finite component and unchanged for finite vectors`() {
        assertEquals(14f, VectorSearch.dotProduct(floatArrayOf(1f, 2f, 3f), floatArrayOf(1f, 2f, 3f)), 0f)
        assertEquals(0f, VectorSearch.dotProduct(floatArrayOf(Float.NaN, 1f), floatArrayOf(1f, 1f)), 0f)
        assertEquals(0f, VectorSearch.dotProduct(floatArrayOf(1f, 1f), floatArrayOf(Float.POSITIVE_INFINITY, 1f)), 0f)
        assertEquals(0f, VectorSearch.dotProduct(floatArrayOf(Float.NEGATIVE_INFINITY, 1f), floatArrayOf(1f, 1f)), 0f)
    }

    @Test
    fun `normalizeL2 returns null for NaN and infinities and keeps a finite vector`() {
        assertNull(VectorSearch.normalizeL2(floatArrayOf(Float.NaN, 1f)))
        assertNull(VectorSearch.normalizeL2(floatArrayOf(Float.POSITIVE_INFINITY, 1f)))
        assertNull(VectorSearch.normalizeL2(floatArrayOf(Float.NEGATIVE_INFINITY, 0f)))
        val unit = VectorSearch.normalizeL2(floatArrayOf(3f, 4f))
        assertEquals(2, unit!!.size)
        assertEquals(0.6f, unit[0], 1e-6f)
        assertEquals(0.8f, unit[1], 1e-6f)
    }

    @Test
    fun `topK gives the only slot to the finite neighbor when the other candidate is non-finite`() {
        val query = floatArrayOf(1f, 0f)
        val poisons = listOf(
            floatArrayOf(Float.NaN, 0f),
            floatArrayOf(Float.POSITIVE_INFINITY, 0f),
            floatArrayOf(Float.NEGATIVE_INFINITY, 0f),
        )
        for (poison in poisons) {
            val scored = VectorSearch.topKScored(
                query,
                listOf("bad" to poison, "good" to floatArrayOf(1f, 0f)),
                k = 1,
                minSimilarity = 0f,
            )
            assertEquals(1, scored.size)
            assertEquals("good", scored[0].first)
            assertTrue(scored[0].second.isFinite())
        }
    }

    /** Middle lane is NaN and the paired lane is 0, so the product is NaN * 0, not NaN * NaN. */
    @Test
    fun `cosine similarity is 0 when NaN is in the middle of a zero vector`() {
        val poison = FloatArray(8)
        poison[3] = Float.NaN
        val zeros = FloatArray(8)
        val partner = FloatArray(8) { 1f }
        partner[3] = 0f
        assertEquals(0f, VectorSearch.cosineSimilarity(poison, zeros), 0f)
        assertEquals(0f, VectorSearch.cosineSimilarity(zeros, poison), 0f)
        assertEquals(0f, VectorSearch.cosineSimilarity(poison, partner), 0f)
        assertEquals(0f, VectorSearch.cosineSimilarity(partner, poison), 0f)
    }

    @Test
    fun `cosine similarity is 0 when one vector holds positive and negative infinity`() {
        val mixed = floatArrayOf(Float.POSITIVE_INFINITY, Float.NEGATIVE_INFINITY, 1f)
        val finite = floatArrayOf(1f, 1f, 1f)
        assertEquals(0f, VectorSearch.cosineSimilarity(mixed, finite), 0f)
        assertEquals(0f, VectorSearch.cosineSimilarity(finite, mixed), 0f)
        assertEquals(0f, VectorSearch.cosineSimilarity(mixed, mixed), 0f)
    }

    @Test
    fun `cosine similarity is 0 when every component is positive infinity`() {
        val all = FloatArray(8) { Float.POSITIVE_INFINITY }
        val finite = FloatArray(8) { 1f }
        assertEquals(0f, VectorSearch.cosineSimilarity(all, all), 0f)
        assertEquals(0f, VectorSearch.cosineSimilarity(all, finite), 0f)
    }

    /**
     * Negative zero and a subnormal are finite. Self-cosine is 1 when the norm clears the
     * existing 1e-10 floor, and exactly 0 when it does not (the squared subnormal underflows).
     */
    @Test
    fun `negative zero and a subnormal stay on the finite path`() {
        val sub = 1.0e-40f
        assertTrue(sub > 0f)
        assertTrue(sub < java.lang.Float.MIN_NORMAL)
        val negZero = -0.0f
        assertEquals(0x80000000.toInt(), negZero.toRawBits())

        val aboveScore = VectorSearch.cosineSimilarity(floatArrayOf(negZero, sub, 1f), floatArrayOf(negZero, sub, 1f))
        assertTrue(aboveScore.isFinite())
        assertEquals(1f, aboveScore, 1e-5f)

        val underScore = VectorSearch.cosineSimilarity(floatArrayOf(negZero, sub), floatArrayOf(negZero, sub))
        assertTrue(underScore.isFinite())
        assertEquals(0f, underScore, 0f)
    }

    @Test
    fun `cosine similarity is 0 for mismatched lengths when the extra component is NaN`() {
        assertEquals(0f, VectorSearch.cosineSimilarity(floatArrayOf(1f, 2f), floatArrayOf(1f, 2f, Float.NaN)), 0f)
        assertEquals(0f, VectorSearch.cosineSimilarity(floatArrayOf(1f, 2f, Float.NaN), floatArrayOf(1f, 2f)), 0f)
        assertEquals(0f, VectorSearch.cosineSimilarity(floatArrayOf(Float.NaN), floatArrayOf(1f, Float.NaN)), 0f)
    }

    @Test
    fun `empty vectors score 0 and normalize to null`() {
        val empty = floatArrayOf()
        assertEquals(0f, VectorSearch.cosineSimilarity(empty, empty), 0f)
        assertEquals(0f, VectorSearch.cosineSimilarity(empty, floatArrayOf(1f, 2f)), 0f)
        assertEquals(0f, VectorSearch.cosineSimilarity(floatArrayOf(1f, 2f), empty), 0f)
        assertEquals(0f, VectorSearch.dotProduct(empty, empty), 0f)
        assertNull(VectorSearch.normalizeL2(empty))
    }

    @Test
    fun `topK keeps only the finite neighbor that follows three non-finite candidates`() {
        val scored = VectorSearch.topKScored(
            floatArrayOf(1f, 0f),
            listOf(
                "nan" to floatArrayOf(Float.NaN, 0f),
                "pos-inf" to floatArrayOf(Float.POSITIVE_INFINITY, 0f),
                "neg-inf" to floatArrayOf(Float.NEGATIVE_INFINITY, 0f),
                "finite" to floatArrayOf(1f, 0f),
            ),
            k = 1,
            minSimilarity = 0f,
        )
        assertEquals(1, scored.size)
        assertEquals("finite", scored[0].first)
        assertTrue(scored[0].second.isFinite())
        assertEquals(1f, scored[0].second, 1e-5f)
    }

    /** `score < NaN` is false, so a NaN floor must drop every row on its own. */
    @Test
    fun `topKScored returns no ids when minSimilarity is NaN`() {
        val scored = VectorSearch.topKScored(
            floatArrayOf(1f, 0f),
            listOf("perfect" to floatArrayOf(1f, 0f), "ortho" to floatArrayOf(0f, 1f)),
            k = 5,
            minSimilarity = Float.NaN,
        )
        assertEquals(emptyList<String>(), scored.map { it.first })
    }

    /** A perfect cosine of 1 is not greater than +inf. */
    @Test
    fun `topKScored returns no ids when minSimilarity is positive infinity`() {
        val scored = VectorSearch.topKScored(
            floatArrayOf(1f, 0f),
            listOf("perfect" to floatArrayOf(1f, 0f)),
            k = 5,
            minSimilarity = Float.POSITIVE_INFINITY,
        )
        assertEquals(emptyList<String>(), scored.map { it.first })
    }

    /** `score < -inf` is false for every finite score, so the floor fails closed. */
    @Test
    fun `topKScored returns no ids when minSimilarity is negative infinity`() {
        val scored = VectorSearch.topKScored(
            floatArrayOf(1f, 0f),
            listOf("perfect" to floatArrayOf(1f, 0f), "ortho" to floatArrayOf(0f, 1f)),
            k = 5,
            minSimilarity = Float.NEGATIVE_INFINITY,
        )
        assertEquals(emptyList<String>(), scored.map { it.first })
    }

    @Test
    fun `topKScored with k of 0 is empty`() {
        val scored = VectorSearch.topKScored(
            floatArrayOf(1f, 0f),
            listOf(
                "a" to floatArrayOf(1f, 0f),
                "b" to floatArrayOf(0.7f, 0.7f),
                "c" to floatArrayOf(0f, 1f),
            ),
            k = 0,
            minSimilarity = 0f,
        )
        assertEquals(emptyList<String>(), scored.map { it.first })
        assertTrue(VectorSearch.topK(floatArrayOf(1f, 0f), listOf("a" to floatArrayOf(1f, 0f)), k = 0).isEmpty())
    }

    @Test
    fun `cosine similarity is 1 for identical 32-dimensional ones`() {
        val v = FloatArray(32) { 1f }
        assertEquals(1f, VectorSearch.cosineSimilarity(v, v), 1e-5f)
    }

    @Test
    fun `an orthogonal score is absent at the default threshold and present at zero`() {
        val query = floatArrayOf(1f, 0f)
        val candidates = listOf("ortho" to floatArrayOf(0f, 1f))
        assertTrue(VectorSearch.topKScored(query, candidates, k = 5).isEmpty())
        val present = VectorSearch.topKScored(query, candidates, k = 5, minSimilarity = 0f)
        assertEquals(1, present.size)
        assertEquals("ortho", present[0].first)
        assertEquals(0f, present[0].second, 0f)
    }

    @Test
    fun `unicode ids are returned unchanged for a finite hit`() {
        val id = "λ-書籍・café"
        val top = VectorSearch.topK(floatArrayOf(1f, 0f), listOf(id to floatArrayOf(1f, 0f)), k = 1)
        assertEquals(listOf(id), top)
    }
}
