package com.example

import android.content.Context
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.example.data.local.AppDatabase
import com.example.data.local.BookmarkEntity
import com.example.data.remote.TokenStore
import com.example.data.remote.XAuthApi
import com.example.data.remote.XBookmarksApi
import com.example.data.repo.BookmarkRepositoryImpl
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import retrofit2.Retrofit
import retrofit2.converter.moshi.MoshiConverterFactory
import com.squareup.moshi.Moshi
import com.squareup.moshi.kotlin.reflect.KotlinJsonAdapterFactory

/**
 * Robustness tests for the repository layer: LIKE-metacharacter search, bulk IN-query chunking,
 * and the malformed-timestamp sentinel (a bad created_at used to store epoch 0 → "1970").
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class RepositoryHardeningTest {

    private lateinit var server: MockWebServer
    private lateinit var db: AppDatabase
    private lateinit var repo: BookmarkRepositoryImpl

    private val uid = "u1"

    @Before
    fun setup() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        server = MockWebServer().also { it.start() }

        val moshi = Moshi.Builder().addLast(KotlinJsonAdapterFactory()).build()
        val retrofit = Retrofit.Builder()
            .baseUrl(server.url("/"))
            .addConverterFactory(MoshiConverterFactory.create(moshi))
            .build()

        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java)
            .allowMainThreadQueries().build()

        val tokenStore = TokenStore(context)
        runBlocking { tokenStore.saveTokens(accessToken = "acc", refreshToken = "ref", userId = uid) }

        repo = BookmarkRepositoryImpl(
            retrofit.create(XBookmarksApi::class.java),
            db.bookmarkDao(), db.spaceDao(), tokenStore,
            OfflineCloudMirror(), retrofit.create(XAuthApi::class.java)
        )
    }

    @After
    fun teardown() {
        server.shutdown()
        db.close()
    }

    private suspend fun insert(id: String, text: String, createdAt: Long = 1_700_000_000_000L) {
        db.bookmarkDao().insertBookmarks(listOf(BookmarkEntity(id = id, text = text, createdAt = createdAt, userId = uid)))
    }

    // ── LIKE wildcard injection ──────────────────────────────────────────────

    @Test
    fun `percent in query is literal not wildcard`() = runBlocking {
        insert("b1", "100% done")
        insert("b2", "100x done")
        val hits = repo.searchBookmarks(uid, "100%").map { it.id }
        assertEquals(listOf("b1"), hits)
    }

    @Test
    fun `underscore in query is literal not wildcard`() = runBlocking {
        insert("b1", "snake_case_name")
        insert("b1x", "snakeXcaseXname")
        val hits = repo.searchBookmarks(uid, "_case_").map { it.id }
        assertEquals(listOf("b1"), hits)
    }

    @Test
    fun `backslash in query does not crash`() = runBlocking {
        insert("b1", "path C:\\Users\\test")
        val hits = repo.searchBookmarks(uid, "\\Users").map { it.id }
        assertEquals(listOf("b1"), hits)
    }

    // ── Bulk IN-query chunking (stress: 1500 ids > legacy 999 SQLite variable cap) ──

    @Test
    fun `bulk delete of 1500 ids removes all rows`() = runBlocking {
        val entities = (0 until 1500).map {
            BookmarkEntity(id = "bulk$it", text = "t$it", createdAt = 1_700_000_000_000L, userId = uid)
        }
        db.bookmarkDao().insertBookmarks(entities)

        repo.deleteBookmarks(entities.map { it.id })

        assertEquals(0, db.bookmarkDao().getBookmarksByUserDirect(uid).size)
    }

    @Test
    fun `bulk space assignment of 1500 ids files every row`() = runBlocking {
        val entities = (0 until 1500).map {
            BookmarkEntity(id = "sp$it", text = "t$it", createdAt = 1_700_000_000_000L, userId = uid)
        }
        db.bookmarkDao().insertBookmarks(entities)

        repo.assignToSpace(entities.map { it.id }, "space_x")

        val unfiled = entities.count { db.bookmarkDao().getBookmarkById(it.id)?.spaceId != "space_x" }
        assertEquals(0, unfiled)
    }

    // ── Malformed created_at must not become 1970 ────────────────────────────

    @Test
    fun `malformed created_at falls back to now not epoch zero`() = runBlocking {
        server.enqueue(
            MockResponse().setBody(
                """{"data":[{"id":"badts","text":"hello","created_at":"not-a-real-date"}],"meta":{}}"""
            )
        )
        val before = System.currentTimeMillis() - 60_000L
        assertTrue(repo.syncBookmarks(uid, fetchNextPage = false).isSuccess)
        val stored = db.bookmarkDao().getBookmarkById("badts")!!
        assertTrue("expected ~now, got ${stored.createdAt}", stored.createdAt >= before)
    }

    // ── BookmarkEntity -> Bookmark round-trip field fidelity ─────────────────

    @Test
    fun `BookmarkEntity toDomain preserves all fields and null handling`() = runBlocking {
        val entity = BookmarkEntity(
            id = "fidelity-1",
            text = "FlashAttention-2 IO-aware attention",
            createdAt = 1_700_123_456_000L,
            userId = uid,
            title = "FlashAttention-2",
            url = "https://arxiv.org/abs/2307.08691",
            summary = "Faster attention with better work partitioning.",
            tags = "cuda,attention,llm",
            category = "inference-opt",
            imageUrl = "https://example.com/fa2.png",
            ocrText = "SRAM tiling diagram",
            isOcrScheduled = true,
            isAnalyzed = true,
            sourceType = "ARXIV",
            sourceId = "2307.08691",
            sourceTitle = "FlashAttention-2: Faster Attention with Better Parallelism",
            sourceAuthors = "Tri Dao",
            sourceAbstract = "Scaling Transformers to longer sequence lengths...",
            sourceExtra = """{"pages":17}""",
            referenceCount = 3,
            entities = """{"methods":["FlashAttention-2"]}""",
            isDeepAnalyzed = true,
            deepSummary = "Detailed kernel-level improvements.",
            isFavorite = true,
            isSavedForLater = true,
            authorName = "Tri Dao",
            authorUsername = "tridao",
            imageAltText = "Kernel throughput chart",
            spaceId = "   ", // blank spaceId must normalize to null in domain model
            notes = "Check block sizes"
        )
        db.bookmarkDao().insertBookmarks(listOf(entity))

        val byId = repo.getBookmarkById("fidelity-1")!!
        val fromFlow = repo.getBookmarksFlow(uid).first().single()
        val fromSearch = repo.searchBookmarks(uid, "FlashAttention").single()

        for (domain in listOf(byId, fromFlow, fromSearch)) {
            assertEquals(entity.id, domain.id)
            assertEquals(entity.text, domain.text)
            assertEquals(entity.createdAt, domain.createdAt)
            assertEquals(entity.userId, domain.userId)
            assertEquals(entity.title, domain.title)
            assertEquals(entity.url, domain.url)
            assertEquals(entity.summary, domain.summary)
            assertEquals(listOf("cuda", "attention", "llm"), domain.tags)
            assertEquals(entity.category, domain.category)
            assertEquals(entity.imageUrl, domain.imageUrl)
            assertEquals(entity.ocrText, domain.ocrText)
            assertEquals(entity.isOcrScheduled, domain.isOcrScheduled)
            assertEquals(entity.isAnalyzed, domain.isAnalyzed)
            assertEquals(com.example.domain.model.SourceType.ARXIV, domain.sourceType)
            assertEquals(entity.sourceId, domain.sourceId)
            assertEquals(entity.sourceTitle, domain.sourceTitle)
            assertEquals(entity.sourceAuthors, domain.sourceAuthors)
            assertEquals(entity.sourceAbstract, domain.sourceAbstract)
            assertEquals(entity.sourceExtra, domain.sourceExtra)
            assertEquals(entity.referenceCount, domain.referenceCount)
            assertEquals(entity.entities, domain.entities)
            assertEquals(entity.isDeepAnalyzed, domain.isDeepAnalyzed)
            assertEquals(entity.deepSummary, domain.deepSummary)
            assertEquals(entity.isFavorite, domain.isFavorite)
            assertEquals(entity.isSavedForLater, domain.isSavedForLater)
            assertEquals(entity.authorName, domain.authorName)
            assertEquals(entity.authorUsername, domain.authorUsername)
            assertEquals(entity.imageAltText, domain.imageAltText)
            assertNull("blank spaceId should map to null", domain.spaceId)
            assertEquals(entity.notes, domain.notes)
        }
    }

    // ── Regression: sync merges must preserve existing embeddings ────────────

    @Test
    fun `syncBookmarks X pull merge preserves existing embedding on updated row`() = runBlocking {
        val originalEmbedding = ByteArray(768 * 4) { ((it * 31) % 127).toByte() }
        db.bookmarkDao().insertBookmarks(
            listOf(
                BookmarkEntity(
                    id = "emb-x-1",
                    text = "original tweet body",
                    createdAt = 1_700_000_000_000L,
                    userId = uid,
                    summary = "local summary",
                    isFavorite = true
                )
            )
        )
        db.bookmarkDao().updateEmbedding("emb-x-1", originalEmbedding)

        server.enqueue(
            MockResponse().setBody(
                """{"data":[{"id":"emb-x-1","text":"original tweet body","created_at":"2024-02-01T00:00:00.000Z"}],"meta":{}}"""
            )
        )

        assertTrue(repo.syncBookmarks(uid, fetchNextPage = false).isSuccess)

        val stored = db.bookmarkDao().getBookmarksByIds(listOf("emb-x-1")).single()
        assertEquals("original tweet body", stored.text)
        assertTrue("the row really was rewritten by the pull", stored.createdAt != 1_700_000_000_000L)
        assertEquals("local summary", stored.summary)
        val storedEmbedding = db.bookmarkDao().getIdsAndEmbeddings(uid).single { it.id == "emb-x-1" }.embedding
        assertTrue("existing embedding must survive X pull REPLACE upsert", originalEmbedding.contentEquals(storedEmbedding))
    }

    @Test
    fun `syncBookmarks X pull merge drops the analysis and embedding of a replaced body but keeps curation`() = runBlocking {
        val originalEmbedding = ByteArray(768 * 4) { ((it * 31) % 127).toByte() }
        db.bookmarkDao().insertBookmarks(
            listOf(
                BookmarkEntity(
                    id = "emb-x-1",
                    text = "original tweet body",
                    createdAt = 1_700_000_000_000L,
                    userId = uid,
                    summary = "local summary",
                    isFavorite = true
                )
            )
        )
        db.bookmarkDao().updateEmbedding("emb-x-1", originalEmbedding)

        server.enqueue(
            MockResponse().setBody(
                """{"data":[{"id":"emb-x-1","text":"updated tweet body from X","created_at":"2024-02-01T00:00:00.000Z"}],"meta":{}}"""
            )
        )

        assertTrue(repo.syncBookmarks(uid, fetchNextPage = false).isSuccess)

        val stored = db.bookmarkDao().getBookmarksByIds(listOf("emb-x-1")).single()
        assertEquals("updated tweet body from X", stored.text)
        assertEquals(null, stored.summary)
        assertTrue(stored.isFavorite)
        assertTrue(
            "a vector of the old body must not describe the new one",
            db.bookmarkDao().getIdsAndEmbeddings(uid).none { it.id == "emb-x-1" }
        )
    }

    @Test
    fun `cloud pull merge preserves existing embedding across REPLACE upsert`() = runBlocking {
        val originalEmbedding = ByteArray(768 * 4) { ((it * 17) % 127).toByte() }
        db.bookmarkDao().insertBookmarks(
            listOf(
                BookmarkEntity(
                    id = "emb-cloud-1",
                    text = "local body",
                    createdAt = 1_700_000_000_000L,
                    userId = uid,
                    updatedAt = 1_000L
                )
            )
        )
        db.bookmarkDao().updateEmbedding("emb-cloud-1", originalEmbedding)

        val existingMap = db.bookmarkDao().getBookmarksByIds(listOf("emb-cloud-1")).associateBy { it.id }
        val cloudFresh = listOf(
            BookmarkEntity(
                id = "emb-cloud-1",
                text = "newer cloud body",
                createdAt = 1_700_000_000_000L,
                userId = uid,
                summary = "cloud summary"
            )
        )
        val merged = BookmarkRepositoryImpl.mergeCloudPull(
            existingById = existingMap,
            fresh = cloudFresh,
            cloudUpdatedAtById = mapOf("emb-cloud-1" to 9_999L)
        )
        db.bookmarkDao().insertBookmarks(merged)

        val stored = db.bookmarkDao().getBookmarksByIds(listOf("emb-cloud-1")).single()
        assertEquals("newer cloud body", stored.text)
        assertEquals("cloud summary", stored.summary)
        val storedEmbedding = db.bookmarkDao().getIdsAndEmbeddings(uid).single { it.id == "emb-cloud-1" }.embedding
        assertTrue("existing embedding must survive cloud pull REPLACE upsert", originalEmbedding.contentEquals(storedEmbedding))
    }
}
