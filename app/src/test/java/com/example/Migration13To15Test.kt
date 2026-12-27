package com.example

import android.content.Context
import androidx.room.Room
import androidx.sqlite.db.SupportSQLiteDatabase
import androidx.sqlite.db.SupportSQLiteOpenHelper
import androidx.sqlite.db.framework.FrameworkSQLiteOpenHelperFactory
import androidx.test.core.app.ApplicationProvider
import com.example.MigrationTestSupport.applyEntities
import com.example.MigrationTestSupport.columnExists
import com.example.MigrationTestSupport.schema
import com.example.MigrationTestSupport.validateSchemaMatches
import com.example.data.local.AppDatabase
import com.example.data.local.AppDatabase.Companion.MIGRATION_13_14
import com.example.data.local.AppDatabase.Companion.MIGRATION_14_15
import com.example.data.local.BookmarkEntity
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.File

/**
 * The upgrade every released install takes: 13 (the last shipped version) to 15 in one open, by
 * Room itself. Built from the exported `13.json` with the self-recursing triggers v13 shipped, and
 * opened without a destructive fallback, so a wrong schema or hash fails instead of wiping rows.
 */
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, sdk = [34])
class Migration13To15Test {

    private val context: Context = ApplicationProvider.getApplicationContext()

    private fun createV13(name: String): File {
        val file = context.getDatabasePath(name)
        file.parentFile?.mkdirs()
        listOf("", "-wal", "-shm", "-journal").forEach { File(file.absolutePath + it).delete() }
        val v13 = schema(13)
        val helper = FrameworkSQLiteOpenHelperFactory().create(
            SupportSQLiteOpenHelper.Configuration.builder(context)
                .name(file.absolutePath)
                .callback(object : SupportSQLiteOpenHelper.Callback(13) {
                    override fun onCreate(db: SupportSQLiteDatabase) {
                        db.execSQL("CREATE TABLE IF NOT EXISTS room_master_table (id INTEGER PRIMARY KEY,identity_hash TEXT)")
                        applyEntities(db, v13)
                        db.execSQL(
                            "INSERT OR REPLACE INTO room_master_table (id,identity_hash) " +
                                "VALUES(42, '${v13.getString("identityHash")}')"
                        )
                        db.execSQL(
                            "INSERT INTO bookmarks (id, text, createdAt, userId, isOcrScheduled, isAnalyzed, " +
                                "referenceCount, isDeepAnalyzed, embedding, isFavorite, isSavedForLater, spaceId, notes, updatedAt) " +
                                "VALUES ('kept', 'body', 1000, 'u1', 0, 1, 2, 0, X'01020304', 1, 0, 'space_1', 'my note', 777)"
                        )
                        db.execSQL(
                            "INSERT INTO bookmarks (id, text, createdAt, userId, isOcrScheduled, isAnalyzed, " +
                                "referenceCount, isDeepAnalyzed, isFavorite, isSavedForLater, updatedAt) " +
                                "VALUES ('plain', 'no vector', 2000, 'u1', 0, 0, 1, 0, 0, 0, 888)"
                        )
                        listOf("update" to "UPDATE", "insert" to "INSERT").forEach { (suffix, event) ->
                            db.execSQL(
                                "CREATE TRIGGER bookmarks_touch_updated_at_$suffix AFTER $event ON bookmarks BEGIN " +
                                    "UPDATE bookmarks SET updatedAt = CAST((julianday('now') - 2440587.5) * 86400000 AS INTEGER) " +
                                    "WHERE id = NEW.id; END"
                            )
                        }
                    }

                    override fun onUpgrade(db: SupportSQLiteDatabase, oldVersion: Int, newVersion: Int) = Unit
                })
                .build()
        )
        helper.writableDatabase
        helper.close()
        return file
    }

    @Test
    fun `a released v13 library reaches v15 with rows, curation, vectors and stamps intact`() = runBlocking {
        val file = createV13("migration-13-15-room")
        // No trigger callback either: MIGRATION_13_14 alone must leave the working trigger set.
        val room = Room.databaseBuilder(context, AppDatabase::class.java, file.absolutePath)
            .addMigrations(MIGRATION_13_14, MIGRATION_14_15)
            .allowMainThreadQueries()
            .build()
        try {
            val raw = room.openHelper.writableDatabase
            assertEquals(15, raw.version)
            validateSchemaMatches(raw, schema(15))
            assertFalse(columnExists(raw, "bookmarks", "embedding"))

            val dao = room.bookmarkDao()
            val kept = dao.getBookmarkById("kept")!!
            assertEquals("body", kept.text)
            assertEquals("my note", kept.notes)
            assertEquals("space_1", kept.spaceId)
            assertEquals(2, kept.referenceCount)
            assertTrue(kept.isFavorite)
            assertEquals(777L, kept.updatedAt)
            assertEquals(0L, kept.savedAt)
            assertEquals(888L, dao.getBookmarkById("plain")!!.updatedAt)
            val vector = dao.getIdsAndEmbeddings("u1").single()
            assertEquals("kept", vector.id)
            assertArrayEquals(byteArrayOf(1, 2, 3, 4), vector.embedding)

            val triggers = mutableListOf<String>()
            raw.query("SELECT name FROM sqlite_master WHERE type = 'trigger' AND tbl_name = 'bookmarks' ORDER BY name")
                .use { while (it.moveToNext()) triggers += it.getString(0) }
            assertEquals(listOf("bookmarks_stamp_unstamped_insert", "bookmarks_stamp_updated_at_update"), triggers)

            // Room runs with recursive triggers on: the v13 pair would abort both of these writes.
            dao.insertBookmarks(listOf(BookmarkEntity(id = "new", text = "t", createdAt = 1L, userId = "u1")))
            assertTrue(dao.getBookmarkById("new")!!.updatedAt > 0L)
            dao.updateFavorite("plain", true)
            assertTrue(dao.getBookmarkById("plain")!!.updatedAt > 888L)
        } finally {
            room.close()
        }
    }
}
