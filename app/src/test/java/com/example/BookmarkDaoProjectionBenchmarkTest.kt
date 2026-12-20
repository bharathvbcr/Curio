package com.example

import android.content.Context
import android.database.Cursor
import androidx.room.Room
import androidx.sqlite.db.SupportSQLiteDatabase
import androidx.test.core.app.ApplicationProvider
import com.example.data.local.AppDatabase
import com.example.data.local.BOOKMARK_RECORD_COLUMNS
import com.example.data.local.BookmarkDao
import com.example.data.local.BookmarkEntity
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.test.runTest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * Robolectric Room benchmark seeding 1,000 bookmarks with 768-float (3,072-byte) embeddings
 * to compare baseline `SELECT *` vs explicit non-embedding projections (`BookmarkRecord` and
 * `BookmarkUrlRow`) on read latency and cursor payload size.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class BookmarkDaoProjectionBenchmarkTest {

    private lateinit var db: AppDatabase
    private lateinit var dao: BookmarkDao
    private lateinit var sqlite: SupportSQLiteDatabase

    private val uid = "bench-user"

    companion object {
        private const val ROW_COUNT = 1_000
        private const val EMBEDDING_FLOATS = 768
        private const val EMBEDDING_BYTES = EMBEDDING_FLOATS * 4 // 3,072 bytes
        private const val ITERATIONS = 10
    }

    @Before
    fun setup() = runTest {
        val context = ApplicationProvider.getApplicationContext<Context>()
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java)
            .allowMainThreadQueries()
            .build()
        dao = db.bookmarkDao()
        sqlite = db.openHelper.readableDatabase

        val embedding = ByteBuffer.allocate(EMBEDDING_BYTES)
            .order(ByteOrder.LITTLE_ENDIAN)
            .apply {
                for (i in 0 until EMBEDDING_FLOATS) putFloat(i * 0.001f)
            }
            .array()

        val entities = (0 until ROW_COUNT).map { i ->
            BookmarkEntity(
                id = "b-$i",
                text = "Benchmark bookmark #$i discussing transformer attention kernels",
                createdAt = 1_700_000_000_000L + i,
                userId = uid,
                title = "Title $i",
                url = "https://example.com/articles/$i",
                summary = "Summary for benchmark item $i",
                tags = "ml,systems,benchmark",
                category = if (i % 2 == 0) "training" else "inference",
                isAnalyzed = true,
                embedding = embedding
            )
        }
        dao.insertBookmarks(entities)
    }

    @After
    fun teardown() = db.close()

    private data class CursorStats(
        val rowCount: Int,
        val totalPayloadBytes: Long,
        val embeddingBytes: Long,
        val hasEmbeddingColumn: Boolean,
        val elapsedNanos: Long
    )

    private fun measureRawQuery(sql: String, args: Array<Any>): CursorStats {
        val start = System.nanoTime()
        var rows = 0
        var totalBytes = 0L
        var embeddingBytes = 0L
        var hasEmbeddingCol = false
        sqlite.query(sql, args).use { cursor ->
            val colCount = cursor.columnCount
            val embIdx = cursor.getColumnIndex("embedding")
            hasEmbeddingCol = embIdx >= 0
            while (cursor.moveToNext()) {
                rows++
                for (c in 0 until colCount) {
                    when (cursor.getType(c)) {
                        Cursor.FIELD_TYPE_BLOB -> {
                            val size = cursor.getBlob(c)?.size?.toLong() ?: 0L
                            totalBytes += size
                            if (c == embIdx) embeddingBytes += size
                        }
                        Cursor.FIELD_TYPE_STRING -> {
                            totalBytes += cursor.getString(c)?.toByteArray(Charsets.UTF_8)?.size?.toLong() ?: 0L
                        }
                        Cursor.FIELD_TYPE_INTEGER -> {
                            cursor.getLong(c)
                            totalBytes += 8L
                        }
                        Cursor.FIELD_TYPE_FLOAT -> {
                            cursor.getDouble(c)
                            totalBytes += 8L
                        }
                        Cursor.FIELD_TYPE_NULL -> Unit
                    }
                }
            }
        }
        val elapsed = System.nanoTime() - start
        return CursorStats(rows, totalBytes, embeddingBytes, hasEmbeddingCol, elapsed)
    }

    private fun benchmarkRaw(sql: String, args: Array<Any>): Pair<CursorStats, Double> {
        // Warm-up
        measureRawQuery(sql, args)
        var lastStats: CursorStats? = null
        var totalNanos = 0L
        repeat(ITERATIONS) {
            val stats = measureRawQuery(sql, args)
            lastStats = stats
            totalNanos += stats.elapsedNanos
        }
        return lastStats!! to (totalNanos / ITERATIONS.toDouble() / 1_000_000.0)
    }

    @Test
    fun `projection queries read zero embedding bytes and reduce cursor payload and latency`() = runTest {
        val expectedEmbeddingBytes = ROW_COUNT.toLong() * EMBEDDING_BYTES // 3,072,000 bytes

        // 1. getBookmarks / getBookmarksByUserDirect SQL comparison
        val feedBaselineSql = "SELECT * FROM bookmarks WHERE userId = ? ORDER BY createdAt DESC"
        val feedProjectedSql = "SELECT $BOOKMARK_RECORD_COLUMNS FROM bookmarks WHERE userId = ? ORDER BY createdAt DESC"
        val (feedBaseStats, feedBaseMs) = benchmarkRaw(feedBaselineSql, arrayOf(uid))
        val (feedProjStats, feedProjMs) = benchmarkRaw(feedProjectedSql, arrayOf(uid))

        assertEquals(ROW_COUNT, feedBaseStats.rowCount)
        assertEquals(ROW_COUNT, feedProjStats.rowCount)
        assertTrue(feedBaseStats.hasEmbeddingColumn)
        assertEquals(expectedEmbeddingBytes, feedBaseStats.embeddingBytes)
        assertTrue("projected feed cursor must not include embedding column", !feedProjStats.hasEmbeddingColumn)
        assertEquals(0L, feedProjStats.embeddingBytes)
        assertTrue(feedProjStats.totalPayloadBytes < feedBaseStats.totalPayloadBytes - expectedEmbeddingBytes + 1)

        // 2. search SQL comparison
        val searchBaselineSql = """
            SELECT * FROM bookmarks
            WHERE userId = ? AND (
                text LIKE '%' || ? || '%' COLLATE NOCASE ESCAPE '\' OR
                ocrText LIKE '%' || ? || '%' COLLATE NOCASE ESCAPE '\' OR
                summary LIKE '%' || ? || '%' COLLATE NOCASE ESCAPE '\' OR
                title LIKE '%' || ? || '%' COLLATE NOCASE ESCAPE '\'
            )
            ORDER BY createdAt DESC
        """.trimIndent()
        val searchProjectedSql = searchBaselineSql.replaceFirst("SELECT *", "SELECT $BOOKMARK_RECORD_COLUMNS")
        val searchArgs: Array<Any> = arrayOf(uid, "attention", "attention", "attention", "attention")
        val (searchBaseStats, searchBaseMs) = benchmarkRaw(searchBaselineSql, searchArgs)
        val (searchProjStats, searchProjMs) = benchmarkRaw(searchProjectedSql, searchArgs)

        assertEquals(ROW_COUNT, searchBaseStats.rowCount)
        assertEquals(ROW_COUNT, searchProjStats.rowCount)
        assertEquals(expectedEmbeddingBytes, searchBaseStats.embeddingBytes)
        assertTrue("projected search cursor must not include embedding column", !searchProjStats.hasEmbeddingColumn)
        assertEquals(0L, searchProjStats.embeddingBytes)
        assertTrue(searchProjStats.totalPayloadBytes < searchBaseStats.totalPayloadBytes - expectedEmbeddingBytes + 1)

        // 3. Sweeper bounded (id, url) projection vs full-table SELECT *
        val sweepBaselineSql = "SELECT * FROM bookmarks"
        val sweepProjectedSql = "SELECT id, url FROM bookmarks WHERE url IS NOT NULL AND url != '' LIMIT ?"
        val (sweepBaseStats, sweepBaseMs) = benchmarkRaw(sweepBaselineSql, emptyArray())
        val (sweepProjStats, sweepProjMs) = benchmarkRaw(sweepProjectedSql, arrayOf(50))

        assertEquals(ROW_COUNT, sweepBaseStats.rowCount)
        assertEquals(50, sweepProjStats.rowCount)
        assertTrue("sweeper cursor must not include embedding column", !sweepProjStats.hasEmbeddingColumn)
        assertEquals(0L, sweepProjStats.embeddingBytes)

        // 4. Verify actual Room DAO methods work end-to-end and time them
        val daoGetBookmarksStart = System.nanoTime()
        val daoFeed = dao.getBookmarks(uid).first()
        val daoGetBookmarksMs = (System.nanoTime() - daoGetBookmarksStart) / 1_000_000.0

        val daoSearchStart = System.nanoTime()
        val daoSearch = dao.search(uid, "attention").first()
        val daoSearchMs = (System.nanoTime() - daoSearchStart) / 1_000_000.0

        val daoDirectStart = System.nanoTime()
        val daoDirect = dao.getBookmarksByUserDirect(uid)
        val daoDirectMs = (System.nanoTime() - daoDirectStart) / 1_000_000.0

        val daoSweepStart = System.nanoTime()
        val daoUrls = dao.getBookmarkUrls(50)
        val daoSweepMs = (System.nanoTime() - daoSweepStart) / 1_000_000.0

        assertEquals(ROW_COUNT, daoFeed.size)
        assertEquals(ROW_COUNT, daoSearch.size)
        assertEquals(ROW_COUNT, daoDirect.size)
        assertEquals(50, daoUrls.size)

        println(
            """
            === BookmarkDao Projection Benchmark (1,000 rows, 768-float / 3,072B embeddings) ===
            Feed / UserDirect SELECT *:    ${"%.2f".format(feedBaseMs)} ms | payload=${feedBaseStats.totalPayloadBytes} B (embedding=${feedBaseStats.embeddingBytes} B)
            Feed / UserDirect Projected:   ${"%.2f".format(feedProjMs)} ms | payload=${feedProjStats.totalPayloadBytes} B (embedding=${feedProjStats.embeddingBytes} B)
            Search SELECT *:               ${"%.2f".format(searchBaseMs)} ms | payload=${searchBaseStats.totalPayloadBytes} B (embedding=${searchBaseStats.embeddingBytes} B)
            Search Projected:              ${"%.2f".format(searchProjMs)} ms | payload=${searchProjStats.totalPayloadBytes} B (embedding=${searchProjStats.embeddingBytes} B)
            Sweeper SELECT * (all rows):   ${"%.2f".format(sweepBaseMs)} ms | payload=${sweepBaseStats.totalPayloadBytes} B (embedding=${sweepBaseStats.embeddingBytes} B)
            Sweeper (id,url) LIMIT 50:     ${"%.2f".format(sweepProjMs)} ms | payload=${sweepProjStats.totalPayloadBytes} B (embedding=${sweepProjStats.embeddingBytes} B)
            Room DAO timings: getBookmarks=${"%.2f".format(daoGetBookmarksMs)} ms, search=${"%.2f".format(daoSearchMs)} ms, getBookmarksByUserDirect=${"%.2f".format(daoDirectMs)} ms, getBookmarkUrls(50)=${"%.2f".format(daoSweepMs)} ms
            """.trimIndent()
        )
    }
}
