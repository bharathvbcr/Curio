package com.example.data.embedding

import com.example.data.embedding.VectorSearch.toFloatArray
import com.example.domain.repo.BookmarkRepository
import com.example.domain.repo.EmbeddingInvalidationSource
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.util.concurrent.atomic.AtomicLong

/**
 * A single vector search hit pairing the bookmark [id], cosine [score], and decoded [vector].
 */
data class ScoredVector(
    val id: String,
    val score: Float,
    val vector: FloatArray
) {
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is ScoredVector) return false
        return id == other.id && score == other.score && vector.contentEquals(other.vector)
    }

    override fun hashCode(): Int {
        var result = id.hashCode()
        result = 31 * result + score.hashCode()
        result = 31 * result + vector.contentHashCode()
        return result
    }
}

/**
 * Shared background vector retrieval engine used by semantic search and AI chat RAG.
 *
 * Loads stored embedding BLOBs on [ioDispatcher], decodes them into float32 vectors and executes
 * [VectorSearch.topKScored] on [computeDispatcher], and caches decoded vectors per active `userId`
 * behind a coroutine [Mutex]. Switching to a different `userId` immediately evicts the previous
 * user's vectors to prevent cross-user data leakage.
 */
class SemanticRetrievalEngine internal constructor(
    private val repository: BookmarkRepository,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
    internal val computeDispatcher: CoroutineDispatcher = Dispatchers.Default,
    private val decodeVector: (ByteArray) -> FloatArray = { it.toFloatArray() },
    private val scoreVectors: (
        FloatArray,
        List<Pair<String, FloatArray>>,
        Int,
        Float
    ) -> List<Pair<String, Float>> = { query, candidates, k, minSimilarity ->
        VectorSearch.topKScored(query, candidates, k, minSimilarity)
    }
) {
    constructor(
        repository: BookmarkRepository,
        ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
        computeDispatcher: CoroutineDispatcher = Dispatchers.Default
    ) : this(
        repository = repository,
        ioDispatcher = ioDispatcher,
        computeDispatcher = computeDispatcher,
        decodeVector = { it.toFloatArray() },
        scoreVectors = { query, candidates, k, minSimilarity ->
            VectorSearch.topKScored(query, candidates, k, minSimilarity)
        }
    )

    private data class CachedCorpus(
        val userId: String,
        val vectors: List<Pair<String, FloatArray>>,
        val vectorById: Map<String, FloatArray>
    )

    private val cacheMutex = Mutex()
    private val cacheGeneration = AtomicLong(0L)

    @Volatile
    private var cachedCorpus: CachedCorpus? = null

    private val invalidationListener: () -> Unit = { invalidate() }

    init {
        (repository as? EmbeddingInvalidationSource)?.addEmbeddingInvalidationListener(invalidationListener)
    }

    /**
     * Returns up to [k] bookmark IDs ordered by descending cosine similarity to [queryEmbedding].
     */
    suspend fun topKIds(
        userId: String,
        queryEmbedding: FloatArray,
        k: Int = 15,
        minSimilarity: Float = VectorSearch.DEFAULT_MIN_SIMILARITY
    ): List<String> {
        if (k <= 0) return emptyList()
        val corpus = getOrLoadCorpus(userId)
        if (corpus.vectors.isEmpty()) return emptyList()
        return withContext(computeDispatcher) {
            scoreVectors(queryEmbedding, corpus.vectors, k, minSimilarity).map { it.first }
        }
    }

    /**
     * Returns up to [k] [ScoredVector] hits ordered by descending cosine similarity to [queryEmbedding].
     */
    suspend fun topKScoredVectors(
        userId: String,
        queryEmbedding: FloatArray,
        k: Int = 15,
        minSimilarity: Float = VectorSearch.DEFAULT_MIN_SIMILARITY
    ): List<ScoredVector> {
        if (k <= 0) return emptyList()
        val corpus = getOrLoadCorpus(userId)
        if (corpus.vectors.isEmpty()) return emptyList()
        return withContext(computeDispatcher) {
            scoreVectors(queryEmbedding, corpus.vectors, k, minSimilarity).map { (id, score) ->
                ScoredVector(
                    id = id,
                    score = score,
                    vector = corpus.vectorById[id] ?: FloatArray(0)
                )
            }
        }
    }

    /**
     * Returns true if [userId] has at least one indexed embedding (reuses warm cache when present).
     */
    suspend fun hasEmbeddings(userId: String): Boolean {
        return getOrLoadCorpus(userId).vectors.isNotEmpty()
    }

    /**
     * Marks any cached vectors as stale and drops them immediately.
     * Safe to call concurrently with in-flight loads; an in-flight load started before
     * invalidation will not repopulate the cache with stale vectors.
     */
    fun invalidate() {
        cacheGeneration.incrementAndGet()
        cachedCorpus = null
    }

    /**
     * Clears cached decoded vectors to bound memory usage (e.g. on ViewModel clear or user switch).
     */
    fun clear() {
        invalidate()
    }

    private suspend fun getOrLoadCorpus(userId: String): CachedCorpus {
        return cacheMutex.withLock {
            val startGen = cacheGeneration.get()
            val existing = cachedCorpus
            if (existing != null) {
                if (existing.userId == userId) {
                    return@withLock existing
                } else {
                    // Account switch: drop previous user's vectors immediately before loading.
                    cachedCorpus = null
                }
            }

            val raw = withContext(ioDispatcher) {
                repository.getBookmarksWithEmbeddings(userId)
            }

            val decoded = withContext(computeDispatcher) {
                val vectors = ArrayList<Pair<String, FloatArray>>(raw.size)
                val vectorById = HashMap<String, FloatArray>(raw.size)
                for ((id, bytes) in raw) {
                    val vec = decodeVector(bytes)
                    vectors.add(id to vec)
                    vectorById[id] = vec
                }
                CachedCorpus(userId = userId, vectors = vectors, vectorById = vectorById)
            }

            // Only store in cache if no invalidation occurred while loading/decoding.
            if (cacheGeneration.get() == startGen) {
                cachedCorpus = decoded
            }
            decoded
        }
    }
}
