package com.example

import android.content.Context
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.example.data.local.AppDatabase
import com.example.data.local.BookmarkEntity
import com.example.data.remote.FirebaseSyncManager
import com.example.data.remote.TokenStore
import com.example.data.remote.XAuthApi
import com.example.data.remote.XBookmarksApi
import com.example.data.repo.BookmarkRepositoryImpl
import com.example.domain.model.Bookmark
import com.squareup.moshi.Moshi
import com.squareup.moshi.kotlin.reflect.KotlinJsonAdapterFactory
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import retrofit2.Retrofit
import retrofit2.converter.moshi.MoshiConverterFactory

/**
 * Date-added (`savedAt` / `addedAt`) behaviour end to end: the domain fallback rule, the SQL
 * ordering every list query shares, the manual-reorder swap, and how the repository stamps rows
 * on manual add, X sync and Undo.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class BookmarkAddedAtTest {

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
            FirebaseSyncManager(context), retrofit.create(XAuthApi::class.java)
        )
    }

    @After
    fun teardown() {
        server.shutdown()
        db.close()
    }

    private fun entity(
        id: String, createdAt: Long, savedAt: Long = 0, user: String = uid,
        category: String? = null, text: String = "text $id"
    ) = BookmarkEntity(
        id = id, text = text, createdAt = createdAt, userId = user, savedAt = savedAt, category = category
    )

    // ── Domain fallback rule ─────────────────────────────────────────────────

    @Test
    fun `addedAt falls back to createdAt only when savedAt is zero`() {
        assertEquals(42L, Bookmark(id = "a", text = "t", createdAt = 42, userId = uid).addedAt)
        assertEquals(7L, Bookmark(id = "a", text = "t", createdAt = 42, userId = uid, savedAt = 7).addedAt)
        // An earlier savedAt than createdAt is legitimate (older tweet bookmarked later is the
        // opposite; a backdated import can be earlier) — non-zero always wins.
        assertEquals(1L, Bookmark(id = "a", text = "t", createdAt = 42, userId = uid, savedAt = 1).addedAt)
    }

    // ── One ordering across every list query ─────────────────────────────────

    @Test
    fun `every list query orders by addedAt with createdAt fallback`() = runBlocking {
        // addedAt: A=100 (fallback), B=500 (savedAt), C=300 (fallback), D=400 (savedAt older than its createdAt)
        db.bookmarkDao().insertBookmarks(
            listOf(
                entity("A", createdAt = 100, category = "ai"),
                entity("B", createdAt = 50, savedAt = 500, category = "ai"),
                entity("C", createdAt = 300, category = "ai"),
                entity("D", createdAt = 900, savedAt = 400, category = "ai"),
                entity("other-user", createdAt = 1, savedAt = 9_999, user = "u2", category = "ai")
            )
        )
        val dao = db.bookmarkDao()
        val expected = listOf("B", "D", "C", "A")

        assertEquals(expected, dao.getBookmarks(uid).first().map { it.id })
        assertEquals(expected, dao.getBookmarksByUserDirect(uid).map { it.id })
        assertEquals(expected, dao.byCategory(uid, "ai").first().map { it.id })
        assertEquals(expected, dao.search(uid, "text").first().map { it.id })
        assertEquals(expected, dao.getAllUnembedded(uid).map { it.id })
        assertEquals("other-user", dao.observeAll().first().first().id)
        assertEquals(expected, repo.searchBookmarks(uid, "").map { it.id })
    }

    @Test
    fun `all-zero savedAt orders exactly like createdAt did`() = runBlocking {
        db.bookmarkDao().insertBookmarks((1..50).map { entity("r$it", createdAt = it * 10L) })
        assertEquals(
            (50 downTo 1).map { "r$it" },
            db.bookmarkDao().getBookmarks(uid).first().map { it.id }
        )
    }

    @Test
    fun `oldest and newest savedAt ignore unset rows and other users`() = runBlocking {
        val dao = db.bookmarkDao()
        assertEquals(null, dao.oldestSavedAt(uid))
        assertEquals(null, dao.newestSavedAt(uid))

        dao.insertBookmarks(
            listOf(
                entity("zero", createdAt = 1),
                entity("lo", createdAt = 2, savedAt = 40),
                entity("hi", createdAt = 3, savedAt = 90),
                entity("other", createdAt = 4, savedAt = 5, user = "u2")
            )
        )
        assertEquals(40L, dao.oldestSavedAt(uid))
        assertEquals(90L, dao.newestSavedAt(uid))
    }

    // ── Manual reorder ───────────────────────────────────────────────────────

    @Test
    fun `swapAddedAt moves a row up even when one side has no savedAt, and leaves createdAt alone`() = runBlocking {
        db.bookmarkDao().insertBookmarks(
            listOf(entity("top", createdAt = 10, savedAt = 900), entity("mid", createdAt = 300), entity("low", createdAt = 100))
        )
        val before = repo.searchBookmarks(uid, "").associateBy { it.id }
        assertEquals(listOf("top", "mid", "low"), repo.searchBookmarks(uid, "").map { it.id })

        // Move "low" up above "mid" — the same call the view model makes.
        repo.swapAddedAt("low", before.getValue("low").addedAt, "mid", before.getValue("mid").addedAt)

        assertEquals(listOf("top", "low", "mid"), repo.searchBookmarks(uid, "").map { it.id })
        val after = repo.searchBookmarks(uid, "").associateBy { it.id }
        assertEquals("post time must not be rewritten by a reorder", 300L, after.getValue("mid").createdAt)
        assertEquals(100L, after.getValue("low").createdAt)
    }

    @Test
    fun `reordering a mixed list one step at a time follows the visible order`() = runBlocking {
        db.bookmarkDao().insertBookmarks(
            listOf(entity("a", createdAt = 400), entity("b", createdAt = 10, savedAt = 300), entity("c", createdAt = 200), entity("d", createdAt = 5, savedAt = 100))
        )
        // visible order: a(400) b(300) c(200) d(100). Bubble "d" to the top.
        repeat(3) {
            val list = repo.searchBookmarks(uid, "")
            val i = list.indexOfFirst { it.id == "d" }
            val upper = list[i - 1]
            repo.swapAddedAt("d", list[i].addedAt, upper.id, upper.addedAt)
        }
        assertEquals(listOf("d", "a", "b", "c"), repo.searchBookmarks(uid, "").map { it.id })
    }

    // ── Repository stamping ──────────────────────────────────────────────────

    @Test
    fun `a manually added bookmark is stamped with its creation time`() = runBlocking {
        val before = System.currentTimeMillis()
        val added = repo.addBookmark(uid, "https://example.com note").getOrThrow()
        val stored = db.bookmarkDao().getBookmarkById(added.id)!!
        assertTrue(stored.savedAt >= before)
        assertEquals(stored.createdAt, stored.savedAt)
        assertEquals(stored.savedAt, added.savedAt)
    }

    @Test
    fun `undo restores a bookmark with its original savedAt`() = runBlocking {
        val original = Bookmark(id = "r", text = "t", createdAt = 10, userId = uid, savedAt = 777)
        repo.restoreBookmarks(listOf(original))
        assertEquals(777L, db.bookmarkDao().getBookmarkById("r")!!.savedAt)
    }

    @Test
    fun `X sync stamps new rows in X bookmark order not tweet time`() = runBlocking {
        // X returns most-recently-bookmarked first; the first-listed tweet is the OLDEST post.
        server.enqueue(
            MockResponse().setBody(
                """{"data":[
                    {"id":"x1","text":"one","created_at":"2020-01-01T00:00:00.000Z"},
                    {"id":"x2","text":"two","created_at":"2024-01-01T00:00:00.000Z"},
                    {"id":"x3","text":"three","created_at":"2022-01-01T00:00:00.000Z"}
                ],"meta":{}}"""
            )
        )
        assertTrue(repo.syncBookmarks(uid, fetchNextPage = false).isSuccess)

        val saved = listOf("x1", "x2", "x3").map { db.bookmarkDao().getBookmarkById(it)!!.savedAt }
        assertTrue("all stamped non-zero", saved.all { it > 0 })
        assertTrue("x1 > x2 > x3 (bookmark order)", saved[0] > saved[1] && saved[1] > saved[2])
        assertEquals(
            "library shows bookmark order, not tweet order",
            listOf("x1", "x2", "x3"), repo.searchBookmarks(uid, "").map { it.id }
        )
    }

    @Test
    fun `a second page continues below the first and a re-sync keeps every savedAt`() = runBlocking {
        server.enqueue(MockResponse().setBody("""{"data":[{"id":"p1","text":"a"},{"id":"p2","text":"b"}],"meta":{"next_token":"T2"}}"""))
        server.enqueue(MockResponse().setBody("""{"data":[{"id":"p3","text":"c"}],"meta":{}}"""))
        assertTrue(repo.syncBookmarks(uid, fetchNextPage = false).isSuccess)

        val first = listOf("p1", "p2", "p3").associateWith { db.bookmarkDao().getBookmarkById(it)!!.savedAt }
        assertTrue(first.getValue("p1") > first.getValue("p2"))
        assertTrue("page 2 sits below page 1", first.getValue("p2") > first.getValue("p3"))

        // The same bookmarks again (plus a brand-new one at the top).
        server.enqueue(MockResponse().setBody("""{"data":[{"id":"fresh","text":"n"},{"id":"p1","text":"a"},{"id":"p2","text":"b"},{"id":"p3","text":"c"}],"meta":{}}"""))
        assertTrue(repo.syncBookmarks(uid, fetchNextPage = false).isSuccess)

        listOf("p1", "p2", "p3").forEach { id ->
            assertEquals("existing $id keeps its savedAt", first.getValue(id), db.bookmarkDao().getBookmarkById(id)!!.savedAt)
        }
        assertTrue(db.bookmarkDao().getBookmarkById("fresh")!!.savedAt > 0)
    }

    @Test
    fun `a legacy row with savedAt zero stays zero after X sync`() = runBlocking {
        db.bookmarkDao().insertBookmarks(listOf(entity("legacy", createdAt = 123)))
        server.enqueue(MockResponse().setBody("""{"data":[{"id":"legacy","text":"t"}],"meta":{}}"""))
        assertTrue(repo.syncBookmarks(uid, fetchNextPage = false).isSuccess)
        assertEquals(0L, db.bookmarkDao().getBookmarkById("legacy")!!.savedAt)
    }
}
