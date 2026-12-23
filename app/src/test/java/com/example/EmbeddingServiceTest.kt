package com.example

import com.example.data.XaiKeyStore
import com.example.data.embedding.EmbeddingService
import com.example.data.embedding.EmbeddingText
import com.example.data.remote.XAiApi
import com.example.data.remote.XAiApiKeyInfo
import com.example.data.remote.XAiEmbeddingData
import com.example.data.remote.XAiEmbeddingModelsResponse
import com.example.data.remote.XAiEmbeddingRequest
import com.example.data.remote.XAiEmbeddingResponse
import com.example.data.remote.XAiImageRequest
import com.example.data.remote.XAiImageResponse
import com.example.data.remote.XAiModelEntry
import com.example.data.remote.XAiRequest
import com.example.data.remote.XAiResponse
import com.example.data.remote.XAiVisionRequest
import com.example.domain.model.Bookmark
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import retrofit2.HttpException
import retrofit2.Response
import java.util.concurrent.atomic.AtomicInteger
import kotlin.system.measureTimeMillis

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class EmbeddingServiceTest {

    @Before
    fun setup() {
        XaiKeyStore.setRuntimeKey("test-xai-key")
    }

    @After
    fun teardown() {
        XaiKeyStore.setRuntimeKey(null)
    }

    private fun fourChunkBookmark(): Bookmark {
        val bookmark = Bookmark(
            id = "b-4chunks",
            sourceTitle = "Chunked Paper Title",
            summary = "Concise summary header for chunk 0.",
            text = "A".repeat(800) + "B".repeat(800) + "C".repeat(800),
            createdAt = 1L,
            userId = "u1"
        )
        assertEquals(
            4,
            EmbeddingText.chunksForDocument(bookmark, EmbeddingText.CLOUD_CHUNK_CHARS).size
        )
        return bookmark
    }

    private class FakeEmbeddingXAiApi(
        private val perRequestDelayMs: Long = 150L,
        private val modelDiscoveryDelayMs: Long = 30L,
        private val vectorForInput: (String) -> List<Float>?,
        private val failPredicate: (String) -> Throwable? = { null }
    ) : XAiApi {
        val listModelCalls = AtomicInteger(0)
        val embedCalls = AtomicInteger(0)
        private val inFlight = AtomicInteger(0)
        val peakConcurrency = AtomicInteger(0)

        override suspend fun listEmbeddingModels(authorization: String): XAiEmbeddingModelsResponse {
            listModelCalls.incrementAndGet()
            if (modelDiscoveryDelayMs > 0) delay(modelDiscoveryDelayMs)
            return XAiEmbeddingModelsResponse(models = listOf(XAiModelEntry(id = "xai-embed-test")))
        }

        override suspend fun createEmbeddings(
            authorization: String,
            request: XAiEmbeddingRequest
        ): XAiEmbeddingResponse {
            embedCalls.incrementAndGet()
            val current = inFlight.incrementAndGet()
            peakConcurrency.accumulateAndGet(current, ::maxOf)
            try {
                if (perRequestDelayMs > 0) delay(perRequestDelayMs)
                failPredicate(request.input)?.let { throw it }
                val vec = vectorForInput(request.input)
                return XAiEmbeddingResponse(
                    data = vec?.let { listOf(XAiEmbeddingData(embedding = it)) }
                )
            } finally {
                inFlight.decrementAndGet()
            }
        }

        override suspend fun chatCompletions(authorization: String, request: XAiRequest): XAiResponse =
            throw UnsupportedOperationException()

        override suspend fun visionCompletions(authorization: String, request: XAiVisionRequest): XAiResponse =
            throw UnsupportedOperationException()

        override suspend fun generateImages(authorization: String, request: XAiImageRequest): XAiImageResponse =
            throw UnsupportedOperationException()

        override suspend fun getApiKeyInfo(authorization: String): XAiApiKeyInfo =
            throw UnsupportedOperationException()
    }

    @Test
    fun `embedDocument parallelizes 4 cloud chunks, discovers model once, and matches meanPool`() = runBlocking {
        val bookmark = fourChunkBookmark()
        val chunks = EmbeddingText.chunksForDocument(bookmark, EmbeddingText.CLOUD_CHUNK_CHARS)
        val chunkVectors = mapOf(
            chunks[0] to listOf(1f, 2f, 3f, 4f),
            chunks[1] to listOf(5f, 6f, 7f, 8f),
            chunks[2] to listOf(9f, 10f, 11f, 12f),
            chunks[3] to listOf(13f, 14f, 15f, 16f)
        )
        val expected = EmbeddingText.meanPool(chunks.map { chunkVectors.getValue(it).toFloatArray() })!!

        val perChunkDelayMs = 150L
        val fakeApi = FakeEmbeddingXAiApi(
            perRequestDelayMs = perChunkDelayMs,
            modelDiscoveryDelayMs = 40L,
            vectorForInput = { chunkVectors.getValue(it) }
        )
        val service = EmbeddingService(fakeApi)

        var result: FloatArray? = null
        val elapsedMs = measureTimeMillis {
            result = service.embedDocument(bookmark)
        }
        println("EmbeddingServiceTest: 4-chunk embedDocument elapsed=${elapsedMs}ms, peakConcurrency=${fakeApi.peakConcurrency.get()}, listModelCalls=${fakeApi.listModelCalls.get()}")

        assertNotNull(result)
        assertArrayEquals(expected, result!!, 1e-6f)
        assertEquals("listEmbeddingModels should run once across concurrent chunks", 1, fakeApi.listModelCalls.get())
        assertEquals(4, fakeApi.embedCalls.get())
        assertTrue("Expected concurrent chunk execution (peak=${fakeApi.peakConcurrency.get()})", fakeApi.peakConcurrency.get() >= 2)
        // Sequential execution takes >= 4 * 150ms = 600ms (+ 40ms discovery = 640ms).
        // Parallel execution runs all 4 chunks concurrently (~190ms).
        assertTrue(
            "Expected parallel wall-clock latency < ${perChunkDelayMs * 3}ms, was ${elapsedMs}ms",
            elapsedMs < perChunkDelayMs * 3
        )
    }

    @Test
    fun `embedDocument pools remaining vectors when one chunk fails`() = runBlocking {
        val bookmark = fourChunkBookmark()
        val chunks = EmbeddingText.chunksForDocument(bookmark, EmbeddingText.CLOUD_CHUNK_CHARS)
        val chunkVectors = mapOf(
            chunks[0] to listOf(2f, 4f),
            chunks[1] to listOf(6f, 8f),
            chunks[2] to listOf(10f, 12f),
            chunks[3] to listOf(14f, 16f)
        )
        val httpError = HttpException(
            Response.error<Any>(500, "internal error".toResponseBody("text/plain".toMediaType()))
        )
        val fakeApi = FakeEmbeddingXAiApi(
            perRequestDelayMs = 20L,
            modelDiscoveryDelayMs = 0L,
            vectorForInput = { chunkVectors.getValue(it) },
            failPredicate = { input -> if (input == chunks[1]) httpError else null }
        )
        val service = EmbeddingService(fakeApi)

        val result = service.embedDocument(bookmark)
        val expected = EmbeddingText.meanPool(
            listOf(chunks[0], chunks[2], chunks[3]).map { chunkVectors.getValue(it).toFloatArray() }
        )!!

        assertNotNull(result)
        assertArrayEquals(expected, result!!, 1e-6f)
        assertEquals(1, fakeApi.listModelCalls.get())
    }

    @Test
    fun `embedDocument returns null and records lastError when all chunks fail`() = runBlocking {
        val bookmark = fourChunkBookmark()
        val httpError = HttpException(
            Response.error<Any>(404, "not found".toResponseBody("text/plain".toMediaType()))
        )
        val fakeApi = FakeEmbeddingXAiApi(
            perRequestDelayMs = 10L,
            modelDiscoveryDelayMs = 0L,
            vectorForInput = { null },
            failPredicate = { httpError }
        )
        val service = EmbeddingService(fakeApi)

        val result = service.embedDocument(bookmark)
        assertNull(result)
        assertNotNull(service.lastError)
        assertTrue(service.lastError!!.contains("404"))
    }
}
