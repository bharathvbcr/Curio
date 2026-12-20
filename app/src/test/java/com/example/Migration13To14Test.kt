package com.example

import android.content.Context
import androidx.room.Room
import androidx.sqlite.db.SupportSQLiteDatabase
import androidx.sqlite.db.SupportSQLiteOpenHelper
import androidx.sqlite.db.framework.FrameworkSQLiteOpenHelperFactory
import androidx.test.core.app.ApplicationProvider
import com.example.data.local.AppDatabase
import com.example.data.local.AppDatabase.Companion.MIGRATION_13_14
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * Migration 13→14: moves `bookmarks.embedding` into the dedicated `bookmark_embeddings` table,
 * rebuilds `bookmarks` without `embedding`, and recreates all six indices plus both `updatedAt`
 * triggers.
 */
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, sdk = [34])
class Migration13To14Test {

    private fun schemaFile(version: Int): File =
        listOf(
            File("schemas/com.example.data.local.AppDatabase/$version.json"),
            File("app/schemas/com.example.data.local.AppDatabase/$version.json")
        ).first { it.exists() }

    private fun floatVectorBytes(seed: Int, dims: Int = 768): ByteArray {
        val buf = ByteBuffer.allocate(dims * 4).order(ByteOrder.LITTLE_ENDIAN)
        for (i in 0 until dims) {
            buf.putFloat((seed + i) * 0.001f)
        }
        return buf.array()
    }

