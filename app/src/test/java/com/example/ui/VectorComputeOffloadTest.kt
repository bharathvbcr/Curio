package com.example.ui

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
import com.example.data.semantic.OnDeviceSemanticLayer
import com.example.data.semantic.RagCompressor
import com.example.data.semantic.SemanticPreference
import com.example.domain.model.Bookmark
import com.example.domain.model.OrganizeResult
import com.example.domain.model.SourceType
import com.example.domain.model.Space
import com.example.domain.model.SpaceRules
import com.example.domain.repo.BookmarkRepository
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Runnable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import java.lang.management.ManagementFactory
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import kotlin.coroutines.CoroutineContext
import kotlin.random.Random

/**
 * Verifies that CPU-bound vector decoding ([ByteArray.toFloatArray]) and similarity scoring
 * ([VectorSearch.topKScored]) inside [SemanticRetrievalEngine], bookmark lookup mapping, and MMR compression
 * ([RagCompressor.compress]) are offloaded to the injected `computeDispatcher` rather than
 * blocking the caller (`Dispatchers.Main`) thread, while preserving exact ranking order,
 * `MutableStateFlow` updates on the caller scope, and prompt cancellation.
 */
@RunWith(RobolectricTestRunner::class)
class VectorComputeOffloadTest {

    private lateinit var context: Context
    private lateinit var db: AppDatabase
    private lateinit var callerExecutor: java.util.concurrent.ExecutorService
    private lateinit var computeExecutor: java.util.concurrent.ExecutorService
    private lateinit var callerDispatcher: CoroutineDispatcher
    private lateinit var computeDispatcher: RecordingDispatcher
    private var callerThreadId: Long = -1L
    private var computeThreadId: Long = -1L

    private val threadMxBean = ManagementFactory.getThreadMXBean()

    @Before
    fun setup() {
        context = ApplicationProvider.getApplicationContext()
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java)
            .allowMainThreadQueries()
            .build()
        SemanticPreference.setEnabled(context, true)

        callerExecutor = Executors.newSingleThreadExecutor { r ->
            Thread(r, CALLER_THREAD_NAME).apply { isDaemon = true }
        }
        computeExecutor = Executors.newSingleThreadExecutor { r ->
            Thread(r, COMPUTE_THREAD_NAME).apply { isDaemon = true }
        }
        callerDispatcher = callerExecutor.asCoroutineDispatcher()
        computeDispatcher = RecordingDispatcher(computeExecutor.asCoroutineDispatcher())

