package com.example

import android.content.Context
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.example.data.local.AppDatabase
import com.example.data.local.BookmarkDao
import com.example.data.local.BookmarkEntity
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeoutOrNull
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * Verifies the separated `bookmark_embeddings` table semantics:
 * 1. `insertBookmarks` (`OnConflictStrategy.REPLACE`) preserves existing embeddings.
 * 2. `deleteBookmarks` and `clearBookmarks` remove matching rows in `bookmark_embeddings` cleanly.
 * 3. Writing embeddings via `updateEmbeddings` / `updateEmbedding` / `clearAllEmbeddings` emits
 *    zero new values on an active `getBookmarks` Flow.
 * 4. Embedding query methods (`getIdsAndEmbeddings`, `getSpaceEmbeddings`, `getUnembedded`,
 *    `getAllUnembedded`, `updateEmbeddings`, `clearAllEmbeddings`) and `getSweepableBookmarks`
 *    behave as specified.
 */
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, sdk = [34])
class BookmarkEmbeddingTableTest {

    private lateinit var db: AppDatabase
    private lateinit var dao: BookmarkDao

    @Before
    fun setup() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java)
            .allowMainThreadQueries()
            .build()
        dao = db.bookmarkDao()
    }

    @After
    fun teardown() {
        db.close()
    }

    private fun bookmark(
        id: String,
        userId: String = "u1",
        text: String = "text $id",
        url: String? = "https://example.com/$id",
        isAnalyzed: Boolean = true,
        spaceId: String? = null,
        createdAt: Long = 1_700_000_000_000L
    ) = BookmarkEntity(
        id = id,
        text = text,
        createdAt = createdAt,
        userId = userId,
        url = url,
        isAnalyzed = isAnalyzed,
        spaceId = spaceId
    )

    private fun vectorBytes(seed: Int, dims: Int = 768): ByteArray {
        val buf = ByteBuffer.allocate(dims * 4).order(ByteOrder.LITTLE_ENDIAN)
        for (i in 0 until dims) buf.putFloat((seed + i) * 0.01f)
        return buf.array()
    }

    @Test
    fun `insertBookmarks with REPLACE preserves existing bookmark_embeddings`() = runBlocking {
        val vec1 = vectorBytes(1)
        val vec2 = vectorBytes(2)
        dao.insertBookmarks(listOf(bookmark("b1", text = "original 1"), bookmark("b2", text = "original 2")))
        dao.updateEmbeddings(listOf("b1" to vec1, "b2" to vec2))

        // OnConflictStrategy.REPLACE executes DELETE + INSERT on `bookmarks`; embeddings must survive.
        dao.insertBookmarks(listOf(bookmark("b1", text = "synced replacement 1")))

        assertEquals("synced replacement 1", dao.getBookmarkById("b1")?.text)
        val rows = dao.getIdsAndEmbeddings("u1").associate { it.id to it.embedding }
        assertEquals(2, rows.size)
        assertArrayEquals(vec1, rows["b1"])
        assertArrayEquals(vec2, rows["b2"])
    }

    @Test
    fun `deleteBookmarks and clearBookmarks remove matching bookmark_embeddings cleanly`() = runBlocking {
        val vec1 = vectorBytes(1)
        val vec2 = vectorBytes(2)
        val vec3 = vectorBytes(3)
        dao.insertBookmarks(
            listOf(
                bookmark("b1", userId = "u1"),
                bookmark("b2", userId = "u1"),
                bookmark("b3", userId = "u2")
            )
        )
        dao.updateEmbeddings(listOf("b1" to vec1, "b2" to vec2, "b3" to vec3))

        // Delete a single bookmark: only b1's embedding is removed.
        dao.deleteBookmarks(listOf("b1"))
        val afterDeleteU1 = dao.getIdsAndEmbeddings("u1")
        assertEquals(listOf("b2"), afterDeleteU1.map { it.id })
        assertEquals(listOf("b3"), dao.getIdsAndEmbeddings("u2").map { it.id })

        // Clear all bookmarks for u1: u1's embeddings are removed, u2's remain intact.
        dao.clearBookmarks("u1")
        assertTrue(dao.getBookmarksByUserDirect("u1").isEmpty())
        assertTrue(dao.getIdsAndEmbeddings("u1").isEmpty())
        assertEquals(listOf("b3"), dao.getBookmarksByUserDirect("u2").map { it.id })
        val u2Embeddings = dao.getIdsAndEmbeddings("u2")
        assertEquals(1, u2Embeddings.size)
        assertArrayEquals(vec3, u2Embeddings.single().embedding)
    }

    @Test
    fun `updateEmbeddings emits zero new values on active getBookmarks Flow`() = runBlocking {
        dao.insertBookmarks(
            listOf(
                bookmark("b1", createdAt = 100L),
                bookmark("b2", createdAt = 200L),
                bookmark("b3", createdAt = 300L)
            )
        )

        val emissions = Channel<List<BookmarkEntity>>(Channel.UNLIMITED)
        val collector = launch(Dispatchers.IO) {
            dao.getBookmarks("u1").collect { emissions.trySend(it) }
        }
        try {
            // Wait for initial emission.
            val initial = withTimeoutOrNull(2_000L) { emissions.receive() }
            assertEquals(3, initial?.size)

            // Write embeddings in batch, single update, and clear — none should invalidate `bookmarks`.
            dao.updateEmbeddings(
                listOf(
                    "b1" to vectorBytes(1),
                    "b2" to vectorBytes(2),
                    "b3" to vectorBytes(3)
                )
            )
            dao.updateEmbedding("b1", vectorBytes(10))
            dao.clearAllEmbeddings()

            val unexpected = withTimeoutOrNull(300L) { emissions.receive() }
            assertNull(
                "Writing to bookmark_embeddings must emit zero values on getBookmarks Flow",
                unexpected
            )

            // Sanity check: mutating `bookmarks` still triggers the active Flow.
            dao.updateFavorite("b1", true)
            val afterBookmarkWrite = withTimeoutOrNull(2_000L) { emissions.receive() }
            assertEquals(true, afterBookmarkWrite?.first { it.id == "b1" }?.isFavorite)
        } finally {
            collector.cancel()
        }
    }

    @Test
    fun `embedding DAO queries read and write bookmark_embeddings accurately`() = runBlocking {
        dao.insertBookmarks(
            listOf(
                bookmark("b1", isAnalyzed = true, spaceId = "sp1", createdAt = 100L),
                bookmark("b2", isAnalyzed = true, spaceId = null, createdAt = 200L),
                bookmark("b3", isAnalyzed = false, spaceId = null, createdAt = 300L)
            )
        )

        // Initially all 3 are unembedded; only b1 & b2 are analyzed.
        assertEquals(setOf("b1", "b2"), dao.getUnembedded("u1").map { it.id }.toSet())
        assertEquals(listOf("b3", "b2", "b1"), dao.getAllUnembedded("u1").map { it.id })

        val vec1 = vectorBytes(1)
        val vec2 = vectorBytes(2)
        dao.updateEmbeddings(listOf("b1" to vec1, "b2" to vec2))

        val spaceRows = dao.getSpaceEmbeddings("u1").associateBy { it.id }
        assertEquals(2, spaceRows.size)
        assertEquals("sp1", spaceRows["b1"]?.spaceId)
        assertArrayEquals(vec1, spaceRows["b1"]?.embedding)
        assertNull(spaceRows["b2"]?.spaceId)
        assertArrayEquals(vec2, spaceRows["b2"]?.embedding)

        // Only b3 remains unembedded, and it's not analyzed so getUnembedded is empty.
        assertTrue(dao.getUnembedded("u1").isEmpty())
        assertEquals(listOf("b3"), dao.getAllUnembedded("u1").map { it.id })

        // Passing null to updateEmbedding removes the row from bookmark_embeddings.
        dao.updateEmbedding("b2", null)
        assertEquals(listOf("b1"), dao.getIdsAndEmbeddings("u1").map { it.id })
        assertEquals(listOf("b2"), dao.getUnembedded("u1").map { it.id })

        // clearAllEmbeddings drops everything.
        dao.clearAllEmbeddings()
        assertTrue(dao.getIdsAndEmbeddings("u1").isEmpty())
        assertEquals(3, dao.getAllUnembedded("u1").size)
    }

    @Test
    fun `getSweepableBookmarks returns at most limit non-blank URLs of one user in id order`() = runBlocking {
        val rows = buildList {
            for (i in 1..120) {
                add(bookmark("valid_$i", userId = if (i % 2 == 0) "u1" else "u2", url = "https://example.com/$i"))
            }
            for (i in 1..5) add(bookmark("null_$i", url = null))
            add(bookmark("empty_1", url = ""))
            add(bookmark("spaces_1", url = "   "))
            add(bookmark("tabs_1", url = "\t\n "))
        }
        dao.insertBookmarks(rows)

        val first = dao.getSweepableBookmarks("u1", limit = 50)
        assertEquals(50, first.size)
        assertTrue(first.all { it.id.startsWith("valid_") && it.url.isNotBlank() })

        val rest = dao.getSweepableBookmarks("u1", afterId = first.last().id, limit = 50)
        val expected = (2..120 step 2).map { "valid_$it" }.sorted()
        assertEquals(expected, (first + rest).map { it.id })
        assertEquals(expected, dao.getSweepableBookmarks("u1").map { it.id })
    }

    @Test
    fun `deleteIfStillSweepable drops the embedding with the row and only then`() = runBlocking {
        dao.insertBookmarks(listOf(bookmark("dead", url = "https://example.com/dead"), bookmark("live", url = "https://example.com/live")))
        dao.updateEmbeddings(listOf("dead" to byteArrayOf(1, 2, 3, 4), "live" to byteArrayOf(5, 6, 7, 8)))

        assertEquals(0, dao.deleteIfStillSweepable("live", "https://example.com/changed", "u1"))
        assertEquals(1, dao.deleteIfStillSweepable("dead", "https://example.com/dead", "u1"))

        assertEquals(listOf("live"), dao.getIdsAndEmbeddings("u1").map { it.id })
    }
}