    @Test
    fun `bookmarks, non-null embeddings, indices, and updatedAt triggers survive migration 13 to 14`() =
        runBlocking {
            val context = ApplicationProvider.getApplicationContext<Context>()
            val dbName = "migration-13-14-test"
            val dbFile = context.getDatabasePath(dbName)
            dbFile.parentFile?.mkdirs()
            listOf("", "-wal", "-shm", "-journal").forEach { suffix ->
                File(dbFile.absolutePath + suffix).delete()
            }

            val v13 = JSONObject(schemaFile(13).readText()).getJSONObject("database")
            val v14 = JSONObject(schemaFile(14).readText()).getJSONObject("database")

            val vec1 = floatVectorBytes(seed = 1)
            val vec3 = floatVectorBytes(seed = 3)

            val helper = FrameworkSQLiteOpenHelperFactory().create(
                SupportSQLiteOpenHelper.Configuration.builder(context)
                    .name(dbFile.absolutePath)
                    .callback(object : SupportSQLiteOpenHelper.Callback(13) {
                        override fun onCreate(db: SupportSQLiteDatabase) {
                            db.execSQL(
                                "CREATE TABLE IF NOT EXISTS room_master_table " +
                                    "(id INTEGER PRIMARY KEY,identity_hash TEXT)"
                            )
                            applyEntities(db, v13)
                            // Seed the v13 updatedAt triggers as MIGRATION_12_13 would have created them.
                            db.execSQL(
                                """
                                CREATE TRIGGER IF NOT EXISTS bookmarks_touch_updated_at_update
                                AFTER UPDATE ON bookmarks
                                BEGIN
                                    UPDATE bookmarks SET updatedAt =
                                        CAST((julianday('now') - 2440587.5) * 86400000 AS INTEGER)
                                    WHERE id = NEW.id;
                                END
                                """.trimIndent()
                            )
                            db.execSQL(
                                """
                                CREATE TRIGGER IF NOT EXISTS bookmarks_touch_updated_at_insert
                                AFTER INSERT ON bookmarks
                                BEGIN
                                    UPDATE bookmarks SET updatedAt =
                                        CAST((julianday('now') - 2440587.5) * 86400000 AS INTEGER)
                                    WHERE id = NEW.id;
                                END
                                """.trimIndent()
                            )
                            db.execSQL(
                                "INSERT OR REPLACE INTO room_master_table (id,identity_hash) " +
                                    "VALUES(42, '${v13.getString("identityHash")}')"
                            )
                        }

                        override fun onUpgrade(db: SupportSQLiteDatabase, oldVersion: Int, newVersion: Int) = Unit
                    })
                    .build()
            )

            val db = helper.writableDatabase
            try {
                // ── Pre-migration state (v13) ─────────────────────────────────
                assertTrue(columnExists(db, "bookmarks", "embedding"))
                assertFalse(tableExists(db, "bookmark_embeddings"))

                db.execSQL(
                    "INSERT INTO bookmarks (id, text, createdAt, userId, title, url, summary, " +
                        "isOcrScheduled, isAnalyzed, referenceCount, isDeepAnalyzed, embedding, " +
                        "isFavorite, isSavedForLater, spaceId, notes, updatedAt) " +
                        "VALUES (?, ?, ?, ?, ?, ?, ?, 0, 1, 1, 0, ?, 1, 0, ?, ?, ?)",
                    arrayOf<Any>(
                        "b1", "body one", 1000L, "u1", "Title 1", "https://example.com/1",
                        "Summary 1", vec1, "space_1", "my note", 111_111L
                    )
                )
                db.execSQL(
                    "INSERT INTO bookmarks (id, text, createdAt, userId, " +
                        "isOcrScheduled, isAnalyzed, referenceCount, isDeepAnalyzed, embedding, " +
                        "isFavorite, isSavedForLater, updatedAt) " +
                        "VALUES ('b2', 'body two', 2000, 'u1', 0, 0, 1, 0, NULL, 0, 0, 222222)"
                )
                db.execSQL(
                    "INSERT INTO bookmarks (id, text, createdAt, userId, " +
                        "isOcrScheduled, isAnalyzed, referenceCount, isDeepAnalyzed, embedding, " +
                        "isFavorite, isSavedForLater, updatedAt) " +
                        "VALUES (?, ?, ?, ?, 0, 1, 1, 0, ?, 0, 1, ?)",
                    arrayOf<Any>("b3", "body three", 3000L, "u2", vec3, 333_333L)
                )
                // Capture trigger-stamped updatedAt values before migration so we can verify
                // the migration preserves them without re-stamping.
                val preStamp1 = queryStamp(db, "b1")
                val preStamp2 = queryStamp(db, "b2")
                val preStamp3 = queryStamp(db, "b3")

                // ── Run production MIGRATION_13_14 ────────────────────────────
                MIGRATION_13_14.migrate(db)
                db.version = 14
                db.execSQL("DELETE FROM room_master_table")
                db.execSQL(
                    "INSERT INTO room_master_table (id, identity_hash) " +
                        "VALUES (42, '${v14.getString("identityHash")}')"
                )

                // ── Post-migration schema & data assertions ───────────────────
                assertFalse("bookmarks must no longer have embedding column", columnExists(db, "bookmarks", "embedding"))
                assertTrue("bookmark_embeddings table must exist", tableExists(db, "bookmark_embeddings"))

                // All 3 bookmarks survive intact with preserved fields and updatedAt stamps.
                assertEquals(3, countRows(db, "bookmarks"))
                assertEquals("body one", queryText(db, "b1"))
                assertEquals("body two", queryText(db, "b2"))
                assertEquals("body three", queryText(db, "b3"))
                assertEquals(preStamp1, queryStamp(db, "b1"))
                assertEquals(preStamp2, queryStamp(db, "b2"))
                assertEquals(preStamp3, queryStamp(db, "b3"))

                // Only the 2 non-null embeddings were migrated into bookmark_embeddings.
                assertEquals(2, countRows(db, "bookmark_embeddings"))
                val migrated1 = queryEmbeddingRow(db, "b1")
                assertEquals("u1", migrated1?.first)
                assertArrayEquals(vec1, migrated1?.second)
                assertEquals(null, queryEmbeddingRow(db, "b2"))
                val migrated3 = queryEmbeddingRow(db, "b3")
                assertEquals("u2", migrated3?.first)
                assertArrayEquals(vec3, migrated3?.second)

                // Both updatedAt triggers survived the rebuild and stamp subsequent writes.
                val triggers = listTriggers(db, "bookmarks")
                assertTrue("insert trigger missing", "bookmarks_touch_updated_at_insert" in triggers)
                assertTrue("update trigger missing", "bookmarks_touch_updated_at_update" in triggers)

                Thread.sleep(5)
                db.execSQL(
                    "INSERT INTO bookmarks (id, text, createdAt, userId, isOcrScheduled, isAnalyzed, " +
                        "referenceCount, isDeepAnalyzed, isFavorite, isSavedForLater) " +
                        "VALUES ('b4', 'new post-migration', 4000, 'u1', 0, 0, 1, 0, 0, 0)"
                )
                Thread.sleep(5)
                db.execSQL("UPDATE bookmarks SET text = 'edited b2' WHERE id = 'b2'")

                val b4Stamp = queryStamp(db, "b4")
                val b2StampAfter = queryStamp(db, "b2")
                assertTrue("insert trigger must stamp new rows", b4Stamp > 0L)
                assertTrue("update trigger must advance updatedAt", b2StampAfter >= b4Stamp)
                assertTrue("update trigger must advance past pre-migration stamp", b2StampAfter > preStamp2)

                // Full structural match against exported 14.json (tables, columns, PKs, all 6 bookmarks indices + bookmark_embeddings index).
                validateSchemaMatches(db, v14)
            } finally {
                db.close()
                helper.close()
            }

            // Open the migrated database file with real Room to confirm Room's own schema
            // validation and DAO queries succeed cleanly on the migrated DB.
            val roomDb = Room.databaseBuilder(context, AppDatabase::class.java, dbName)
                .addMigrations(MIGRATION_13_14)
                .allowMainThreadQueries()
                .build()
            try {
                val u1Embeddings = roomDb.bookmarkDao().getIdsAndEmbeddings("u1")
                assertEquals(1, u1Embeddings.size)
                assertEquals("b1", u1Embeddings.single().id)
                assertArrayEquals(vec1, u1Embeddings.single().embedding)

                val u2Embeddings = roomDb.bookmarkDao().getIdsAndEmbeddings("u2")
                assertEquals(1, u2Embeddings.size)
                assertEquals("b3", u2Embeddings.single().id)
                assertArrayEquals(vec3, u2Embeddings.single().embedding)
            } finally {
                roomDb.close()
            }
        }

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

