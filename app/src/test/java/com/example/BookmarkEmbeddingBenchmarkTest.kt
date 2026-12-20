package com.example

import android.content.Context
import android.database.Cursor
import androidx.sqlite.db.SupportSQLiteDatabase
import androidx.sqlite.db.SupportSQLiteOpenHelper
import androidx.sqlite.db.framework.FrameworkSQLiteOpenHelperFactory
import androidx.test.core.app.ApplicationProvider
import com.example.data.local.AppDatabase.Companion.MIGRATION_13_14
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * Robolectric Room benchmark comparing v13 (inline `bookmarks.embedding` BLOB + unbounded sweeper)
 * against v14 (separate `bookmark_embeddings` table + bounded `(id, url)` sweeper query) across
 * 1,000 bookmarks with 768-float (3,072-byte) embeddings.
 */
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, sdk = [34])
class BookmarkEmbeddingBenchmarkTest {

    private companion object {
        const val BOOKMARK_COUNT = 1_000
        const val EMBEDDING_FLOATS = 768
        const val EMBEDDING_BYTES = EMBEDDING_FLOATS * 4 // 3,072 bytes
        const val SWEEP_LIMIT = 50
        const val USER_ID = "bench_user"
        const val SEARCH_TERM = "attention"
        const val WARMUP_RUNS = 2
        const val MEASURED_RUNS = 5
    }

    private data class QueryStats(
        val rowCount: Int,
        val columnCount: Int,
        val embeddingBlobBytes: Long,
        val totalPayloadBytes: Long,
        val avgLatencyMs: Double
    )

    private fun schemaFile(version: Int): File =
        listOf(
            File("schemas/com.example.data.local.AppDatabase/$version.json"),
            File("app/schemas/com.example.data.local.AppDatabase/$version.json")
        ).first { it.exists() }

    private fun makeEmbeddingBytes(seed: Int): ByteArray {
        val buf = ByteBuffer.allocate(EMBEDDING_BYTES).order(ByteOrder.LITTLE_ENDIAN)
        for (i in 0 until EMBEDDING_FLOATS) {
            buf.putFloat(((seed * 31 + i) % 1000) * 0.001f)
        }
        return buf.array()
    }

    @Test
    fun `benchmark v13 inline embeddings vs v14 separate table on 1000 bookmarks`() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val dbFile = context.getDatabasePath("embedding-benchmark-test")
        dbFile.parentFile?.mkdirs()
        listOf("", "-wal", "-shm", "-journal").forEach { suffix ->
            File(dbFile.absolutePath + suffix).delete()
        }

        val v13 = JSONObject(schemaFile(13).readText()).getJSONObject("database")
        val helper = FrameworkSQLiteOpenHelperFactory().create(
            SupportSQLiteOpenHelper.Configuration.builder(context)
                .name(dbFile.absolutePath)
                .callback(object : SupportSQLiteOpenHelper.Callback(13) {
                    override fun onCreate(db: SupportSQLiteDatabase) {
                        applyEntities(db, v13)
                    }

                    override fun onUpgrade(db: SupportSQLiteDatabase, oldVersion: Int, newVersion: Int) = Unit
                })
                .build()
        )

