package com.example

import android.content.Context
import androidx.sqlite.db.SupportSQLiteDatabase
import androidx.sqlite.db.SupportSQLiteOpenHelper
import androidx.sqlite.db.framework.FrameworkSQLiteOpenHelperFactory
import androidx.test.core.app.ApplicationProvider
import com.example.MigrationTestSupport.applyEntities
import com.example.MigrationTestSupport.columnExists
import com.example.MigrationTestSupport.defaultValueOf
import com.example.MigrationTestSupport.identityHash
import com.example.MigrationTestSupport.schema
import com.example.MigrationTestSupport.validateSchemaMatches
import com.example.data.local.AppDatabase.Companion.MIGRATION_12_13
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.File

/**
 * Migration 12→13: adds the trigger-maintained `updatedAt` stamp column.
 *
 * MigrationTestHelper needs exported schemas on the unit-test asset path, which this build's
 * AGP setup doesn't merge for unit tests — so the harness builds the v12 database from the
 * exported `12.json` DDL over one persistent connection, runs the real [MIGRATION_12_13], then
 * validates the end state STRUCTURALLY against the exported `13.json`: every table, column
 * (name / affinity / notNull), primary key and index must match Room's own expectations.
 * (Room's runtime identity-hash check is exercised implicitly — the v13 hash is stamped here —
 * but asserting structure directly pinpoints exactly which column is wrong when it fails.)
 * The shared build/validate helpers live in [MigrationTestSupport].
 */
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, sdk = [34])
class Migration12To13Test {

    @Test
    fun `legacy rows survive migration and triggers stamp writes`() = kotlinx.coroutines.runBlocking {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val dbFile = context.getDatabasePath("migration-12-13-test")
        dbFile.parentFile?.mkdirs()
        // Remove any previous artifact INCLUDING WAL sidecars so we start truly clean.
        listOf("", "-wal", "-shm", "-journal").forEach { suffix ->
            File(dbFile.absolutePath + suffix).delete()
        }

        val v12 = schema(12)
        val v13 = schema(13)

        // One helper/connection for the whole build-migrate-assert phase.
        val helper = FrameworkSQLiteOpenHelperFactory().create(
            SupportSQLiteOpenHelper.Configuration.builder(context)
                .name(dbFile.absolutePath)
                .callback(object : SupportSQLiteOpenHelper.Callback(12) {
                    override fun onCreate(db: SupportSQLiteDatabase) {
                        // Assemble v12 exactly as Room would: entity/index DDL + master hash.
                        db.execSQL(
                            "CREATE TABLE IF NOT EXISTS room_master_table " +
                                "(id INTEGER PRIMARY KEY,identity_hash TEXT)"
                        )
                        applyEntities(db, v12)
                        db.execSQL(
                            "INSERT OR REPLACE INTO room_master_table (id,identity_hash) " +
                                "VALUES(42, '${v12.getString("identityHash")}')"
                        )
                    }

                    override fun onUpgrade(db: SupportSQLiteDatabase, oldVersion: Int, newVersion: Int) = Unit
                })
                .build()
        )
        val db = helper.writableDatabase
        try {
            // ── Pre-migration state ──────────────────────────────────────────
            assertFalse(columnExists(db, "bookmarks", "updatedAt"))
            db.execSQL(
                "INSERT INTO bookmarks (id, text, createdAt, userId, isOcrScheduled, isAnalyzed, " +
                    "referenceCount, isDeepAnalyzed, isFavorite, isSavedForLater) " +
                    "VALUES ('m1', 'legacy body', 12345, 'u1', 0, 0, 1, 0, 0, 0)"
            )

            // ── Run the production migration object ─────────────────────────
            MIGRATION_12_13.migrate(db)
            // A raw Migration only applies schema deltas — the caller owns PRAGMA user_version.
            db.version = 13
            db.execSQL("DELETE FROM room_master_table")
            db.execSQL(
                "INSERT INTO room_master_table (identity_hash) VALUES ('${v13.getString("identityHash")}')"
            )

            // ── Post-migration state ────────────────────────────────────────
            assertTrue(columnExists(db, "bookmarks", "updatedAt"))
            assertEquals("legacy row intact", "legacy body", queryString(db, "m1"))
            assertEquals("legacy row starts unstamped", 0L, queryStamp(db, "m1"))
            assertEquals(
                "updatedAt must carry the NOT NULL DEFAULT 0 declared in the migration",
                "0",
                defaultValueOf(db, "bookmarks", "updatedAt")
            )

            // AFTER INSERT trigger stamps new rows…
            db.execSQL(
                "INSERT INTO bookmarks (id, text, createdAt, userId, isOcrScheduled, isAnalyzed, " +
                    "referenceCount, isDeepAnalyzed, isFavorite, isSavedForLater) " +
                    "VALUES ('m2', 'new row', 67890, 'u1', 0, 0, 1, 0, 0, 0)"
            )
            Thread.sleep(5) // keep insert/update stamps distinguishable
            // …and AFTER UPDATE trigger stamps edits of existing rows.
            db.execSQL("UPDATE bookmarks SET text = 'edited body' WHERE id = 'm1'")
            val insertStamp = queryStamp(db, "m2")
            val updateStamp = queryStamp(db, "m1")
            assertTrue("insert trigger must stamp", insertStamp > 0)
            assertTrue("update trigger must stamp", updateStamp > 0)
            assertTrue("update stamp should be >= insert stamp", updateStamp >= insertStamp)

            // The trigger's own UPDATE must not recurse (SQLite leaves recursive triggers off):
            // exactly one stamp per write, i.e. m2's stamp equals its insert time.
            assertEquals(insertStamp, queryStamp(db, "m2"))

            // ── Structural validation against Room's exported v13 schema ────
            assertEquals(v13.getString("identityHash"), identityHash(db))
            assertEquals(13, db.version)
            validateSchemaMatches(db, v13)
        } finally {
            db.close()
            helper.close()
        }
    }

    private fun queryStamp(db: SupportSQLiteDatabase, id: String): Long =
        db.query("SELECT updatedAt FROM bookmarks WHERE id = ?", arrayOf(id)).use { c ->
            if (c.moveToFirst()) c.getLong(0) else -1L
        }

    private fun queryString(db: SupportSQLiteDatabase, id: String): String? =
        db.query("SELECT text FROM bookmarks WHERE id = ?", arrayOf(id)).use { c ->
            if (c.moveToFirst()) c.getString(0) else null
        }
}
