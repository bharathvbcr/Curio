package com.example

import android.content.Context
import androidx.room.Room
import androidx.sqlite.db.SupportSQLiteDatabase
import androidx.sqlite.db.SupportSQLiteOpenHelper
import androidx.sqlite.db.framework.FrameworkSQLiteOpenHelperFactory
import androidx.test.core.app.ApplicationProvider
import com.example.MigrationTestSupport.applyEntities
import com.example.MigrationTestSupport.columnExists
import com.example.MigrationTestSupport.defaultValueOf
import com.example.MigrationTestSupport.identityHash
import com.example.MigrationTestSupport.indexColumns
import com.example.MigrationTestSupport.schema
import com.example.MigrationTestSupport.validateSchemaMatches
import com.example.data.local.AppDatabase
import com.example.data.local.AppDatabase.Companion.MIGRATION_13_14
import com.example.data.local.BookmarkEntity
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.File

/**
 * Migration 13→14: adds the date-added column `savedAt` (INTEGER NOT NULL DEFAULT 0) and the
 * `(userId, savedAt)` index.
 *
 * Same harness as [Migration12To13Test] ([MigrationTestSupport]): the v13 database is built from
 * the exported `13.json`, the production [MIGRATION_13_14] runs over it, and the result is
 * validated structurally against the exported `14.json`. A second test additionally lets Room
 * itself open the migrated file (no destructive fallback), which exercises its identity-hash and
 * TableInfo validation end to end.
 */
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, sdk = [34])
class Migration13To14Test {

    private fun freshDbFile(name: String): File {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val dbFile = context.getDatabasePath(name)
        dbFile.parentFile?.mkdirs()
        listOf("", "-wal", "-shm", "-journal").forEach { File(dbFile.absolutePath + it).delete() }
        return dbFile
    }

    /** Builds a v13 database seeded with three legacy rows (two users) and returns its open helper. */
    private fun openV13(dbFile: File): SupportSQLiteOpenHelper {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val v13 = schema(13)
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
        listOf(
            Triple("old", "u1", 1_000L),
            Triple("mid", "u1", 2_000L),
            Triple("other", "u2", 3_000L)
        ).forEach { (id, user, created) ->
            // v13 has no column defaults (Room emits none), so updatedAt is supplied explicitly.
            db.execSQL(
                "INSERT INTO bookmarks (id, text, createdAt, userId, isOcrScheduled, isAnalyzed, " +
                    "referenceCount, isDeepAnalyzed, isFavorite, isSavedForLater, updatedAt) " +
                    "VALUES ('$id', 'body $id', $created, '$user', 0, 0, 1, 0, 0, 0, 77)"
            )
        }
        return helper
    }

    @Test
    fun `existing rows default to zero and the userId-savedAt index exists`() = runBlocking {
        val dbFile = freshDbFile("migration-13-14-test")
        val helper = openV13(dbFile)
        val db = helper.writableDatabase
        try {
            assertFalse(columnExists(db, "bookmarks", "savedAt"))

            MIGRATION_13_14.migrate(db)
            db.version = 14
            db.execSQL("DELETE FROM room_master_table")
            db.execSQL(
                "INSERT INTO room_master_table (identity_hash) VALUES ('${schema(14).getString("identityHash")}')"
            )

            assertTrue(columnExists(db, "bookmarks", "savedAt"))
            assertEquals("DEFAULT 0 must be declared by the migration", "0", defaultValueOf(db, "bookmarks", "savedAt"))
            // Every legacy row — both users — reads 0 ("predates the column"), not NULL, and keeps its data.
            db.query("SELECT id, text, createdAt, updatedAt, savedAt FROM bookmarks ORDER BY id").use { c ->
                val rows = mutableListOf<List<Any>>()
                while (c.moveToNext()) rows += listOf(c.getString(0), c.getString(1), c.getLong(2), c.getLong(3), c.getLong(4))
                assertEquals(
                    listOf(
                        listOf<Any>("mid", "body mid", 2_000L, 77L, 0L),
                        listOf<Any>("old", "body old", 1_000L, 77L, 0L),
                        listOf<Any>("other", "body other", 3_000L, 77L, 0L)
                    ),
                    rows
                )
            }
            assertEquals(listOf("userId", "savedAt"), indexColumns(db, "index_bookmarks_userId_savedAt"))

            // A row inserted without a savedAt (older code paths) also reads 0.
            db.execSQL(
                "INSERT INTO bookmarks (id, text, createdAt, userId, isOcrScheduled, isAnalyzed, " +
                    "referenceCount, isDeepAnalyzed, isFavorite, isSavedForLater, updatedAt) " +
                    "VALUES ('later', 'x', 4000, 'u1', 0, 0, 1, 0, 0, 0, 0)"
            )
            db.query("SELECT savedAt FROM bookmarks WHERE id = 'later'").use { c ->
                assertTrue(c.moveToFirst()); assertEquals(0L, c.getLong(0))
            }

            assertEquals(schema(14).getString("identityHash"), identityHash(db))
            assertEquals(14, db.version)
            validateSchemaMatches(db, schema(14))
        } finally {
            db.close()
            helper.close()
        }
    }

    @Test
    fun `Room opens the migrated file and legacy rows read back with savedAt zero`() = runBlocking {
        val dbFile = freshDbFile("migration-13-14-room")
        val helper = openV13(dbFile)
        helper.close() // release the raw connection before Room opens the same file

        val context = ApplicationProvider.getApplicationContext<Context>()
        // No fallbackToDestructiveMigration: a wrong schema/hash fails loudly instead of wiping rows.
        val room = Room.databaseBuilder(context, AppDatabase::class.java, dbFile.absolutePath)
            .addMigrations(MIGRATION_13_14)
            .allowMainThreadQueries()
            .build()
        try {
            val dao = room.bookmarkDao()
            val u1 = dao.getBookmarksByUserDirect("u1")
            assertEquals(setOf("old", "mid"), u1.map { it.id }.toSet())
            assertTrue("legacy rows keep savedAt = 0", u1.all { it.savedAt == 0L })
            assertEquals("other user's row untouched", 1, dao.getBookmarksByUserDirect("u2").size)

            dao.insertBookmarks(
                listOf(BookmarkEntity(id = "new", text = "t", createdAt = 500L, userId = "u1", savedAt = 9_999L))
            )
            assertEquals(9_999L, dao.getBookmarkById("new")!!.savedAt)
        } finally {
            room.close()
        }
    }
}