    private data class Col(val type: String?, val notNull: Boolean, val dflt: String?, val pk: Int)

    private fun validateSchemaMatches(db: SupportSQLiteDatabase, schema: JSONObject) {
        val entities = schema.getJSONArray("entities")
        for (i in 0 until entities.length()) {
            val entity = entities.getJSONObject(i)
            val table = entity.getString("tableName")

            val columns = linkedMapOf<String, Col>()
            db.query("PRAGMA table_info($table)").use { c ->
                while (c.moveToNext()) {
                    columns[c.getString(1)] = Col(
                        type = c.getString(2)?.uppercase(),
                        notNull = c.getInt(3) == 1,
                        dflt = c.getString(4),
                        pk = c.getInt(5)
                    )
                }
            }
            assertFalse("table $table missing after migration", columns.isEmpty())

            val fields = entity.getJSONArray("fields")
            assertEquals("column set mismatch for $table", fields.length(), columns.size)
            for (j in 0 until fields.length()) {
                val f = fields.getJSONObject(j)
                val name = f.getString("columnName")
                val col = columns[name] ?: throw AssertionError("$table.$name missing after migration")
                assertEquals("$table.$name affinity", f.getString("affinity"), col.type)
                assertEquals("$table.$name notNull", f.optBoolean("notNull"), col.notNull)
            }

            val pkNames = entity.getJSONObject("primaryKey").getJSONArray("columnNames")
            for (j in 0 until pkNames.length()) {
                val pkCol = columns[pkNames.getString(j)]
                    ?: throw AssertionError("$table.${pkNames.getString(j)} missing (pk)")
                assertTrue("$table.${pkNames.getString(j)} must be a primary key", pkCol.pk > 0)
            }

            val indices = entity.optJSONArray("indices")
            if (indices != null) {
                val actualIndexes = linkedMapOf<String, Boolean>()
                db.query("PRAGMA index_list($table)").use { c ->
                    while (c.moveToNext()) actualIndexes[c.getString(1)] = c.getInt(2) == 1
                }
                for (j in 0 until indices.length()) {
                    val idx = indices.getJSONObject(j)
                    val name = idx.getString("name")
                    assertEquals(
                        "index $name missing or wrong uniqueness on $table",
                        idx.getBoolean("unique"),
                        actualIndexes[name]
                    )
                }
            }
        }
    }

    private fun tableExists(db: SupportSQLiteDatabase, table: String): Boolean =
        db.query("SELECT name FROM sqlite_master WHERE type='table' AND name=?", arrayOf(table)).use {
            it.moveToFirst()
        }

    private fun columnExists(db: SupportSQLiteDatabase, table: String, column: String): Boolean {
        db.query("PRAGMA table_info($table)").use { c ->
            val nameIdx = c.getColumnIndex("name")
            while (c.moveToNext()) if (c.getString(nameIdx) == column) return true
        }
        return false
    }

    private fun countRows(db: SupportSQLiteDatabase, table: String): Int =
        db.query("SELECT COUNT(*) FROM $table").use { c -> if (c.moveToFirst()) c.getInt(0) else 0 }

    private fun queryText(db: SupportSQLiteDatabase, id: String): String? =
        db.query("SELECT text FROM bookmarks WHERE id = ?", arrayOf(id)).use { c ->
            if (c.moveToFirst()) c.getString(0) else null
        }

    private fun queryStamp(db: SupportSQLiteDatabase, id: String): Long =
        db.query("SELECT updatedAt FROM bookmarks WHERE id = ?", arrayOf(id)).use { c ->
            if (c.moveToFirst()) c.getLong(0) else -1L
        }

    private fun queryEmbeddingRow(db: SupportSQLiteDatabase, bookmarkId: String): Pair<String, ByteArray>? =
        db.query(
            "SELECT userId, embedding FROM bookmark_embeddings WHERE bookmarkId = ?",
            arrayOf(bookmarkId)
        ).use { c ->
            if (c.moveToFirst()) c.getString(0) to c.getBlob(1) else null
        }

    private fun listTriggers(db: SupportSQLiteDatabase, table: String): Set<String> {
        val result = mutableSetOf<String>()
        db.query(
            "SELECT name FROM sqlite_master WHERE type='trigger' AND tbl_name=?",
            arrayOf(table)
        ).use { c ->
            while (c.moveToNext()) result += c.getString(0)
        }
        return result
    }
}
