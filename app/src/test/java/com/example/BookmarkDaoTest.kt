package com.example

import android.content.Context
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.example.data.local.AppDatabase
import com.example.data.local.BookmarkDao
import com.example.data.local.BookmarkEntity
import com.example.data.local.BookmarkRecord
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * In-memory Room DAO test covering the query surface added for the checklist
 * (search / byCategory / categories / unenriched / observeAll) plus upsert + round-trip.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class BookmarkDaoTest {

    private lateinit var db: AppDatabase
    private lateinit var dao: BookmarkDao

    private val uid = "u1"

    @Before
    fun setup() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java)
            .allowMainThreadQueries()
            .build()
        dao = db.bookmarkDao()
    }

    @After
    fun teardown() = db.close()

    private fun entity(
        id: String,
        text: String = "text $id",
        category: String? = null,
        summary: String? = null,
        ocrText: String? = null,
        isAnalyzed: Boolean = false,
        createdAt: Long = id.hashCode().toLong()
    ) = BookmarkEntity(
        id = id, text = text, createdAt = createdAt, userId = uid,
        category = category, summary = summary, ocrText = ocrText, isAnalyzed = isAnalyzed
    )

    @Test
    fun `upsert and observe round-trip`() = runTest {
        dao.insertBookmarks(listOf(entity("1"), entity("2")))
        // Upsert (REPLACE) updates the existing row rather than duplicating.
        dao.insertBookmarks(listOf(entity("1", text = "updated")))
        val all = dao.getBookmarks(uid).first()
        assertEquals(2, all.size)
        assertEquals("updated", all.first { it.id == "1" }.text)
    }

    @Test
    fun `search matches text, ocr and summary`() = runTest {
        dao.insertBookmarks(
            listOf(
                entity("1", text = "Mamba selective state spaces"),
                entity("2", text = "unrelated", ocrText = "FlashAttention kernel"),
                entity("3", text = "unrelated", summary = "About PagedAttention serving")
            )
        )
        assertEquals(listOf("1"), dao.search(uid, "Mamba").first().map { it.id })
        assertEquals(listOf("2"), dao.search(uid, "FlashAttention").first().map { it.id })
        assertEquals(listOf("3"), dao.search(uid, "PagedAttention").first().map { it.id })
    }

    @Test
    fun `byCategory and categories`() = runTest {
        dao.insertBookmarks(
            listOf(
                entity("1", category = "training"),
                entity("2", category = "training"),
                entity("3", category = "inference-opt"),
                entity("4", category = null)
            )
        )
        assertEquals(2, dao.byCategory(uid, "training").first().size)
        assertEquals(listOf("inference-opt", "training"), dao.categories(uid).first())
    }

    @Test
    fun `unenriched returns only un-analyzed or un-summarized`() = runTest {
        dao.insertBookmarks(
            listOf(
                entity("1", isAnalyzed = true, summary = "done"),
                entity("2", isAnalyzed = false),
                entity("3", isAnalyzed = true, summary = null)
            )
        )
        val ids = dao.unenriched(uid).map { it.id }.toSet()
        assertEquals(setOf("2", "3"), ids)
        assertTrue("1" !in ids)
    }

    @Test
    fun `batched updateEmbeddings cuts getBookmarks emissions from 100 to 4 and persists all vectors`() = runBlocking {
        val total = 100
        val batchSize = 25
        val entities = (1..total).map { i -> entity(id = "b-$i", createdAt = i.toLong()) }
        dao.insertBookmarks(entities)

        // Helper that observes dao.getBookmarks(uid), awaits the initial snapshot, then runs each
        // write block and awaits the Room table invalidation emission caused by that commit.
        suspend fun measureEmissions(writeBlocks: List<suspend () -> Unit>): Int {
            val emissions = Channel<List<BookmarkRecord>>(Channel.UNLIMITED)
            val job = launch {
                dao.getBookmarks(uid).collect { emissions.send(it) }
            }
            // Consume initial snapshot before any embedding writes.
            val initial = withTimeout(5_000) { emissions.receive() }
            assertEquals(total, initial.size)

            var updateEmissions = 0
            for (block in writeBlocks) {
                block()
                withTimeout(5_000) { emissions.receive() }
                updateEmissions++
            }
            job.cancel()
            return updateEmissions
        }

        // 1. Single-row updates: 100 separate SQLite commits → 100 getBookmarks emissions.
        val singleRowVectors = (1..total).map { i ->
            "b-$i" to byteArrayOf(1, i.toByte(), (i * 2).toByte(), 0)
        }
        val singleEmissions = measureEmissions(
            singleRowVectors.map { (id, vec) -> suspend { dao.updateEmbedding(id, vec) } }
        )
        assertEquals(100, singleEmissions)
        // getBookmarks projects away the embedding column, so check persisted vectors directly.
        assertEquals(100, dao.getIdsAndEmbeddings(uid).size)

        // Reset embeddings before measuring batched writes.
        dao.clearAllEmbeddings()
        assertEquals(0, dao.getIdsAndEmbeddings(uid).size)

        // 2. Chunked batched updates (batchSize = 25): 4 SQLite transactions → 4 getBookmarks emissions.
        val batchedVectors = (1..total).map { i ->
            "b-$i" to byteArrayOf(2, i.toByte(), (i * 3).toByte(), 1)
        }
        val batchedEmissions = measureEmissions(
            batchedVectors.chunked(batchSize).map { chunk -> suspend { dao.updateEmbeddings(chunk) } }
        )
        println("BookmarkDaoTest: singleRowEmissions=$singleEmissions, batchedEmissions=$batchedEmissions (batchSize=$batchSize)")
        assertEquals(4, batchedEmissions)
        assertEquals(100, dao.getIdsAndEmbeddings(uid).size)

        // Verify every vector was persisted intact.
        val storedById = dao.getIdsAndEmbeddings(uid).associate { it.id to it.embedding }
        assertEquals(total, storedById.size)
        for ((id, expectedVec) in batchedVectors) {
            assertArrayEquals("Mismatch for $id", expectedVec, storedById[id])
        }
    }

    @Test
    fun `BookmarkRecord preserves every non-embedding column on round-trip`() = runTest {
        val embedding = ByteArray(768 * 4) { (it % 127).toByte() }
        val full = BookmarkEntity(
            id = "full-1",
            text = "Attention Is All You Need",
            createdAt = 1_700_000_000_123L,
            userId = uid,
            title = "Transformers Paper",
            url = "https://arxiv.org/abs/1706.03762",
            summary = "Introduces the Transformer architecture.",
            tags = "transformers,nlp,attention",
            category = "architecture",
            imageUrl = "https://example.com/img.png",
            ocrText = "Scaled Dot-Product Attention",
            isOcrScheduled = true,
            isAnalyzed = true,
            sourceType = "ARXIV",
            sourceId = "1706.03762",
            sourceTitle = "Attention Is All You Need",
            sourceAuthors = "Vaswani et al.",
            sourceAbstract = "The dominant sequence transduction models...",
            sourceExtra = """{"year":2017}""",
            referenceCount = 4,
            entities = """{"models":["Transformer"]}""",
            isDeepAnalyzed = true,
            deepSummary = "Deep technical breakdown",
            embedding = embedding,
            isFavorite = true,
            isSavedForLater = true,
            authorName = "Research Author",
            authorUsername = "research_author",
            imageAltText = "Architecture diagram",
            spaceId = "space_ml",
            notes = "Re-read section 3.2",
            updatedAt = 1_700_000_123_456L
        )
        dao.insertBookmarks(listOf(full))

        fun assertMatchesFull(record: BookmarkRecord) {
            assertEquals(full.id, record.id)
            assertEquals(full.text, record.text)
            assertEquals(full.createdAt, record.createdAt)
            assertEquals(full.userId, record.userId)
            assertEquals(full.title, record.title)
            assertEquals(full.url, record.url)
            assertEquals(full.summary, record.summary)
            assertEquals(full.tags, record.tags)
            assertEquals(full.category, record.category)
            assertEquals(full.imageUrl, record.imageUrl)
            assertEquals(full.ocrText, record.ocrText)
            assertEquals(full.isOcrScheduled, record.isOcrScheduled)
            assertEquals(full.isAnalyzed, record.isAnalyzed)
            assertEquals(full.sourceType, record.sourceType)
            assertEquals(full.sourceId, record.sourceId)
            assertEquals(full.sourceTitle, record.sourceTitle)
            assertEquals(full.sourceAuthors, record.sourceAuthors)
            assertEquals(full.sourceAbstract, record.sourceAbstract)
            assertEquals(full.sourceExtra, record.sourceExtra)
            assertEquals(full.referenceCount, record.referenceCount)
            assertEquals(full.entities, record.entities)
            assertEquals(full.isDeepAnalyzed, record.isDeepAnalyzed)
            assertEquals(full.deepSummary, record.deepSummary)
            assertEquals(full.isFavorite, record.isFavorite)
            assertEquals(full.isSavedForLater, record.isSavedForLater)
            assertEquals(full.authorName, record.authorName)
            assertEquals(full.authorUsername, record.authorUsername)
            assertEquals(full.imageAltText, record.imageAltText)
            assertEquals(full.spaceId, record.spaceId)
            assertEquals(full.notes, record.notes)
            assertEquals(full.updatedAt, record.updatedAt)
        }

        assertMatchesFull(dao.getBookmarkById("full-1")!!)
        assertMatchesFull(dao.getBookmarks(uid).first().single())
        assertMatchesFull(dao.observeAll().first().single())
        assertMatchesFull(dao.search(uid, "Transformer").first().single())
        assertMatchesFull(dao.byCategory(uid, "architecture").first().single())
        assertMatchesFull(dao.getBookmarkBySourceId("1706.03762", uid)!!)
        assertMatchesFull(dao.getBookmarksWithSourceId(uid).single())
        assertMatchesFull(dao.getBookmarksByUserDirect(uid).single())
        assertMatchesFull(dao.getAllBookmarksDirect().single())
        assertMatchesFull(dao.getBookmarkRecordsByIds(listOf("full-1")).single())

        // Also verify unembedded, allUnembedded, unenriched, and unfiled projections on an unfiled unembedded row.
        val unfiledUnembedded = full.copy(
            id = "full-2",
            sourceId = "1706.03763",
            embedding = null,
            spaceId = null,
            summary = null,
            isAnalyzed = true
        )
        dao.insertBookmarks(listOf(unfiledUnembedded))
        assertEquals("full-2", dao.getUnembedded(uid).single().id)
        assertEquals("full-2", dao.getAllUnembedded(uid).single().id)
        assertEquals("full-2", dao.unenriched(uid).single().id)
        assertEquals("full-2", dao.getUnfiledBookmarks(uid).single().id)

        // Full entity read still returns the stored embedding intact.
        val storedEntity = dao.getBookmarksByIds(listOf("full-1")).single()
        assertTrue(embedding.contentEquals(storedEntity.embedding))
    }

    @Test
    fun `getBookmarkUrls filters null or empty URLs and enforces SQL limit`() = runTest {
        val rows = buildList {
            add(BookmarkEntity(id = "null-url", text = "no url", createdAt = 1L, userId = uid, url = null))
            add(BookmarkEntity(id = "empty-url", text = "empty url", createdAt = 2L, userId = uid, url = ""))
            for (i in 1..80) {
                val user = if (i % 2 == 0) uid else "u2"
                add(
                    BookmarkEntity(
                        id = "with-url-$i",
                        text = "item $i",
                        createdAt = 100L + i,
                        userId = user,
                        url = "https://example.com/$i"
                    )
                )
            }
        }
        dao.insertBookmarks(rows)

        val limited = dao.getBookmarkUrls(50)
        assertEquals(50, limited.size)
        assertTrue(limited.all { it.id.startsWith("with-url-") && it.url.startsWith("https://example.com/") })
    }
}
