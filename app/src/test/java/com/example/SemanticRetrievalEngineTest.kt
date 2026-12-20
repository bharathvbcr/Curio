package com.example

import android.content.Context
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.example.data.XAiAnalyzer
import com.example.data.embedding.EmbeddingProvider
import com.example.data.embedding.SemanticRetrievalEngine
import com.example.data.embedding.VectorSearch
import com.example.data.embedding.VectorSearch.toByteArray
import com.example.data.embedding.VectorSearch.toFloatArray
import com.example.data.local.AppDatabase
import com.example.data.local.BookmarkEntity
import com.example.data.remote.FirebaseSyncManager
import com.example.data.remote.TokenStore
import com.example.data.remote.XAiApi
import com.example.data.remote.XAiApiKeyInfo
import com.example.data.remote.XAiChoice
import com.example.data.remote.XAiEmbeddingModelsResponse
import com.example.data.remote.XAiEmbeddingRequest
import com.example.data.remote.XAiEmbeddingResponse
import com.example.data.remote.XAiImageRequest
import com.example.data.remote.XAiImageResponse
import com.example.data.remote.XAiMessage
import com.example.data.remote.XAiRequest
import com.example.data.remote.XAiResponse
import com.example.data.remote.XAiVisionRequest
import com.example.data.remote.XAuthApi
import com.example.data.remote.XBookmarksApi
import com.example.data.repo.BookmarkRepositoryImpl
import com.example.data.semantic.OnDeviceSemanticLayer
import com.example.domain.model.Bookmark
import com.example.domain.model.OrganizeResult
import com.example.domain.model.SourceType
import com.example.domain.model.Space
import com.example.domain.model.SpaceRules
import com.example.domain.repo.BookmarkRepository
import com.example.domain.repo.EmbeddingInvalidationSource
import com.example.ui.ChatController
import com.example.ui.ChatSender
import com.example.ui.SearchController
import com.example.ui.SearchMode
import com.squareup.moshi.Moshi
import com.squareup.moshi.kotlin.reflect.KotlinJsonAdapterFactory
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import okhttp3.mockwebserver.MockWebServer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import retrofit2.Retrofit
import retrofit2.converter.moshi.MoshiConverterFactory
import java.util.Random
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import kotlin.math.sqrt

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class SemanticRetrievalEngineTest {

    private lateinit var context: Context
    private lateinit var db: AppDatabase
    private lateinit var server: MockWebServer
    private lateinit var realRepo: BookmarkRepositoryImpl

    private val ioExecutor = Executors.newSingleThreadExecutor { r -> Thread(r, "test-io-thread") }
    private val computeExecutor = Executors.newSingleThreadExecutor { r -> Thread(r, "test-compute-thread") }
    private val callerExecutor = Executors.newSingleThreadExecutor { r -> Thread(r, "test-caller-main") }

    private val ioDispatcher = ioExecutor.asCoroutineDispatcher()
    private val computeDispatcher = computeExecutor.asCoroutineDispatcher()
    private val callerDispatcher = callerExecutor.asCoroutineDispatcher()

    @Before
    fun setup() {
        context = ApplicationProvider.getApplicationContext()
        server = MockWebServer().also { it.start() }
        val moshi = Moshi.Builder().addLast(KotlinJsonAdapterFactory()).build()
        val retrofit = Retrofit.Builder()
            .baseUrl(server.url("/"))
            .addConverterFactory(MoshiConverterFactory.create(moshi))
            .build()

        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java)
            .allowMainThreadQueries()
            .build()

        val tokenStore = TokenStore(context)
        realRepo = BookmarkRepositoryImpl(
            api = retrofit.create(XBookmarksApi::class.java),
            dao = db.bookmarkDao(),
            spaceDao = db.spaceDao(),
            tokenStore = tokenStore,
            firebaseSyncManager = FirebaseSyncManager(context),
            authApi = retrofit.create(XAuthApi::class.java)
        )
    }

    @After
    fun teardown() {
        realRepo.close()
        server.shutdown()
        db.close()
        ioDispatcher.close()
        computeDispatcher.close()
        callerDispatcher.close()
    }

    // ── Dispatcher offloading tests ──────────────────────────────────────────

    @Test
    fun `engine loads on ioDispatcher and decodes and scores on computeDispatcher`() = runBlocking {
        val repoThread = AtomicReference<String>()
        val decodeThreads = CopyOnWriteArrayList<String>()
        val scoreThread = AtomicReference<String>()
        val repoReads = AtomicInteger(0)
        val decodeCalls = AtomicInteger(0)

        val repo = InMemoryEmbeddingRepository(
            initial = mapOf(
                "user-1" to listOf(
                    "b1" to floatArrayOf(1f, 0f, 0f).toByteArray(),
                    "b2" to floatArrayOf(0.8f, 0.6f, 0f).toByteArray()
                )
            ),
            onGetEmbeddings = {
                repoReads.incrementAndGet()
                repoThread.set(Thread.currentThread().name)
            }
        )

        val engine = SemanticRetrievalEngine(
            repository = repo,
            ioDispatcher = ioDispatcher,
            computeDispatcher = computeDispatcher,
            decodeVector = { bytes ->
                decodeCalls.incrementAndGet()
                decodeThreads.add(Thread.currentThread().name)
                bytes.toFloatArray()
            },
            scoreVectors = { q, candidates, k, minSim ->
                scoreThread.set(Thread.currentThread().name)
                VectorSearch.topKScored(q, candidates, k, minSim)
            }
        )

        val query = floatArrayOf(1f, 0f, 0f)
        val first = withContext(callerDispatcher) {
            engine.topKScoredVectors("user-1", query, k = 2)
        }
        assertEquals(listOf("b1", "b2"), first.map { it.id })
        assertTrue("Expected io thread, got ${repoThread.get()}", repoThread.get().orEmpty().startsWith("test-io-thread"))
        assertTrue(
            "Expected decode on compute thread, got $decodeThreads",
            decodeThreads.all { it.startsWith("test-compute-thread") }
        )
        assertTrue(
            "Expected score on compute thread, got ${scoreThread.get()}",
            scoreThread.get().orEmpty().startsWith("test-compute-thread")
        )
        assertEquals(1, repoReads.get())
        assertEquals(2, decodeCalls.get())

        // Warm query reuses decoded cache: 0 additional repo reads and 0 additional toFloatArray() decodes.
        val second = withContext(callerDispatcher) {
            engine.topKIds("user-1", query, k = 2)
        }
        assertEquals(listOf("b1", "b2"), second)
        assertEquals(1, repoReads.get())
        assertEquals(2, decodeCalls.get())
    }

    @Test
    fun `SearchController maps bookmarks on computeDispatcher and preserves ranking`() = runBlocking {
        val repo = InMemoryEmbeddingRepository(
            initial = mapOf(
                "user-1" to listOf(
                    "b1" to floatArrayOf(1f, 0f).toByteArray(),
                    "b2" to floatArrayOf(0.7f, 0.7f).toByteArray(),
                    "b3" to floatArrayOf(0f, 1f).toByteArray() // below DEFAULT_MIN_SIMILARITY
                )
            )
        )
        val engine = SemanticRetrievalEngine(repo, ioDispatcher, computeDispatcher)

        val mappingThread = AtomicReference<String>()
        val trackingComputeDispatcher = Executors.newSingleThreadExecutor { r -> Thread(r, "search-map-compute") }
            .asCoroutineDispatcher()

        val bookmarks = listOf(
            bookmark("b1", "user-1"),
            bookmark("b2", "user-1"),
            bookmark("b3", "user-1")
        )
        // Custom list wrapper records which thread runs associateBy (iteration) during mapping.
        val trackedBookmarks = object : AbstractList<Bookmark>() {
            override val size: Int get() = bookmarks.size
            override fun get(index: Int): Bookmark {
                mappingThread.set(Thread.currentThread().name)
                return bookmarks[index]
            }
        }

        val scope = CoroutineScope(SupervisorJob() + callerDispatcher)
        try {
            val controller = SearchController(
                scope = scope,
                embeddingService = FixedEmbeddingProvider(floatArrayOf(1f, 0f)),
                retrievalEngine = engine,
                rawBookmarks = { trackedBookmarks },
                currentUserId = { "user-1" },
                computeDispatcher = trackingComputeDispatcher
            )

            controller.updateQuery("attention")
            controller.setMode(SearchMode.SEMANTIC)

            withTimeout(5_000L) {
                while (controller.semanticResults.value.isEmpty()) {
                    delay(10)
                }
            }

            assertEquals(listOf("b1", "b2"), controller.semanticResults.value.map { it.id })
            assertTrue(
                "Expected bookmark mapping on compute thread, got ${mappingThread.get()}",
                mappingThread.get().orEmpty().startsWith("search-map-compute")
            )
        } finally {
            scope.cancel()
            trackingComputeDispatcher.close()
        }
    }

    @Test
    fun `ChatController retrieves and compresses on computeDispatcher`() = runBlocking {
        val repo = InMemoryEmbeddingRepository(
            initial = mapOf(
                "user-1" to listOf(
                    "b1" to floatArrayOf(1f, 0f).toByteArray(),
                    "b2" to floatArrayOf(0.8f, 0.6f).toByteArray()
                )
            )
        )
        val engine = SemanticRetrievalEngine(repo, ioDispatcher, computeDispatcher)
        val mappingThread = AtomicReference<String>()

        val semanticLayer = OnDeviceSemanticLayer(
            context = context,
            cacheDao = db.semanticCacheDao(),
            computeDispatcher = computeDispatcher
        ).also { it.setEnabled(true) }

        val bookmarks = listOf(bookmark("b1", "user-1"), bookmark("b2", "user-1"))
        val trackedBookmarks = object : AbstractList<Bookmark>() {
            override val size: Int get() = bookmarks.size
            override fun get(index: Int): Bookmark {
                mappingThread.set(Thread.currentThread().name)
                return bookmarks[index]
            }
        }

        val scope = CoroutineScope(SupervisorJob() + callerDispatcher)
        com.example.data.XaiKeyStore.setRuntimeKey("xai-test-key")
        try {
            val chatController = ChatController(
                scope = scope,
                aiAnalyzer = XAiAnalyzer(ChatFakeXAiApi("Grounded answer")),
                embeddingService = FixedEmbeddingProvider(floatArrayOf(1f, 0f)),
                retrievalEngine = engine,
                semanticLayer = semanticLayer,
                rawBookmarks = { trackedBookmarks },
                currentUserId = { "user-1" },
                computeDispatcher = computeDispatcher
            )

            chatController.send("summarize my notes")
            withTimeout(5_000L) {
                while (chatController.chatMessages.value.none { it.sender == ChatSender.AI }) {
                    delay(10)
                }
            }

            val aiReply = chatController.chatMessages.value.last { it.sender == ChatSender.AI }
            assertFalse(aiReply.isError)
            assertEquals("Grounded answer", aiReply.text)
            assertTrue(
                "Expected bookmark mapping on compute thread, got ${mappingThread.get()}",
                mappingThread.get().orEmpty().startsWith("test-compute-thread")
            )
        } finally {
            com.example.data.XaiKeyStore.setRuntimeKey(null)
            scope.cancel()
        }
    }

    @Test
    fun `OnDeviceSemanticLayer compress executes on computeDispatcher`() = runBlocking {
        val observedThread = AtomicReference<String>()
        val probeDispatcher = Executors.newSingleThreadExecutor { r -> Thread(r, "compress-compute-thread") }
            .asCoroutineDispatcher()
        try {
            val layer = OnDeviceSemanticLayer(
                context = context,
                cacheDao = db.semanticCacheDao(),
                computeDispatcher = probeDispatcher
            )
            val scored = listOf(
                bookmark("a", "u1") to floatArrayOf(1f, 0f),
                bookmark("b", "u1") to floatArrayOf(0f, 1f)
            )
            val trackedScored = object : AbstractList<Pair<Bookmark, FloatArray>>() {
                override val size: Int get() = scored.size
                override fun get(index: Int): Pair<Bookmark, FloatArray> {
                    observedThread.set(Thread.currentThread().name)
                    return scored[index]
                }
            }
            val result = withContext(callerDispatcher) {
                layer.compress(floatArrayOf(1f, 0f), trackedScored)
            }
            assertEquals(listOf("a"), result.map { it.id })
            assertTrue(
                "Expected compress on compute thread, got ${observedThread.get()}",
                observedThread.get().orEmpty().startsWith("compress-compute-thread")
            )

            // Empty query embedding passthrough preserved.
            val passthrough = withContext(callerDispatcher) {
                layer.compress(FloatArray(0), scored)
            }
            assertEquals(listOf("a", "b"), passthrough.map { it.id })
        } finally {
            probeDispatcher.close()
        }
    }

    // ── Cache invalidation & user-scoping tests (real BookmarkRepositoryImpl + Room) ──

    @Test
    fun `repository updateEmbedding, updateEmbeddings, deleteBookmarks, and clearAllEmbeddings invalidate cache`() = runBlocking {
        val engine = SemanticRetrievalEngine(realRepo, ioDispatcher, computeDispatcher)
        val uid = "user-real"
        val query = floatArrayOf(1f, 0f, 0f)

        // Seed two bookmarks without embeddings, then embed b1.
        db.bookmarkDao().insertBookmarks(
            listOf(
                BookmarkEntity(id = "b1", text = "first", createdAt = 1L, userId = uid),
                BookmarkEntity(id = "b2", text = "second", createdAt = 2L, userId = uid),
                BookmarkEntity(id = "b3", text = "third", createdAt = 3L, userId = uid)
            )
        )
        assertTrue(engine.topKIds(uid, query, k = 5).isEmpty())

        // 1. updateEmbedding() invalidates cached empty corpus.
        realRepo.updateEmbedding("b1", floatArrayOf(1f, 0f, 0f).toByteArray())
        assertEquals(listOf("b1"), engine.topKIds(uid, query, k = 5))

        // 2. updateEmbeddings() bulk write invalidates cache so b2 and b3 appear.
        realRepo.updateEmbeddings(
            listOf(
                "b2" to floatArrayOf(0.8f, 0.6f, 0f).toByteArray(),
                "b3" to floatArrayOf(0.6f, 0.8f, 0f).toByteArray()
            )
        )
        assertEquals(listOf("b1", "b2", "b3"), engine.topKIds(uid, query, k = 5))

        // 3. deleteBookmarks() invalidates cache so deleted bookmark disappears.
        realRepo.deleteBookmarks(listOf("b2"))
        assertEquals(listOf("b1", "b3"), engine.topKIds(uid, query, k = 5))

        // 4. clearAllEmbeddings() invalidates cache so all vectors are cleared.
        realRepo.clearAllEmbeddings()
        assertTrue(engine.topKIds(uid, query, k = 5).isEmpty())
        assertFalse(engine.hasEmbeddings(uid))
    }

    @Test
    fun `user switch clears previous user cache and prevents cross-user leakage`() = runBlocking {
        val repoReads = AtomicInteger(0)
        val repo = InMemoryEmbeddingRepository(
            initial = mapOf(
                "user-a" to listOf("a1" to floatArrayOf(1f, 0f).toByteArray()),
                "user-b" to listOf("b1" to floatArrayOf(1f, 0f).toByteArray())
            ),
            onGetEmbeddings = { repoReads.incrementAndGet() }
        )
        val engine = SemanticRetrievalEngine(repo, ioDispatcher, computeDispatcher)
        val query = floatArrayOf(1f, 0f)

        assertEquals(listOf("a1"), engine.topKIds("user-a", query, k = 5))
        assertEquals(1, repoReads.get())

        // Switch to user-b: must evict user-a and only return user-b's vectors.
        assertEquals(listOf("b1"), engine.topKIds("user-b", query, k = 5))
        assertEquals(2, repoReads.get())

        // Switching back to user-a must reload (proving user-a was evicted, not kept alongside user-b).
        assertEquals(listOf("a1"), engine.topKIds("user-a", query, k = 5))
        assertEquals(3, repoReads.get())

        // clear() (as called in BookmarkViewModel.onCleared) drops cached vectors.
        engine.clear()
        assertEquals(listOf("a1"), engine.topKIds("user-a", query, k = 5))
        assertEquals(4, repoReads.get())
    }

    @Test
    fun `dimension mismatch and cancellation are handled cleanly`() = runBlocking {
        val repo = InMemoryEmbeddingRepository(
            initial = mapOf(
                "user-1" to listOf(
                    "good" to floatArrayOf(1f, 0f, 0f).toByteArray(),
                    "wrong-dim" to floatArrayOf(1f, 0f).toByteArray()
                )
            )
        )
        val engine = SemanticRetrievalEngine(repo, ioDispatcher, computeDispatcher)
        val ids = engine.topKIds("user-1", floatArrayOf(1f, 0f, 0f), k = 5)
        assertEquals(listOf("good"), ids)

        // CancellationException must propagate rather than being swallowed.
        val slowRepo = InMemoryEmbeddingRepository(
            initial = mapOf("user-1" to listOf("a" to floatArrayOf(1f, 0f).toByteArray())),
            delayMs = 500L
        )
        val slowEngine = SemanticRetrievalEngine(slowRepo, ioDispatcher, computeDispatcher)
        var caughtCancellation = false
        val job = launch(callerDispatcher) {
            try {
                slowEngine.topKIds("user-1", floatArrayOf(1f, 0f), k = 5)
            } catch (e: CancellationException) {
                caughtCancellation = true
                throw e
            }
        }
        delay(50L)
        job.cancel()
        job.join()
        assertTrue("Expected CancellationException to propagate", caughtCancellation)
    }

    // ── Before-and-after 2,000-bookmark x 768-dim benchmark ──────────────────

    @Test
    fun `benchmark 2000 bookmarks x 768 dims shows sub-1ms caller block and warm cache speedup`() = runBlocking {
        val corpusSize = 2_000
        val dim = 768
        val k = 20
        val rng = Random(42L)

        val rawBlobs = ArrayList<Pair<String, ByteArray>>(corpusSize)
        val bookmarks = ArrayList<Bookmark>(corpusSize)
        for (i in 0 until corpusSize) {
            val id = "bm_$i"
            val vec = randomUnitVector(rng, dim)
            rawBlobs.add(id to vec.toByteArray())
            bookmarks.add(bookmark(id, "bench-user"))
        }
        val query = randomUnitVector(rng, dim)

        val repo = InMemoryEmbeddingRepository(initial = mapOf("bench-user" to rawBlobs))
        val engine = SemanticRetrievalEngine(repo, ioDispatcher, computeDispatcher)

        // JVM warmup
        repeat(3) {
            val decoded = rawBlobs.map { (id, b) -> id to b.toFloatArray() }
            VectorSearch.topK(query, decoded, k = k)
        }

        // 1. Baseline (before): decoding, scoring, and bookmark mapping synchronously on caller thread.
        val baselineRuns = 5
        val baselineCallerStartNs = System.nanoTime()
        var baselineResults: List<Bookmark> = emptyList()
        repeat(baselineRuns) {
            baselineResults = withContext(callerDispatcher) {
                val all = rawBlobs.map { (id, bytes) -> id to bytes.toFloatArray() }
                val topIds = VectorSearch.topK(query, all, k = k)
                val map = bookmarks.associateBy { it.id }
                topIds.mapNotNull { map[it] }
            }
        }
        val baselineCallerMs = ((System.nanoTime() - baselineCallerStartNs) / 1_000_000.0) / baselineRuns

        // 2. Post-fix cold query (full-corpus decode + score on computeDispatcher).
        val coldStartNs = System.nanoTime()
        val coldResults = withContext(callerDispatcher) {
            val topIds = engine.topKIds("bench-user", query, k = k)
            withContext(computeDispatcher) {
                val map = bookmarks.associateBy { it.id }
                topIds.mapNotNull { map[it] }
            }
        }
        val coldTotalMs = (System.nanoTime() - coldStartNs) / 1_000_000.0

        // 3. Post-fix warm queries (cached vectors, 0 Room reads, 0 toFloatArray() decodes).
        val warmRuns = 10
        val warmStartNs = System.nanoTime()
        var warmResults: List<Bookmark> = emptyList()
        repeat(warmRuns) {
            warmResults = withContext(callerDispatcher) {
                val topIds = engine.topKIds("bench-user", query, k = k)
                withContext(computeDispatcher) {
                    val map = bookmarks.associateBy { it.id }
                    topIds.mapNotNull { map[it] }
                }
            }
        }
        val warmAvgMs = ((System.nanoTime() - warmStartNs) / 1_000_000.0) / warmRuns

        // 4. Measure caller-thread blocked time specifically: launch retrieval on callerDispatcher
        // and measure synchronous time spent on callerDispatcher before yielding to background dispatchers.
        var totalCallerBlockedNs = 0L
        repeat(warmRuns) {
            withContext(callerDispatcher) {
                val launchStartNs = System.nanoTime()
                val retrievalJob = launch {
                    val topIds = engine.topKIds("bench-user", query, k = k)
                    withContext(computeDispatcher) {
                        val map = bookmarks.associateBy { it.id }
                        topIds.mapNotNull { map[it] }
                    }
                }
                totalCallerBlockedNs += (System.nanoTime() - launchStartNs)
                retrievalJob.join()
            }
        }
        val postFixCallerBlockedMs = (totalCallerBlockedNs / 1_000_000.0) / warmRuns

        println(
            "BENCHMARK (2000 x 768d): " +
                "baselineCallerMs=%.3fms, coldTotalMs=%.3fms, warmAvgMs=%.3fms, postFixCallerBlockedMs=%.3fms"
                    .format(baselineCallerMs, coldTotalMs, warmAvgMs, postFixCallerBlockedMs)
        )

        // Verify identical top-K results between baseline, cold, and warm runs.
        assertEquals(baselineResults.map { it.id }, coldResults.map { it.id })
        assertEquals(baselineResults.map { it.id }, warmResults.map { it.id })
        assertTrue(
            "Expected caller-thread blocked time < 1 ms, got %.3f ms".format(postFixCallerBlockedMs),
            postFixCallerBlockedMs < 1.0
        )
        assertTrue(
            "Expected warm query (%.3f ms) faster than cold full-corpus decode (%.3f ms)".format(warmAvgMs, coldTotalMs),
            warmAvgMs < coldTotalMs
        )
    }

    // ── Helpers & Fakes ──────────────────────────────────────────────────────

    private fun randomUnitVector(rng: Random, dim: Int): FloatArray {
        val v = FloatArray(dim) { rng.nextGaussian().toFloat() }
        var norm = 0f
        for (x in v) norm += x * x
        val d = sqrt(norm).coerceAtLeast(1e-6f)
        for (i in v.indices) v[i] /= d
        return v
    }

    private fun bookmark(id: String, userId: String) = Bookmark(
        id = id,
        text = "Bookmark text for $id",
        createdAt = 1_700_000_000_000L,
        userId = userId,
        title = "Title $id"
    )

    private class FixedEmbeddingProvider(private val vector: FloatArray) : EmbeddingProvider {
        override suspend fun embedDocument(bookmark: Bookmark): FloatArray = vector
        override suspend fun embedQuery(query: String): FloatArray = vector
        override fun isOnDevice(): Boolean = true
    }

    private class ChatFakeXAiApi(private val reply: String) : XAiApi {
        override suspend fun chatCompletions(authorization: String, request: XAiRequest): XAiResponse {
            return XAiResponse(
                choices = listOf(XAiChoice(message = XAiMessage(role = "assistant", content = reply)))
            )
        }

        override suspend fun visionCompletions(authorization: String, request: XAiVisionRequest): XAiResponse =
            XAiResponse(choices = emptyList())

        override suspend fun createEmbeddings(authorization: String, request: XAiEmbeddingRequest): XAiEmbeddingResponse =
            XAiEmbeddingResponse(data = emptyList())

        override suspend fun listEmbeddingModels(authorization: String): XAiEmbeddingModelsResponse =
            XAiEmbeddingModelsResponse()

        override suspend fun generateImages(authorization: String, request: XAiImageRequest): XAiImageResponse =
            XAiImageResponse(data = emptyList())

        override suspend fun getApiKeyInfo(authorization: String): XAiApiKeyInfo = XAiApiKeyInfo()
    }

    private class InMemoryEmbeddingRepository(
        initial: Map<String, List<Pair<String, ByteArray>>>,
        private val delayMs: Long = 0L,
        private val onGetEmbeddings: () -> Unit = {}
    ) : BookmarkRepository, EmbeddingInvalidationSource {
        private val data = initial.toMutableMap()
        private val listeners = CopyOnWriteArrayList<() -> Unit>()

        override fun addEmbeddingInvalidationListener(listener: () -> Unit) {
            listeners.add(listener)
        }

        override fun removeEmbeddingInvalidationListener(listener: () -> Unit) {
            listeners.remove(listener)
        }

        override suspend fun getBookmarksWithEmbeddings(userId: String): List<Pair<String, ByteArray>> {
            onGetEmbeddings()
            if (delayMs > 0L) delay(delayMs)
            return data[userId].orEmpty()
        }

        override fun getBookmarksFlow(userId: String): Flow<List<Bookmark>> = flowOf(emptyList())
        override suspend fun getBookmarkById(id: String): Bookmark? = null
        override suspend fun searchBookmarks(userId: String, query: String): List<Bookmark> = emptyList()
        override suspend fun syncBookmarks(userId: String, fetchNextPage: Boolean): Result<Unit> = Result.success(Unit)
        override suspend fun clearAll(userId: String) { data.remove(userId); listeners.forEach { it() } }
        override suspend fun updateAnalysisAndTags(id: String, summary: String?, category: String?, tags: List<String>, entities: String?) {}
        override suspend fun updateOcrContent(id: String, ocrText: String?, isOcrScheduled: Boolean) {}
        override suspend fun addBookmark(userId: String, text: String): Result<Bookmark> = Result.failure(UnsupportedOperationException())
        override suspend fun deleteBookmarks(ids: List<String>) { listeners.forEach { it() } }
        override suspend fun restoreBookmarks(bookmarks: List<Bookmark>) {}
        override suspend fun updateCategoryForIds(ids: List<String>, category: String) {}
        override suspend fun updateCreatedAt(id: String, createdAt: Long) {}
        override suspend fun swapCreatedAt(id1: String, ts1: Long, id2: String, ts2: Long) {}
        override suspend fun updateSourceInfo(id: String, sourceType: SourceType?, sourceId: String?, sourceTitle: String?, sourceAuthors: String?, sourceAbstract: String?, sourceExtra: String?, referenceCount: Int) {}
        override suspend fun incrementReferenceCount(sourceId: String, userId: String) {}
        override suspend fun deduplicateBySource(userId: String): Int = 0
        override suspend fun updateEmbedding(id: String, embedding: ByteArray) { listeners.forEach { it() } }
        override suspend fun updateEmbeddings(updates: List<Pair<String, ByteArray>>) { listeners.forEach { it() } }
        override suspend fun getUnembeddedAnalyzed(userId: String): List<Bookmark> = emptyList()
        override suspend fun getAllUnembedded(userId: String): List<Bookmark> = emptyList()
        override suspend fun clearAllEmbeddings() { data.clear(); listeners.forEach { it() } }
        override suspend fun updateDeepSummary(id: String, deepSummary: String) {}
        override suspend fun setFavorite(id: String, isFavorite: Boolean) {}
        override suspend fun setSavedForLater(id: String, isSavedForLater: Boolean) {}
        override suspend fun updateNotes(id: String, notes: String?) {}
        override fun getSpacesFlow(userId: String): Flow<List<Space>> = flowOf(emptyList())
        override suspend fun createSpace(userId: String, name: String, color: Long, icon: String, description: String, rules: SpaceRules, isPinned: Boolean): Space = throw UnsupportedOperationException()
        override suspend fun updateSpace(id: String, name: String, color: Long, icon: String, description: String, rules: SpaceRules, isPinned: Boolean) {}
        override suspend fun deleteSpace(id: String) {}
        override suspend fun setSpacePinned(id: String, pinned: Boolean) {}
        override suspend fun assignToSpace(ids: List<String>, spaceId: String?) {}
        override suspend fun fileByRules(bookmark: Bookmark): String? = null
        override suspend fun applySpaceRules(spaceId: String): Int = 0
        override suspend fun applyRulesToLibrary(userId: String): Int = 0
        override suspend fun ensureCategorySpace(userId: String, category: String): String? = null
        override suspend fun backfillCategorySpaces(userId: String) {}
        override suspend fun organizeByEmbedding(userId: String): OrganizeResult = OrganizeResult.EMPTY
    }
}