        // Warm up both threads and record their JVM thread IDs for CPU-time measurement.
        callerThreadId = callerExecutor.submit<Long> { Thread.currentThread().threadId() }.get()
        computeThreadId = computeExecutor.submit<Long> { Thread.currentThread().threadId() }.get()
    }

    @After
    fun teardown() {
        db.close()
        callerExecutor.shutdownNow()
        computeExecutor.shutdownNow()
    }

    @Test
    fun `SearchController runSemanticSearch offloads vector work and updates flows on caller thread`() =
        runBlocking(callerDispatcher) {
            val corpus = SyntheticCorpus.generate(count = 200, dim = 64, seed = 42)
            val rawBookmarksThreads = CopyOnWriteArrayList<String>()
            val flowUpdateThreads = CopyOnWriteArrayList<String>()

            val controller = SearchController(
                scope = this,
                embeddingService = FakeEmbeddingProvider(corpus.queryEmbedding),
                retrievalEngine = retrievalEngine(FakeBookmarkRepository(corpus.rawEmbeddings), computeDispatcher),
                rawBookmarks = {
                    rawBookmarksThreads.add(Thread.currentThread().name)
                    corpus.bookmarks
                },
                currentUserId = { "user-1" },
                computeDispatcher = computeDispatcher
            )

            // Observe flow emissions on the caller thread.
            val collectorJob = launch(callerDispatcher) {
                controller.semanticResults.collect {
                    flowUpdateThreads.add(Thread.currentThread().name)
                }
            }

            controller.runSemanticSearch("transformers")
            collectorJob.cancel()

            assertEquals(
                "SearchController.runSemanticSearch must dispatch cold-cache decode, scoring, and mapping onto computeDispatcher",
                COLD_SEARCH_COMPUTE_DISPATCHES,
                computeDispatcher.dispatchCount.get()
            )
            assertTrue(
                "Compute work must execute on $COMPUTE_THREAD_NAME, saw ${computeDispatcher.observedThreads}",
                computeDispatcher.observedThreads.isNotEmpty() &&
                    computeDispatcher.observedThreads.all { it.startsWith(COMPUTE_THREAD_NAME) }
            )
            assertEquals(1, rawBookmarksThreads.size)
            assertTrue(
                "rawBookmarks() must be snapshotted on caller thread, saw $rawBookmarksThreads",
                rawBookmarksThreads.all { it.startsWith(CALLER_THREAD_NAME) }
            )
            assertTrue(
                "MutableStateFlow updates must remain on caller thread, saw $flowUpdateThreads",
                flowUpdateThreads.all { it.startsWith(CALLER_THREAD_NAME) }
            )
            assertFalse(controller.isSemanticLoading.value)

            // Verify exact ranking equivalence against direct VectorSearch.topK().
            val expectedIds = VectorSearch.topK(
                corpus.queryEmbedding,
                corpus.rawEmbeddings.map { (id, bytes) -> id to bytes.toFloatArray() },
                k = 20
            )
            assertEquals(expectedIds, controller.semanticResults.value.map { it.id })
        }

    @Test
    fun `ChatController retrieveRagContextScored offloads vector work and preserves ranking and vectors`() =
        runBlocking(callerDispatcher) {
            val corpus = SyntheticCorpus.generate(count = 200, dim = 64, seed = 99)
            val rawBookmarksThreads = CopyOnWriteArrayList<String>()

            val semanticLayer = OnDeviceSemanticLayer(
                context = context,
                cacheDao = db.semanticCacheDao(),
                computeDispatcher = computeDispatcher
            )
            val controller = ChatController(
                scope = this,
                aiAnalyzer = XAiAnalyzer(FakeXAiApi()),
                embeddingService = FakeEmbeddingProvider(corpus.queryEmbedding),
                retrievalEngine = retrievalEngine(FakeBookmarkRepository(corpus.rawEmbeddings), computeDispatcher),
                semanticLayer = semanticLayer,
                rawBookmarks = {
                    rawBookmarksThreads.add(Thread.currentThread().name)
                    corpus.bookmarks
                },
                currentUserId = { "user-1" },
                computeDispatcher = computeDispatcher
            )

            val result = controller.retrieveRagContextScored(corpus.queryEmbedding, "user-1")

            assertEquals(
                "ChatController.retrieveRagContextScored must dispatch cold-cache decode, scoring, and mapping onto computeDispatcher",
                COLD_SEARCH_COMPUTE_DISPATCHES,
                computeDispatcher.dispatchCount.get()
            )
            assertTrue(
                "Compute work must execute on $COMPUTE_THREAD_NAME, saw ${computeDispatcher.observedThreads}",
                computeDispatcher.observedThreads.isNotEmpty() &&
                    computeDispatcher.observedThreads.all { it.startsWith(COMPUTE_THREAD_NAME) }
            )
            assertEquals(1, rawBookmarksThreads.size)
            assertTrue(
                "rawBookmarks() must be snapshotted on caller thread, saw $rawBookmarksThreads",
                rawBookmarksThreads.all { it.startsWith(CALLER_THREAD_NAME) }
            )
            assertTrue(
                "Expected to resume on $CALLER_THREAD_NAME, saw ${Thread.currentThread().name}",
                Thread.currentThread().name.startsWith(CALLER_THREAD_NAME)
            )

            // Verify exact ranking and embedding equivalence against direct VectorSearch.topKScored().
            val decoded = corpus.rawEmbeddings.map { (id, bytes) -> id to bytes.toFloatArray() }
            val embById = decoded.toMap()
            val expectedIds = VectorSearch.topKScored(corpus.queryEmbedding, decoded, k = 15)
                .map { it.first }
            assertEquals(expectedIds, result.map { it.first.id })
            result.forEach { (bookmark, vec) ->
                assertArrayEquals(embById[bookmark.id], vec, 1e-6f)
            }
        }

    @Test
    fun `OnDeviceSemanticLayer compress offloads MMR compression and preserves empty-embedding passthrough`() =
        runBlocking(callerDispatcher) {
            val corpus = SyntheticCorpus.generate(count = 30, dim = 64, seed = 7)
            val scored = corpus.bookmarks.zip(corpus.decodedVectors)
            val compressor = RagCompressor()
            val layer = OnDeviceSemanticLayer(
                context = context,
                cacheDao = db.semanticCacheDao(),
                compressor = compressor,
                computeDispatcher = computeDispatcher
            )

            // 1. Null / empty queryEmbedding should pass through without dispatching.
            val nullPass = layer.compress(null, scored)
            val emptyPass = layer.compress(FloatArray(0), scored)
            assertEquals(corpus.bookmarks.map { it.id }, nullPass.map { it.id })
            assertEquals(corpus.bookmarks.map { it.id }, emptyPass.map { it.id })
            assertEquals(0, computeDispatcher.dispatchCount.get())

            // 2. Non-empty queryEmbedding must run on computeDispatcher and match RagCompressor.
            val compressed = layer.compress(corpus.queryEmbedding, scored)
            assertEquals(
                "OnDeviceSemanticLayer.compress must dispatch onto computeDispatcher",
                1,
                computeDispatcher.dispatchCount.get()
            )
            assertTrue(
                "Compression must execute on $COMPUTE_THREAD_NAME, saw ${computeDispatcher.observedThreads}",
                computeDispatcher.observedThreads.isNotEmpty() &&
                    computeDispatcher.observedThreads.all { it.startsWith(COMPUTE_THREAD_NAME) }
            )
            assertTrue(
                "Expected to resume on $CALLER_THREAD_NAME, saw ${Thread.currentThread().name}",
                Thread.currentThread().name.startsWith(CALLER_THREAD_NAME)
            )

            val expected = compressor.compress(corpus.queryEmbedding, scored)
            assertEquals(expected.map { it.id }, compressed.map { it.id })
        }

    @Test
    fun `ChatController send calls suspending semanticLayer compress and updates state on caller thread`() =
        runBlocking(callerDispatcher) {
            val corpus = SyntheticCorpus.generate(count = 60, dim = 64, seed = 13)
            val chatComputeDispatcher = RecordingDispatcher(computeExecutor.asCoroutineDispatcher())
            val compressComputeDispatcher = RecordingDispatcher(computeExecutor.asCoroutineDispatcher())

            val semanticLayer = OnDeviceSemanticLayer(
                context = context,
                cacheDao = db.semanticCacheDao(),
                computeDispatcher = compressComputeDispatcher
            )
            val scope = CoroutineScope(SupervisorJob() + callerDispatcher)
            val controller = ChatController(
                scope = scope,
                aiAnalyzer = XAiAnalyzer(FakeXAiApi()),
                embeddingService = FakeEmbeddingProvider(corpus.queryEmbedding),
                retrievalEngine = retrievalEngine(FakeBookmarkRepository(corpus.rawEmbeddings), chatComputeDispatcher),
                semanticLayer = semanticLayer,
                rawBookmarks = { corpus.bookmarks },
                currentUserId = { "user-1" },
                computeDispatcher = chatComputeDispatcher
            )

            val done = CompletableDeferred<Unit>()
            val collectorJob = launch(callerDispatcher) {
                controller.isChatLoading.collect { loading ->
                    if (!loading && controller.chatMessages.value.size >= 2) {
                        done.complete(Unit)
                    }
                }
            }

            controller.send("Summarize my attention papers")
            done.await()
            collectorJob.cancel()
            scope.cancel()

            assertEquals(
                "ChatController.send must offload retrieveRagContextScored onto computeDispatcher",
                COLD_SEARCH_COMPUTE_DISPATCHES,
                chatComputeDispatcher.dispatchCount.get()
            )
            assertEquals(
                "ChatController.send must invoke suspending semanticLayer.compress on computeDispatcher",
                1,
                compressComputeDispatcher.dispatchCount.get()
            )
            assertFalse(controller.isChatLoading.value)
            assertEquals(2, controller.chatMessages.value.size)
            assertEquals(ChatSender.USER, controller.chatMessages.value[0].sender)
            assertEquals(ChatSender.AI, controller.chatMessages.value[1].sender)
        }

    @Test
    fun `SearchController and ChatController rethrow CancellationException cleanly`() =
        runBlocking(callerDispatcher) {
            val corpus = SyntheticCorpus.generate(count = 50, dim = 32, seed = 5)
            val enteredRepo = CompletableDeferred<Unit>()
            val cancellingRepo = FakeBookmarkRepository(corpus.rawEmbeddings) {
                enteredRepo.complete(Unit)
                delay(10_000L)
            }

            // 1. SearchController.runSemanticSearch rethrows CancellationException
            val searchController = SearchController(
                scope = this,
                embeddingService = FakeEmbeddingProvider(corpus.queryEmbedding),
                retrievalEngine = retrievalEngine(cancellingRepo, computeDispatcher),
                rawBookmarks = { corpus.bookmarks },
                currentUserId = { "user-1" },
                computeDispatcher = computeDispatcher
            )
            var searchCaughtCancellation = false
            val searchJob = launch(callerDispatcher) {
                try {
                    searchController.runSemanticSearch("cancel me")
                } catch (e: CancellationException) {
                    searchCaughtCancellation = true
                    throw e
                }
            }
            enteredRepo.await()
            searchJob.cancel()
            searchJob.join()
            assertTrue("SearchController must rethrow CancellationException", searchCaughtCancellation)
            assertFalse(searchController.isSemanticLoading.value)

            // 2. ChatController.retrieveRagContextScored rethrows CancellationException
            val enteredChatRepo = CompletableDeferred<Unit>()
            val cancellingChatRepo = FakeBookmarkRepository(corpus.rawEmbeddings) {
                enteredChatRepo.complete(Unit)
                delay(10_000L)
            }
            val chatController = ChatController(
                scope = this,
                aiAnalyzer = XAiAnalyzer(FakeXAiApi()),
                embeddingService = FakeEmbeddingProvider(corpus.queryEmbedding),
                retrievalEngine = retrievalEngine(cancellingChatRepo, computeDispatcher),
                semanticLayer = OnDeviceSemanticLayer(
                    context = context,
                    cacheDao = db.semanticCacheDao(),
                    computeDispatcher = computeDispatcher
                ),
                rawBookmarks = { corpus.bookmarks },
                currentUserId = { "user-1" },
                computeDispatcher = computeDispatcher
            )
            var chatCaughtCancellation = false
            val chatJob = launch(callerDispatcher) {
                try {
                    chatController.retrieveRagContextScored(corpus.queryEmbedding, "user-1")
                    fail("Expected CancellationException to be rethrown, not swallowed into fallback")
                } catch (e: CancellationException) {
                    chatCaughtCancellation = true
                    throw e
                }
            }
            enteredChatRepo.await()
            chatJob.cancel()
            chatJob.join()
            assertTrue("ChatController must rethrow CancellationException", chatCaughtCancellation)
        }

    @Test
    fun `rapid query edits in SearchController cancel previous search and publish only latest query`() =
        runBlocking(callerDispatcher) {
            val corpus = SyntheticCorpus.generate(count = 80, dim = 32, seed = 21)
            val firstQueryEmbedding = FloatArray(32) { i -> if (i == 0) 1f else 0f }
            val latestQueryEmbedding = corpus.queryEmbedding

            val controller = SearchController(
                scope = this,
                embeddingService = object : EmbeddingProvider {
                    override suspend fun embedDocument(bookmark: Bookmark): FloatArray? = null
                    override suspend fun embedQuery(query: String): FloatArray =
                        if (query == "final query") latestQueryEmbedding else firstQueryEmbedding
                    override fun isOnDevice(): Boolean = true
                },
                retrievalEngine = retrievalEngine(FakeBookmarkRepository(corpus.rawEmbeddings), computeDispatcher),
                rawBookmarks = { corpus.bookmarks },
                currentUserId = { "user-1" },
                computeDispatcher = computeDispatcher
            )

            controller.setMode(SearchMode.SEMANTIC)
            controller.updateQuery("f")
            delay(50)
            controller.updateQuery("fi")
            delay(50)
            controller.updateQuery("final query")

            // Wait past the 300ms debounce and compute completion.
            val deadline = System.currentTimeMillis() + 5_000L
            while (controller.semanticResults.value.isEmpty() && System.currentTimeMillis() < deadline) {
                delay(20)
            }
            // Wait until loading clears.
            while (controller.isSemanticLoading.value && System.currentTimeMillis() < deadline) {
                delay(10)
            }

            val expectedLatestIds = VectorSearch.topK(
                latestQueryEmbedding,
                corpus.rawEmbeddings.map { (id, bytes) -> id to bytes.toFloatArray() },
                k = 20
            )
            assertEquals(expectedLatestIds, controller.semanticResults.value.map { it.id })
            assertEquals(
                "Debounced rapid edits should only run one (cold-cache) search for the latest query",
                COLD_SEARCH_COMPUTE_DISPATCHES,
                computeDispatcher.dispatchCount.get()
            )
        }

    @Test
    fun `benchmark 2000-bookmark 768-dim corpus caller-thread blocked time drops below frame budget`() =
        runBlocking(callerDispatcher) {
            val corpus = SyntheticCorpus.generate(count = 2_000, dim = 768, seed = 2026)
            val repo = FakeBookmarkRepository(corpus.rawEmbeddings)
            val embedder = FakeEmbeddingProvider(corpus.queryEmbedding)
            val xAi = XAiAnalyzer(FakeXAiApi())

            // Warm up JIT on a small slice so measurements reflect steady-state compute.
            val warmupLayer = OnDeviceSemanticLayer(context, db.semanticCacheDao(), computeDispatcher = computeDispatcher)
            val warmupScored = corpus.bookmarks.take(15).zip(corpus.decodedVectors.take(15))
            warmupLayer.compress(corpus.queryEmbedding, warmupScored)
            computeDispatcher.reset()

            // --- 1. SearchController.runSemanticSearch() ---
            val searchBaselineController = SearchController(
                scope = this,
                embeddingService = embedder,
                retrievalEngine = retrievalEngine(repo, callerDispatcher),
                rawBookmarks = { corpus.bookmarks },
                currentUserId = { "user-1" },
                computeDispatcher = callerDispatcher // simulates pre-fix Main-thread execution
            )
            val searchOffloadedController = SearchController(
                scope = this,
                embeddingService = embedder,
                retrievalEngine = retrievalEngine(repo, computeDispatcher),
                rawBookmarks = { corpus.bookmarks },
                currentUserId = { "user-1" },
                computeDispatcher = computeDispatcher
            )

            val searchBaselineCpuMs = measureCallerCpuMs {
                searchBaselineController.runSemanticSearch("neural scaling laws")
            }
            val (searchOffloadCallerCpuMs, searchOffloadWorkerCpuMs) = measureCallerAndComputeCpuMs {
                searchOffloadedController.runSemanticSearch("neural scaling laws")
            }

            assertEquals(
                "Offloaded SearchController must return identical bookmark IDs and order",
                searchBaselineController.semanticResults.value.map { it.id },
                searchOffloadedController.semanticResults.value.map { it.id }
            )
            assertTrue(
                "Offloaded SearchController must run on computeDispatcher",
                computeDispatcher.dispatchCount.get() >= 1 && searchOffloadWorkerCpuMs > 0.0
            )
            assertTrue(
                "SearchController caller-thread blocked time (${searchOffloadCallerCpuMs}ms) must be < 16.6ms frame budget",
                searchOffloadCallerCpuMs < 16.6
            )

            // --- 2. ChatController.retrieveRagContextScored() ---
            computeDispatcher.reset()
            val chatBaselineController = ChatController(
                scope = this,
                aiAnalyzer = xAi,
                embeddingService = embedder,
                retrievalEngine = retrievalEngine(repo, callerDispatcher),
                semanticLayer = OnDeviceSemanticLayer(context, db.semanticCacheDao(), computeDispatcher = callerDispatcher),
                rawBookmarks = { corpus.bookmarks },
                currentUserId = { "user-1" },
                computeDispatcher = callerDispatcher
            )
            val chatOffloadedController = ChatController(
                scope = this,
                aiAnalyzer = xAi,
                embeddingService = embedder,
                retrievalEngine = retrievalEngine(repo, computeDispatcher),
                semanticLayer = OnDeviceSemanticLayer(context, db.semanticCacheDao(), computeDispatcher = computeDispatcher),
                rawBookmarks = { corpus.bookmarks },
                currentUserId = { "user-1" },
                computeDispatcher = computeDispatcher
            )

            var chatBaselineResults: List<Pair<Bookmark, FloatArray>> = emptyList()
            val chatBaselineCpuMs = measureCallerCpuMs {
                chatBaselineResults = chatBaselineController.retrieveRagContextScored(corpus.queryEmbedding, "user-1")
            }
            var chatOffloadedResults: List<Pair<Bookmark, FloatArray>> = emptyList()
            val (chatOffloadCallerCpuMs, chatOffloadWorkerCpuMs) = measureCallerAndComputeCpuMs {
                chatOffloadedResults = chatOffloadedController.retrieveRagContextScored(corpus.queryEmbedding, "user-1")
            }

            assertEquals(
                "Offloaded ChatController must return identical bookmark IDs and order",
                chatBaselineResults.map { it.first.id },
                chatOffloadedResults.map { it.first.id }
            )
            assertTrue(
                "Offloaded ChatController must run on computeDispatcher",
                computeDispatcher.dispatchCount.get() >= 1 && chatOffloadWorkerCpuMs > 0.0
            )
            assertTrue(
                "ChatController caller-thread blocked time (${chatOffloadCallerCpuMs}ms) must be < 16.6ms frame budget",
                chatOffloadCallerCpuMs < 16.6
            )

            // --- 3. OnDeviceSemanticLayer.compress() ---
            computeDispatcher.reset()
            val compressInput = chatOffloadedResults.ifEmpty {
                corpus.bookmarks.take(15).zip(corpus.decodedVectors.take(15))
            }
            val layerBaseline = OnDeviceSemanticLayer(
                context = context,
                cacheDao = db.semanticCacheDao(),
                computeDispatcher = callerDispatcher
            )
            val layerOffloaded = OnDeviceSemanticLayer(
                context = context,
                cacheDao = db.semanticCacheDao(),
                computeDispatcher = computeDispatcher
            )

            var compressBaselineResults: List<Bookmark> = emptyList()
            val compressBaselineCpuMs = measureCallerCpuMs {
                compressBaselineResults = layerBaseline.compress(corpus.queryEmbedding, compressInput)
            }
            var compressOffloadedResults: List<Bookmark> = emptyList()
            val (compressOffloadCallerCpuMs, compressOffloadWorkerCpuMs) = measureCallerAndComputeCpuMs {
                compressOffloadedResults = layerOffloaded.compress(corpus.queryEmbedding, compressInput)
            }

            assertEquals(
                "Offloaded OnDeviceSemanticLayer.compress must return identical bookmark IDs and order",
                compressBaselineResults.map { it.id },
                compressOffloadedResults.map { it.id }
            )
            assertTrue(
                "Offloaded OnDeviceSemanticLayer.compress must run on computeDispatcher",
                computeDispatcher.dispatchCount.get() >= 1 && compressOffloadWorkerCpuMs > 0.0
            )
            assertTrue(
                "OnDeviceSemanticLayer.compress caller-thread blocked time (${compressOffloadCallerCpuMs}ms) must be < 16.6ms frame budget",
                compressOffloadCallerCpuMs < 16.6
            )

            println(
                """
                |=== 2,000-bookmark x 768-dim Benchmark (Caller-Thread CPU ms) ===
                |SearchController.runSemanticSearch:
                |  Baseline (caller thread): ${"%.3f".format(searchBaselineCpuMs)} ms
                |  Offloaded (caller thread): ${"%.3f".format(searchOffloadCallerCpuMs)} ms  (compute thread: ${"%.3f".format(searchOffloadWorkerCpuMs)} ms)
                |ChatController.retrieveRagContextScored:
                |  Baseline (caller thread): ${"%.3f".format(chatBaselineCpuMs)} ms
                |  Offloaded (caller thread): ${"%.3f".format(chatOffloadCallerCpuMs)} ms  (compute thread: ${"%.3f".format(chatOffloadWorkerCpuMs)} ms)
                |OnDeviceSemanticLayer.compress (top-15 x 768-dim MMR):
                |  Baseline (caller thread): ${"%.3f".format(compressBaselineCpuMs)} ms
                |  Offloaded (caller thread): ${"%.3f".format(compressOffloadCallerCpuMs)} ms  (compute thread: ${"%.3f".format(compressOffloadWorkerCpuMs)} ms)
                """.trimMargin()
            )
        }

    private suspend fun measureCallerCpuMs(block: suspend () -> Unit): Double {
        val before = threadMxBean.getThreadCpuTime(callerThreadId).coerceAtLeast(0L)
        block()
        val after = threadMxBean.getThreadCpuTime(callerThreadId).coerceAtLeast(0L)
        return (after - before) / 1_000_000.0
    }

    private suspend fun measureCallerAndComputeCpuMs(block: suspend () -> Unit): Pair<Double, Double> {
        val callerBefore = threadMxBean.getThreadCpuTime(callerThreadId).coerceAtLeast(0L)
        val workerBefore = threadMxBean.getThreadCpuTime(computeThreadId).coerceAtLeast(0L)
        block()
        val callerAfter = threadMxBean.getThreadCpuTime(callerThreadId).coerceAtLeast(0L)
        val workerAfter = threadMxBean.getThreadCpuTime(computeThreadId).coerceAtLeast(0L)
        return ((callerAfter - callerBefore) / 1_000_000.0) to ((workerAfter - workerBefore) / 1_000_000.0)
    }

    // ---- Test Helpers ----

    /**
     * Builds a [SemanticRetrievalEngine] over [repository] whose decode/scoring runs on [compute].
     * The (fake, in-memory) repository read runs inline on the caller dispatcher so dispatch counts
     * on [compute] reflect only CPU-bound vector work.
     */
    private fun retrievalEngine(
        repository: BookmarkRepository,
        compute: CoroutineDispatcher
    ): SemanticRetrievalEngine = SemanticRetrievalEngine(
        repository = repository,
        ioDispatcher = callerDispatcher,
        computeDispatcher = compute
    )

    private class RecordingDispatcher(
        private val delegate: CoroutineDispatcher
    ) : CoroutineDispatcher() {
        val dispatchCount = AtomicInteger(0)
        val observedThreads = CopyOnWriteArrayList<String>()

        override fun dispatch(context: CoroutineContext, block: Runnable) {
            dispatchCount.incrementAndGet()
            delegate.dispatch(context, Runnable {
                observedThreads.add(Thread.currentThread().name)
                block.run()
            })
        }

        fun reset() {
            dispatchCount.set(0)
            observedThreads.clear()
        }
    }

    private data class SyntheticCorpus(
        val queryEmbedding: FloatArray,
        val bookmarks: List<Bookmark>,
        val decodedVectors: List<FloatArray>,
        val rawEmbeddings: List<Pair<String, ByteArray>>
    ) {
        companion object {
            fun generate(count: Int, dim: Int, seed: Int): SyntheticCorpus {
                val rng = Random(seed)
                val query = FloatArray(dim) { rng.nextFloat() * 2f - 1f }
                val bookmarks = ArrayList<Bookmark>(count)
                val vectors = ArrayList<FloatArray>(count)
                val raw = ArrayList<Pair<String, ByteArray>>(count)

                for (i in 0 until count) {
                    val id = "bm-$i"
                    // Bias the first 25 items toward the query so topK/topKScored always have rich hits above 0.30.
                    val vec = if (i < 25) {
                        val alpha = 0.95f - i * 0.02f
                        FloatArray(dim) { d -> alpha * query[d] + (1f - alpha) * (rng.nextFloat() * 2f - 1f) }
                    } else {
                        FloatArray(dim) { rng.nextFloat() * 2f - 1f }
                    }
                    bookmarks.add(
                        Bookmark(
                            id = id,
                            text = "Research note $i discussing transformer attention, scaling laws, and RAG retrieval.",
                            createdAt = 1_700_000_000_000L + i,
                            userId = "user-1",
                            title = "Paper $i",
                            summary = "Summary for paper $i covering neural architectures and vector indexing."
                        )
                    )
                    vectors.add(vec)
                    raw.add(id to vec.toByteArray())
                }
                return SyntheticCorpus(query, bookmarks, vectors, raw)
            }
        }
    }

    private class FakeEmbeddingProvider(
        private val queryVector: FloatArray?
    ) : EmbeddingProvider {
        override suspend fun embedDocument(bookmark: Bookmark): FloatArray? = null
        override suspend fun embedQuery(query: String): FloatArray? = queryVector
        override fun isOnDevice(): Boolean = true
    }

    private class FakeXAiApi : XAiApi {
        override suspend fun chatCompletions(authorization: String, request: XAiRequest): XAiResponse =
            XAiResponse(
                id = "resp-1",
                choices = listOf(
                    XAiChoice(
                        index = 0,
                        message = XAiMessage(role = "assistant", content = "Grounded summary from library.")
                    )
                )
            )

        override suspend fun visionCompletions(authorization: String, request: XAiVisionRequest): XAiResponse =
            throw UnsupportedOperationException()

        override suspend fun createEmbeddings(authorization: String, request: XAiEmbeddingRequest): XAiEmbeddingResponse =
            throw UnsupportedOperationException()

        override suspend fun generateImages(authorization: String, request: XAiImageRequest): XAiImageResponse =
            throw UnsupportedOperationException()

        override suspend fun getApiKeyInfo(authorization: String): XAiApiKeyInfo =
            throw UnsupportedOperationException()

        override suspend fun listEmbeddingModels(authorization: String): XAiEmbeddingModelsResponse =
            throw UnsupportedOperationException()
    }

    private class FakeBookmarkRepository(
        private val embeddings: List<Pair<String, ByteArray>>,
        private val onFetch: (suspend () -> Unit)? = null
    ) : BookmarkRepository {
        override suspend fun getBookmarksWithEmbeddings(userId: String): List<Pair<String, ByteArray>> {
            onFetch?.invoke()
            return embeddings
        }

        override fun getBookmarksFlow(userId: String): Flow<List<Bookmark>> = emptyFlow()
        override suspend fun getBookmarkById(id: String): Bookmark? = null
        override suspend fun searchBookmarks(userId: String, query: String): List<Bookmark> = emptyList()
        override suspend fun syncBookmarks(userId: String, fetchNextPage: Boolean): Result<Unit> = Result.success(Unit)
        override suspend fun clearAll(userId: String) = Unit
        override suspend fun updateAnalysisAndTags(id: String, summary: String?, category: String?, tags: List<String>, entities: String?) = Unit
        override suspend fun updateOcrContent(id: String, ocrText: String?, isOcrScheduled: Boolean) = Unit
        override suspend fun addBookmark(userId: String, text: String): Result<Bookmark> = throw UnsupportedOperationException()
        override suspend fun deleteBookmarks(ids: List<String>) = Unit
        override suspend fun restoreBookmarks(bookmarks: List<Bookmark>) = Unit
        override suspend fun updateCategoryForIds(ids: List<String>, category: String) = Unit
        override suspend fun updateCreatedAt(id: String, createdAt: Long) = Unit
        override suspend fun swapAddedAt(id1: String, ts1: Long, id2: String, ts2: Long) = Unit
        override suspend fun updateSourceInfo(id: String, sourceType: SourceType?, sourceId: String?, sourceTitle: String?, sourceAuthors: String?, sourceAbstract: String?, sourceExtra: String?, referenceCount: Int) = Unit
        override suspend fun mergeDuplicates(keeperId: String, duplicateIds: List<String>): Bookmark? = null
        override suspend fun deduplicateBySource(userId: String): Int = 0
        override suspend fun updateEmbedding(id: String, embedding: ByteArray) = Unit
        override suspend fun updateEmbeddings(updates: List<Pair<String, ByteArray>>) = Unit
        override suspend fun getUnembeddedAnalyzed(userId: String): List<Bookmark> = emptyList()
        override suspend fun getAllUnembedded(userId: String): List<Bookmark> = emptyList()
        override suspend fun clearAllEmbeddings() = Unit
        override suspend fun updateDeepSummary(id: String, deepSummary: String) = Unit
        override suspend fun setFavorite(id: String, isFavorite: Boolean) = Unit
        override suspend fun setSavedForLater(id: String, isSavedForLater: Boolean) = Unit
        override suspend fun updateNotes(id: String, notes: String?) = Unit
        override fun getSpacesFlow(userId: String): Flow<List<Space>> = emptyFlow()
        override suspend fun createSpace(userId: String, name: String, color: Long, icon: String, description: String, rules: SpaceRules, isPinned: Boolean): Space = throw UnsupportedOperationException()
        override suspend fun updateSpace(id: String, name: String, color: Long, icon: String, description: String, rules: SpaceRules, isPinned: Boolean) = Unit
        override suspend fun deleteSpace(id: String) = Unit
        override suspend fun setSpacePinned(id: String, pinned: Boolean) = Unit
        override suspend fun assignToSpace(ids: List<String>, spaceId: String?) = Unit
        override suspend fun fileByRules(bookmark: Bookmark): String? = null
        override suspend fun applySpaceRules(spaceId: String): Int = 0
        override suspend fun applyRulesToLibrary(userId: String): Int = 0
        override suspend fun ensureCategorySpace(userId: String, category: String): String? = null
        override suspend fun backfillCategorySpaces(userId: String) = Unit
        override suspend fun organizeByEmbedding(userId: String): OrganizeResult = OrganizeResult.EMPTY
    }

    private companion object {
        const val CALLER_THREAD_NAME = "caller-main-thread"
        const val COMPUTE_THREAD_NAME = "compute-worker-thread"

        /** Cold-cache query: corpus decode + top-K scoring (engine) + bookmark mapping (controller). */
        const val COLD_SEARCH_COMPUTE_DISPATCHES = 3
    }
}