        val db = helper.writableDatabase
        try {
            // Seed 1,000 bookmarks with 768-float (3,072-byte) embeddings in v13 schema.
            db.beginTransaction()
            try {
                val stmt = db.compileStatement(
                    """
                    INSERT INTO bookmarks (
                        id, text, createdAt, userId, title, url, summary, tags, category,
                        isOcrScheduled, isAnalyzed, referenceCount, isDeepAnalyzed, embedding,
                        isFavorite, isSavedForLater, updatedAt
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0, 1, 1, 0, ?, 0, 0, ?)
                    """.trimIndent()
                )
                val sharedEmbedding = makeEmbeddingBytes(42)
                for (i in 0 until BOOKMARK_COUNT) {
                    val hasSearchTerm = i % 5 == 0 // 200 matching rows
                    val text = if (hasSearchTerm) {
                        "FlashAttention kernel optimization note #$i"
                    } else {
                        "General bookmark entry number #$i with sample content"
                    }
                    stmt.clearBindings()
                    stmt.bindString(1, "bm_$i")
                    stmt.bindString(2, text)
                    stmt.bindLong(3, 1_700_000_000_000L + i)
                    stmt.bindString(4, USER_ID)
                    stmt.bindString(5, "Bookmark Title #$i")
                    stmt.bindString(6, "https://example.com/item/$i")
                    stmt.bindString(7, "Short summary for bookmark #$i")
                    stmt.bindString(8, "ai,ml")
                    stmt.bindString(9, "research")
                    stmt.bindBlob(10, sharedEmbedding)
                    stmt.bindLong(11, 1_700_000_000_000L + i)
                    stmt.executeInsert()
                }
                db.setTransactionSuccessful()
            } finally {
                db.endTransaction()
            }

            // ── BEFORE (v13: embedding inline on bookmarks) ───────────────────
            val getBookmarksSql = "SELECT * FROM bookmarks WHERE userId = ? ORDER BY createdAt DESC"
            val searchSql = """
                SELECT * FROM bookmarks
                WHERE userId = ? AND (
                    text LIKE '%' || ? || '%' COLLATE NOCASE ESCAPE '\' OR
                    ocrText LIKE '%' || ? || '%' COLLATE NOCASE ESCAPE '\' OR
                    summary LIKE '%' || ? || '%' COLLATE NOCASE ESCAPE '\' OR
                    title LIKE '%' || ? || '%' COLLATE NOCASE ESCAPE '\'
                )
                ORDER BY createdAt DESC
            """.trimIndent()
            val getByUserDirectSql = "SELECT * FROM bookmarks WHERE userId = ? ORDER BY createdAt DESC"
            val sweeperBeforeSql = "SELECT * FROM bookmarks"
            val sweeperAfterSql =
                "SELECT id, url FROM bookmarks WHERE url IS NOT NULL AND TRIM(url, ' ' || char(9) || char(10) || char(13)) != '' LIMIT ?"

            val searchArgs = arrayOf<Any>(USER_ID, SEARCH_TERM, SEARCH_TERM, SEARCH_TERM, SEARCH_TERM)

            val beforeGetBookmarks = measureQuery(db, getBookmarksSql, arrayOf(USER_ID))
            val beforeSearch = measureQuery(db, searchSql, searchArgs)
            val beforeDirect = measureQuery(db, getByUserDirectSql, arrayOf(USER_ID))
            val beforeSweeper = measureQuery(db, sweeperBeforeSql, emptyArray())

            // ── MIGRATE to v14 ────────────────────────────────────────────────
            MIGRATION_13_14.migrate(db)
            db.version = 14

            // ── AFTER (v14: embeddings in bookmark_embeddings + narrow sweeper)
            val afterGetBookmarks = measureQuery(db, getBookmarksSql, arrayOf(USER_ID))
            val afterSearch = measureQuery(db, searchSql, searchArgs)
            val afterDirect = measureQuery(db, getByUserDirectSql, arrayOf(USER_ID))
            val afterSweeper = measureQuery(db, sweeperAfterSql, arrayOf(SWEEP_LIMIT))

            println("=== Bookmark Embeddings Extraction Benchmark (1,000 rows x 3,072-byte embeddings) ===")
            println(formatRow("getBookmarks", beforeGetBookmarks, afterGetBookmarks))
            println(formatRow("search", beforeSearch, afterSearch))
            println(formatRow("getBookmarksByUserDirect", beforeDirect, afterDirect))
            println(formatRow("sweeper", beforeSweeper, afterSweeper))

            // ── Assert BEFORE payload contained all inline embedding BLOBs ────
            assertEquals(BOOKMARK_COUNT, beforeGetBookmarks.rowCount)
            assertEquals(BOOKMARK_COUNT.toLong() * EMBEDDING_BYTES, beforeGetBookmarks.embeddingBlobBytes)
            assertEquals(200, beforeSearch.rowCount)
            assertEquals(200L * EMBEDDING_BYTES, beforeSearch.embeddingBlobBytes)
            assertEquals(BOOKMARK_COUNT, beforeDirect.rowCount)
            assertEquals(BOOKMARK_COUNT.toLong() * EMBEDDING_BYTES, beforeDirect.embeddingBlobBytes)
            assertEquals(BOOKMARK_COUNT, beforeSweeper.rowCount)
            assertEquals(BOOKMARK_COUNT.toLong() * EMBEDDING_BYTES, beforeSweeper.embeddingBlobBytes)

            // ── Assert AFTER reads ZERO embedding bytes on every bookmark query ─
            assertEquals(BOOKMARK_COUNT, afterGetBookmarks.rowCount)
            assertEquals(0L, afterGetBookmarks.embeddingBlobBytes)
            assertTrue(afterGetBookmarks.totalPayloadBytes < beforeGetBookmarks.totalPayloadBytes)

            assertEquals(200, afterSearch.rowCount)
            assertEquals(0L, afterSearch.embeddingBlobBytes)
            assertTrue(afterSearch.totalPayloadBytes < beforeSearch.totalPayloadBytes)

            assertEquals(BOOKMARK_COUNT, afterDirect.rowCount)
            assertEquals(0L, afterDirect.embeddingBlobBytes)
            assertTrue(afterDirect.totalPayloadBytes < beforeDirect.totalPayloadBytes)

            // Sweeper reads at most 50 (id, url) pairs and zero embedding bytes.
            assertEquals(SWEEP_LIMIT, afterSweeper.rowCount)
            assertEquals(2, afterSweeper.columnCount)
            assertEquals(0L, afterSweeper.embeddingBlobBytes)
            assertTrue(afterSweeper.totalPayloadBytes < beforeSweeper.totalPayloadBytes)

            // Latency improves after dropping ~3 MB of BLOB cursor reads.
            assertTrue(
                "Expected getBookmarks latency (${afterGetBookmarks.avgLatencyMs} ms) < before (${beforeGetBookmarks.avgLatencyMs} ms)",
                afterGetBookmarks.avgLatencyMs < beforeGetBookmarks.avgLatencyMs
            )
            assertTrue(
                "Expected sweeper latency (${afterSweeper.avgLatencyMs} ms) < before (${beforeSweeper.avgLatencyMs} ms)",
                afterSweeper.avgLatencyMs < beforeSweeper.avgLatencyMs
            )
        } finally {
            db.close()
            helper.close()
        }
    }

    private fun measureQuery(
        db: SupportSQLiteDatabase,
        sql: String,
        args: Array<Any>
    ): QueryStats {
        repeat(WARMUP_RUNS) {
            db.query(sql, args).use { drainCursor(it) }
        }
        var lastRows = 0
        var lastCols = 0
        var lastBlobBytes = 0L
        var lastTotalBytes = 0L
        var totalNanos = 0L
        repeat(MEASURED_RUNS) {
            val start = System.nanoTime()
            val stats = db.query(sql, args).use { drainCursor(it) }
            totalNanos += System.nanoTime() - start
            lastRows = stats.rowCount
            lastCols = stats.columnCount
            lastBlobBytes = stats.embeddingBlobBytes
            lastTotalBytes = stats.totalPayloadBytes
        }
        return QueryStats(
            rowCount = lastRows,
            columnCount = lastCols,
            embeddingBlobBytes = lastBlobBytes,
            totalPayloadBytes = lastTotalBytes,
            avgLatencyMs = (totalNanos / MEASURED_RUNS.toDouble()) / 1_000_000.0
        )
    }

    private fun drainCursor(cursor: Cursor): QueryStats {
        val cols = cursor.columnCount
        var rows = 0
        var blobBytes = 0L
        var totalBytes = 0L
        while (cursor.moveToNext()) {
            rows++
            for (c in 0 until cols) {
                when (cursor.getType(c)) {
                    Cursor.FIELD_TYPE_BLOB -> {
                        val size = cursor.getBlob(c).size.toLong()
                        blobBytes += size
                        totalBytes += size
                    }
                    Cursor.FIELD_TYPE_STRING -> {
                        totalBytes += cursor.getString(c).toByteArray(Charsets.UTF_8).size.toLong()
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
        return QueryStats(rows, cols, blobBytes, totalBytes, 0.0)
    }

    private fun formatRow(name: String, before: QueryStats, after: QueryStats): String =
        "$name | rows: ${before.rowCount} -> ${after.rowCount} | " +
            "embeddingBytes: ${before.embeddingBlobBytes} -> ${after.embeddingBlobBytes} | " +
            "totalPayloadBytes: ${before.totalPayloadBytes} -> ${after.totalPayloadBytes} | " +
            "avgLatencyMs: %.2f -> %.2f".format(before.avgLatencyMs, after.avgLatencyMs)

    private fun applyEntities(db: SupportSQLiteDatabase, schema: JSONObject) {
        val entities = schema.getJSONArray("entities")
        for (i in 0 until entities.length()) {
            val entity = entities.getJSONObject(i)
            val tableName = entity.getString("tableName")
            db.execSQL(entity.getString("createSql").replace("\${TABLE_NAME}", tableName))
            val indices = entity.optJSONArray("indices")
            if (indices != null) {
                for (j in 0 until indices.length()) {
                    db.execSQL(
                        indices.getJSONObject(j).getString("createSql")
                            .replace("\${TABLE_NAME}", tableName)
                    )
                }
            }
        }
    }
}
