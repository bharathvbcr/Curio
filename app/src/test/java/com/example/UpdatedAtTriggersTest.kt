package com.example

import android.content.Context
import androidx.room.Room
import androidx.sqlite.db.SupportSQLiteDatabase
import androidx.sqlite.db.SupportSQLiteOpenHelper
import androidx.sqlite.db.framework.FrameworkSQLiteOpenHelperFactory
import androidx.test.core.app.ApplicationProvider
import com.example.data.local.AppDatabase
import com.example.data.local.BookmarkEntity
import com.example.data.remote.BookmarkCloudMirror
import com.example.data.remote.CloudPullSnapshot
import com.example.data.remote.TokenStore
import com.example.data.remote.XAuthApi
import com.example.data.remote.XBookmarksApi
import com.example.data.repo.BookmarkRepositoryImpl
import com.example.domain.model.Bookmark
import com.squareup.moshi.Moshi
import com.squareup.moshi.kotlin.reflect.KotlinJsonAdapterFactory
import kotlinx.coroutines.runBlocking
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import retrofit2.Retrofit
import retrofit2.converter.moshi.MoshiConverterFactory
import java.io.File

/**
 * `updatedAt` is the last-local-write stamp the cloud last-writer-wins comparison reads. It is
 * maintained by table triggers, which used to exist only on databases upgraded through
 * MIGRATION_12_13 — a fresh install (Room creates the schema, never the triggers) and every
 * stamp-dependent comparison on it silently saw 0. The triggers now come from the production
 * builder configuration ([AppDatabase.configure]): `onCreate` for fresh installs, `onOpen` to
 * repair files created without them.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class UpdatedAtTriggersTest {

    private val context: Context = ApplicationProvider.getApplicationContext()
    private val opened = mutableListOf<AppDatabase>()
    private val server = MockWebServer()

    @Before
    fun setup() {
        server.start()
    }

    @After
    fun teardown() {
        opened.forEach { it.close() }
        server.shutdown()
    }

    /** An in-memory database built the way production builds it. */
    private fun freshDb(): AppDatabase =
        AppDatabase.configure(Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java))
            .allowMainThreadQueries().build().also { opened += it }

    private fun fileDb(name: String, production: Boolean): AppDatabase {
        val builder = Room.databaseBuilder(context, AppDatabase::class.java, context.getDatabasePath(name).absolutePath)
            .allowMainThreadQueries()
        return (if (production) AppDatabase.configure(builder) else builder).build().also { opened += it }
    }

    private fun entity(id: String, userId: String = "u", updatedAt: Long = 0) =
        BookmarkEntity(id = id, text = "t $id", createdAt = 1_000L, userId = userId, updatedAt = updatedAt)

    private fun stamp(db: AppDatabase, id: String): Long =
        runBlocking { db.bookmarkDao().getBookmarkById(id) }!!.updatedAt

    private fun embeddingOf(db: AppDatabase, id: String): ByteArray? =
        runBlocking { db.bookmarkDao().getIdsAndEmbeddings("u") }.firstOrNull { it.id == id }?.embedding

    @Test
    fun `an insert into a fresh production database is stamped`() {
        val db = freshDb()
        val before = System.currentTimeMillis()
        runBlocking { db.bookmarkDao().insertBookmarks(listOf(entity("a"))) }

        val stamped = stamp(db, "a")
        assertTrue("fresh install must stamp inserts (was $stamped)", stamped >= before - 1_000)
    }

    @Test
    fun `an update advances the stamp`() {
        val db = freshDb()
        runBlocking { db.bookmarkDao().insertBookmarks(listOf(entity("a"))) }
        val first = stamp(db, "a")
        Thread.sleep(25)

        runBlocking { db.bookmarkDao().updateFavorite("a", true) }

        assertTrue("update must restamp (first=$first, now=${stamp(db, "a")})", stamp(db, "a") > first)
    }

    @Test
    fun `an upsert over an existing row restamps it`() {
        val db = freshDb()
        runBlocking { db.bookmarkDao().insertBookmarks(listOf(entity("a"))) }
        val first = stamp(db, "a")
        Thread.sleep(25)

        runBlocking { db.bookmarkDao().insertBookmarks(listOf(entity("a").copy(text = "changed"))) }

        assertTrue(stamp(db, "a") > first)
    }

    @Test
    fun `a fold restamps the keeper`() {
        val db = freshDb()
        val mirror = object : BookmarkCloudMirror {
            override suspend fun pushBookmark(userId: String, bookmark: Bookmark) = Unit
            override suspend fun pushBookmarks(userId: String, bookmarks: List<Bookmark>) = Unit
            override suspend fun pullBookmarks(userId: String) = CloudPullSnapshot(emptyList(), emptyMap())
            override suspend fun deleteBookmarks(ids: List<String>) = Unit
        }
        val retrofit = retrofit()
        val repo = BookmarkRepositoryImpl(
            retrofit.create(XBookmarksApi::class.java), db.bookmarkDao(), db.spaceDao(),
            TokenStore(context), mirror, retrofit.create(XAuthApi::class.java)
        )
        try {
            runBlocking {
                db.bookmarkDao().insertBookmarks(
                    listOf(
                        entity("keep").copy(sourceType = "ARXIV", sourceId = "S", createdAt = 10),
                        entity("drop").copy(sourceType = "ARXIV", sourceId = "S", createdAt = 20, isFavorite = true)
                    )
                )
            }
            val first = stamp(db, "keep")
            Thread.sleep(25)

            assertEquals(1, runBlocking { repo.deduplicateBySource("u") })

            assertTrue("merged keeper must be restamped", stamp(db, "keep") > first)
        } finally {
            repo.close()
        }
    }

    @Test
    fun `reopening a file created without the triggers repairs it`() {
        val name = "updated-at-repair.db"
        context.getDatabasePath(name).parentFile?.mkdirs()
        listOf("", "-wal", "-shm", "-journal").forEach { File(context.getDatabasePath(name).absolutePath + it).delete() }

        // A file as an earlier build wrote it: Room's schema, no triggers.
        val legacy = fileDb(name, production = false)
        runBlocking { legacy.bookmarkDao().insertBookmarks(listOf(entity("old"))) }
        assertEquals("without triggers nothing stamps", 0L, stamp(legacy, "old"))
        legacy.close()

        val repaired = fileDb(name, production = true)
        runBlocking { repaired.bookmarkDao().insertBookmarks(listOf(entity("new"))) }
        assertTrue("onOpen must install the triggers", stamp(repaired, "new") > 0L)
        Thread.sleep(25)
        runBlocking { repaired.bookmarkDao().updateFavorite("old", true) }
        assertTrue("and they stamp updates to rows that already existed", stamp(repaired, "old") > 0L)
        repaired.close()

        // Opening again over the existing triggers is a no-op, not an error.
        val reopened = fileDb(name, production = true)
        runBlocking { reopened.bookmarkDao().insertBookmarks(listOf(entity("again"))) }
        assertTrue(stamp(reopened, "again") > 0L)
    }

    @Test
    fun `the trigger set is exactly the two stamp triggers`() {
        assertEquals(
            listOf("bookmarks_stamp_unstamped_insert", "bookmarks_stamp_updated_at_update"),
            bookmarkTriggers(freshDb())
        )
    }

    private fun bookmarkTriggers(db: AppDatabase): List<String> {
        val names = mutableListOf<String>()
        db.openHelper.writableDatabase.query(
            "SELECT name FROM sqlite_master WHERE type = 'trigger' AND tbl_name = 'bookmarks' ORDER BY name"
        ).use { while (it.moveToNext()) names += it.getString(0) }
        return names
    }

    @Test
    fun `Room runs with recursive triggers on and one write stamps exactly once`() {
        val db = freshDb()
        db.openHelper.writableDatabase.query("PRAGMA recursive_triggers").use {
            it.moveToFirst()
            assertEquals("the premise: Room's InvalidationTracker turns recursive triggers on", 1, it.getInt(0))
        }
        runBlocking { db.bookmarkDao().insertBookmarks(listOf(entity("a"))) }
        // Would throw "too many levels of trigger recursion" if a trigger re-fired itself unguarded.
        runBlocking { db.bookmarkDao().updateNotes("a", "n") }
        assertTrue(stamp(db, "a") > 0)
    }

    @Test
    fun `back-to-back writes yield strictly increasing stamps`() {
        val db = freshDb()
        runBlocking { db.bookmarkDao().insertBookmarks(listOf(entity("a"))) }
        val stamps = mutableListOf(stamp(db, "a"))
        repeat(50) { i ->
            runBlocking { db.bookmarkDao().updateNotes("a", "n$i") }
            stamps += stamp(db, "a")
        }
        stamps.zipWithNext().forEachIndexed { i, (earlier, later) ->
            assertTrue("write $i: $later must exceed $earlier", later > earlier)
        }
    }

    @Test
    fun `a legacy self-recursing trigger set is replaced on open`() {
        val name = "updated-at-legacy.db"
        context.getDatabasePath(name).parentFile?.mkdirs()
        listOf("", "-wal", "-shm", "-journal").forEach { File(context.getDatabasePath(name).absolutePath + it).delete() }

        // The triggers as MIGRATION_12_13 used to install them, on a database Room manages.
        val legacy = fileDb(name, production = false)
        val raw = legacy.openHelper.writableDatabase
        listOf("update" to "UPDATE", "insert" to "INSERT").forEach { (suffix, event) ->
            raw.execSQL(
                "CREATE TRIGGER bookmarks_touch_updated_at_$suffix AFTER $event ON bookmarks BEGIN " +
                    "UPDATE bookmarks SET updatedAt = CAST((julianday('now') - 2440587.5) * 86400000 AS INTEGER) " +
                    "WHERE id = NEW.id; END"
            )
        }
        val failure = runCatching { runBlocking { legacy.bookmarkDao().insertBookmarks(listOf(entity("x"))) } }
            .exceptionOrNull()
        assertTrue("the shipped triggers recursed under Room: $failure", failure?.message?.contains("recursion") == true)
        legacy.close()

        val repaired = fileDb(name, production = true)
        assertEquals(
            listOf("bookmarks_stamp_unstamped_insert", "bookmarks_stamp_updated_at_update"),
            bookmarkTriggers(repaired)
        )
        runBlocking { repaired.bookmarkDao().insertBookmarks(listOf(entity("x"))) }
        assertTrue(stamp(repaired, "x") > 0L)
    }

    @Test
    fun `the earlier unconditional insert trigger is replaced on open`() {
        val name = "updated-at-unconditional-insert.db"
        context.getDatabasePath(name).parentFile?.mkdirs()
        listOf("", "-wal", "-shm", "-journal").forEach { File(context.getDatabasePath(name).absolutePath + it).delete() }

        // The trigger set as the previous build installed it: the insert trigger stamps every insert.
        val previous = fileDb(name, production = false)
        val raw = previous.openHelper.writableDatabase
        raw.execSQL(
            "CREATE TRIGGER bookmarks_stamp_updated_at_insert AFTER INSERT ON bookmarks BEGIN " +
                "UPDATE bookmarks SET updatedAt = CAST((julianday('now') - 2440587.5) * 86400000 AS INTEGER) " +
                "WHERE id = NEW.id; END"
        )
        runBlocking { previous.bookmarkDao().insertBookmarks(listOf(entity("a", updatedAt = 777L))) }
        assertTrue("the premise: the old trigger overwrote the carried stamp", stamp(previous, "a") != 777L)
        previous.close()

        val repaired = fileDb(name, production = true)
        assertEquals(
            listOf("bookmarks_stamp_unstamped_insert", "bookmarks_stamp_updated_at_update"),
            bookmarkTriggers(repaired)
        )
        runBlocking { repaired.bookmarkDao().insertBookmarks(listOf(entity("b", updatedAt = 777L))) }
        assertEquals(777L, stamp(repaired, "b"))
    }

    @Test
    fun `a v12 database upgraded by Room with the production config stamps writes`() {
        val name = "updated-at-v12-upgrade.db"
        val file = context.getDatabasePath(name)
        file.parentFile?.mkdirs()
        listOf("", "-wal", "-shm", "-journal").forEach { File(file.absolutePath + it).delete() }

        val v12 = MigrationTestSupport.schema(12)
        val helper = FrameworkSQLiteOpenHelperFactory().create(
            SupportSQLiteOpenHelper.Configuration.builder(context)
                .name(file.absolutePath)
                .callback(object : SupportSQLiteOpenHelper.Callback(12) {
                    override fun onCreate(db: SupportSQLiteDatabase) {
                        db.execSQL("CREATE TABLE IF NOT EXISTS room_master_table (id INTEGER PRIMARY KEY,identity_hash TEXT)")
                        MigrationTestSupport.applyEntities(db, v12)
                        db.execSQL(
                            "INSERT OR REPLACE INTO room_master_table (id,identity_hash) " +
                                "VALUES(42, '${v12.getString("identityHash")}')"
                        )
                        db.execSQL(
                            "INSERT INTO bookmarks (id, text, createdAt, userId, isOcrScheduled, isAnalyzed, " +
                                "referenceCount, isDeepAnalyzed, isFavorite, isSavedForLater) " +
                                "VALUES ('legacy', 'old row', 1000, 'u', 0, 0, 1, 0, 0, 0)"
                        )
                    }

                    override fun onUpgrade(db: SupportSQLiteDatabase, oldVersion: Int, newVersion: Int) = Unit
                })
                .build()
        )
        helper.writableDatabase
        helper.close()

        val db = fileDb(name, production = true)
        assertEquals("legacy rows start unstamped", 0L, stamp(db, "legacy"))
        runBlocking { db.bookmarkDao().insertBookmarks(listOf(entity("fresh"))) }
        assertTrue(stamp(db, "fresh") > 0L)
        runBlocking { db.bookmarkDao().updateFavorite("legacy", true) }
        assertTrue("an edit to a pre-upgrade row stamps it", stamp(db, "legacy") > 0L)
    }

    // ── X-sync merge keeps the stored stamp ──────────────────────────────────

    private fun retrofit(): Retrofit {
        val moshi = Moshi.Builder().addLast(KotlinJsonAdapterFactory()).build()
        return Retrofit.Builder()
            .baseUrl(server.url("/"))
            .addConverterFactory(MoshiConverterFactory.create(moshi))
            .build()
    }

    @Test
    fun `an X sync over an existing row carries its stored stamp`() {
        // Triggers ON (the production configuration): a trigger-free database would pass this
        // whatever the merge did, because nothing would ever restamp the row.
        val db = freshDb()
        val tokenStore = TokenStore(context)
        runBlocking { tokenStore.saveTokens(accessToken = "acc", refreshToken = "ref", userId = "u") }
        val mirror = object : BookmarkCloudMirror {
            override suspend fun pushBookmark(userId: String, bookmark: Bookmark) = Unit
            override suspend fun pushBookmarks(userId: String, bookmarks: List<Bookmark>) = Unit
            override suspend fun pullBookmarks(userId: String) = CloudPullSnapshot(emptyList(), emptyMap())
            override suspend fun deleteBookmarks(ids: List<String>) = Unit
        }
        val retrofit = retrofit()
        val repo = BookmarkRepositoryImpl(
            retrofit.create(XBookmarksApi::class.java), db.bookmarkDao(), db.spaceDao(),
            tokenStore, mirror, retrofit.create(XAuthApi::class.java)
        )
        try {
            val vector = byteArrayOf(9, 8, 7, 6)
            runBlocking {
                db.bookmarkDao().insertBookmarks(listOf(entity("1", updatedAt = 777L)))
                db.bookmarkDao().updateEmbedding("1", vector)
            }
            server.enqueue(
                MockResponse().setBody("""{"data":[{"id":"1","text":"t 1","created_at":"2024-01-01T00:00:00.000Z"}],"meta":{}}""")
            )

            assertTrue(runBlocking { repo.syncBookmarks("u", fetchNextPage = false) }.isSuccess)

            assertEquals(777L, stamp(db, "1"))
            assertTrue(embeddingOf(db, "1")!!.contentEquals(vector))
        } finally {
            repo.close()
        }
    }

    @Test
    fun `an X sync that replaces the post text drops the embedding and the analysis`() {
        val db = freshDb()
        val tokenStore = TokenStore(context)
        runBlocking { tokenStore.saveTokens(accessToken = "acc", refreshToken = "ref", userId = "u") }
        val mirror = object : BookmarkCloudMirror {
            override suspend fun pushBookmark(userId: String, bookmark: Bookmark) = Unit
            override suspend fun pushBookmarks(userId: String, bookmarks: List<Bookmark>) = Unit
            override suspend fun pullBookmarks(userId: String) = CloudPullSnapshot(emptyList(), emptyMap())
            override suspend fun deleteBookmarks(ids: List<String>) = Unit
        }
        val retrofit = retrofit()
        val repo = BookmarkRepositoryImpl(
            retrofit.create(XBookmarksApi::class.java), db.bookmarkDao(), db.spaceDao(),
            tokenStore, mirror, retrofit.create(XAuthApi::class.java)
        )
        try {
            runBlocking {
                db.bookmarkDao().insertBookmarks(
                    listOf(
                        entity("1", updatedAt = 1000L).copy(
                            text = "old body",
                            summary = "old summary",
                            isAnalyzed = true,
                            isFavorite = true,
                            notes = "keep me"
                        )
                    )
                )
                db.bookmarkDao().updateEmbedding("1", byteArrayOf(1, 2, 3, 4))
            }
            server.enqueue(
                MockResponse().setBody("""{"data":[{"id":"1","text":"new body","created_at":"2024-01-01T00:00:00.000Z"}],"meta":{}}""")
            )

            var invalidations = 0
            repo.addEmbeddingInvalidationListener { invalidations++ }
            assertTrue(runBlocking { repo.syncBookmarks("u", fetchNextPage = false) }.isSuccess)

            val row = runBlocking { db.bookmarkDao().getBookmarkById("1") }!!
            assertEquals("new body", row.text)
            assertNull(embeddingOf(db, "1"))
            assertEquals("cached vectors must be dropped with the stored one", 1, invalidations)
            assertNull(row.summary)
            assertFalse(row.isAnalyzed)
            assertTrue("a replaced body must move the stamp off 1000 (was ${row.updatedAt})", row.updatedAt != 1000L)
            assertEquals("keep me", row.notes)
            assertTrue(row.isFavorite)
        } finally {
            repo.close()
        }
    }

    @Test
    fun `an X sync that replaces the post text stores a stamp of at least 1001`() {
        val db = freshDb()
        val tokenStore = TokenStore(context)
        runBlocking { tokenStore.saveTokens(accessToken = "acc", refreshToken = "ref", userId = "u") }
        val mirror = object : BookmarkCloudMirror {
            override suspend fun pushBookmark(userId: String, bookmark: Bookmark) = Unit
            override suspend fun pushBookmarks(userId: String, bookmarks: List<Bookmark>) = Unit
            override suspend fun pullBookmarks(userId: String) = CloudPullSnapshot(emptyList(), emptyMap())
            override suspend fun deleteBookmarks(ids: List<String>) = Unit
        }
        val retrofit = retrofit()
        val repo = BookmarkRepositoryImpl(
            retrofit.create(XBookmarksApi::class.java), db.bookmarkDao(), db.spaceDao(),
            tokenStore, mirror, retrofit.create(XAuthApi::class.java)
        )
        try {
            runBlocking {
                db.bookmarkDao().insertBookmarks(
                    listOf(
                        entity("1", updatedAt = 1000L).copy(
                            text = "old body",
                            summary = "old summary",
                            isAnalyzed = true,
                            isFavorite = true,
                            notes = "keep me"
                        )
                    )
                )
                db.bookmarkDao().updateEmbedding("1", byteArrayOf(1, 2, 3, 4))
            }
            server.enqueue(
                MockResponse().setBody("""{"data":[{"id":"1","text":"new body","created_at":"2024-01-01T00:00:00.000Z"}],"meta":{}}""")
            )

            assertTrue(runBlocking { repo.syncBookmarks("u", fetchNextPage = false) }.isSuccess)

            val row = runBlocking { db.bookmarkDao().getBookmarkById("1") }!!
            assertEquals("new body", row.text)
            assertNull(embeddingOf(db, "1"))
            assertNull(row.summary)
            assertFalse(row.isAnalyzed)
            assertTrue(
                "a replaced body must store updatedAt >= 1001 (was ${row.updatedAt})",
                row.updatedAt >= 1001L
            )
            assertEquals("keep me", row.notes)
            assertTrue(row.isFavorite)
        } finally {
            repo.close()
        }
    }

    @Test
    fun `a throw from the merge writes nothing and keeps the embedding`() {
        val db = freshDb()
        val vector = byteArrayOf(1, 2, 3, 4)
        runBlocking {
            db.bookmarkDao().insertBookmarks(
                listOf(
                    entity("1", updatedAt = 1000L).copy(
                        text = "old body",
                        summary = "old summary",
                        isAnalyzed = true
                    )
                )
            )
            db.bookmarkDao().updateEmbedding("1", vector)
        }
        val failure = runCatching {
            runBlocking {
                db.bookmarkDao().upsertMerged(listOf("1", "2")) {
                    throw IllegalStateException("merge failed")
                }
            }
        }.exceptionOrNull()
        assertNotNull("the merge throw must reach the caller", failure)
        val row = runBlocking { db.bookmarkDao().getBookmarkById("1") }!!
        assertEquals("old body", row.text)
        assertEquals("old summary", row.summary)
        assertTrue(row.isAnalyzed)
        assertTrue(embeddingOf(db, "1")!!.contentEquals(vector))
        assertEquals(1000L, row.updatedAt)
        assertNull(runBlocking { db.bookmarkDao().getBookmarkById("2") })
    }
}
