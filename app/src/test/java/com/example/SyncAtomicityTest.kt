package com.example

import android.content.Context
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.example.data.local.AppDatabase
import com.example.data.local.BookmarkDao
import com.example.data.local.BookmarkEntity
import com.example.data.remote.BookmarkCloudMirror
import com.example.data.remote.CloudPullSnapshot
import com.example.data.remote.TokenStore
import com.example.data.remote.XAuthApi
import com.example.data.remote.XBookmarksApi
import com.example.data.repo.BookmarkRepositoryImpl
import com.example.data.repo.SyncInProgressException
import com.example.domain.model.Bookmark
import com.squareup.moshi.Moshi
import com.squareup.moshi.kotlin.reflect.KotlinJsonAdapterFactory
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import retrofit2.Retrofit
import retrofit2.converter.moshi.MoshiConverterFactory
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * A sync reads the stored rows, merges the fresh page into them, and writes the result back. When
 * those three steps were separate statements, an edit made between the read and the write (a
 * favourite toggle, a note) was overwritten with the stale copy the merge started from. They now
 * run in one Room transaction, and only one sync runs at a time.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class SyncAtomicityTest {

    private val mirror = object : BookmarkCloudMirror {
        override suspend fun pushBookmark(userId: String, bookmark: Bookmark) = Unit
        override suspend fun pushBookmarks(userId: String, bookmarks: List<Bookmark>) = Unit
        override suspend fun pullBookmarks(userId: String) = CloudPullSnapshot(emptyList(), emptyMap())
        override suspend fun deleteBookmarks(ids: List<String>) = Unit
    }

    private val uid = "u1"
    private lateinit var server: MockWebServer
    private lateinit var db: AppDatabase
    private lateinit var retrofit: Retrofit
    private lateinit var tokenStore: TokenStore

    @Before
    fun setup() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        server = MockWebServer().also { it.start() }
        val moshi = Moshi.Builder().addLast(KotlinJsonAdapterFactory()).build()
        retrofit = Retrofit.Builder().baseUrl(server.url("/"))
            .addConverterFactory(MoshiConverterFactory.create(moshi)).build()
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java).allowMainThreadQueries().build()
        tokenStore = TokenStore(context)
        runBlocking {
            tokenStore.clear()
            tokenStore.saveTokens("acc", "ref", uid)
        }
    }

    @After
    fun teardown() {
        server.shutdown()
        db.close()
    }

    private fun repo(dao: BookmarkDao = db.bookmarkDao()) = BookmarkRepositoryImpl(
        retrofit.create(XBookmarksApi::class.java), dao, db.spaceDao(), tokenStore, mirror,
        retrofit.create(XAuthApi::class.java)
    )

    private fun row(id: String) = BookmarkEntity(id = id, text = "t $id", createdAt = 1_000L, userId = uid)

    // ── read -> merge -> write is one transaction ────────────────────────────

    @Test
    fun `an edit made between the sync's read and its write is not overwritten`() = runBlocking {
        db.bookmarkDao().insertBookmarks(listOf(row("1")))
        server.enqueue(MockResponse().setBody("""{"data":[{"id":"1","text":"t 1"}],"meta":{}}"""))

        val readDone = CountDownLatch(1)
        val toggleDone = CountDownLatch(1)
        // Pauses the sync between its read of the stored rows and its write, exactly where the old
        // code was exposed (the savedAt anchor lookups happen after the read and before the insert).
        val gated = object : BookmarkDao by db.bookmarkDao() {
            override suspend fun oldestSavedAt(userId: String): Long? {
                readDone.countDown()
                // Not an assertion: with a transaction the toggle is held back until the sync
                // commits, so this wait simply times out; without one the toggle lands right here.
                toggleDone.await(1_500, TimeUnit.MILLISECONDS)
                return db.bookmarkDao().oldestSavedAt(userId)
            }
        }
        val repository = repo(gated)
        try {
            val sync = async(Dispatchers.IO) { repository.syncBookmarks(uid, fetchNextPage = false) }
            val toggle = launch(Dispatchers.IO) {
                readDone.await(10, TimeUnit.SECONDS)
                db.bookmarkDao().updateFavorite("1", true)
                toggleDone.countDown()
            }
            assertTrue(withTimeout(30_000) { sync.await() }.isSuccess)
            toggle.join()

            assertTrue("the favourite toggle must survive the sync", db.bookmarkDao().getBookmarkById("1")!!.isFavorite)
        } finally {
            repository.close()
        }
    }

    @Test
    fun `upsertMerged hands the merge the stored rows and writes its result in one transaction`() = runBlocking {
        db.bookmarkDao().insertBookmarks(listOf(row("a"), row("b")))
        val seen = mutableListOf<String>()

        val merged = db.bookmarkDao().upsertMerged(listOf("a", "b", "missing")) { existing ->
            seen += existing.map { it.id }.sorted()
            existing.map { it.copy(notes = "merged ${it.id}") }
        }

        assertEquals(listOf("a", "b"), seen)
        assertEquals(2, merged.size)
        assertEquals("merged a", db.bookmarkDao().getBookmarkById("a")!!.notes)
        assertEquals("merged b", db.bookmarkDao().getBookmarkById("b")!!.notes)
    }

    @Test
    fun `a failing merge writes nothing`() = runBlocking {
        db.bookmarkDao().insertBookmarks(listOf(row("a")))

        val failure = runCatching {
            db.bookmarkDao().upsertMerged(listOf("a")) { _ -> error("merge blew up") }
        }.exceptionOrNull()

        assertTrue(failure is IllegalStateException)
        assertEquals(null, db.bookmarkDao().getBookmarkById("a")!!.notes)
    }

    @Test
    fun `upsertMerged reads more ids than one SQLite statement can bind`() = runBlocking {
        val rows = (0 until 1_300).map { row("r$it") }
        db.bookmarkDao().insertBookmarks(rows)

        val merged = db.bookmarkDao().upsertMerged(rows.map { it.id }) { existing ->
            existing.map { it.copy(notes = "n") }
        }

        assertEquals(1_300, merged.size)
        assertEquals(1_300, db.bookmarkDao().getBookmarksByUserDirect(uid).count { it.notes == "n" })
    }

    @Test
    fun `an empty page needs no transaction work and is a success`() = runBlocking {
        server.enqueue(MockResponse().setBody("""{"data":[],"meta":{}}"""))
        val repository = repo()
        try {
            assertTrue(repository.syncBookmarks(uid, fetchNextPage = false).isSuccess)
            assertTrue(db.bookmarkDao().getBookmarksByUserDirect(uid).isEmpty())
        } finally {
            repository.close()
        }
    }

    // ── single flight ────────────────────────────────────────────────────────

    @Test
    fun `a sync that starts while another is running is rejected, not run in parallel`() = runBlocking {
        server.enqueue(
            MockResponse()
                .setBody("""{"data":[{"id":"1","text":"t"}],"meta":{}}""")
                .setBodyDelay(1_200, TimeUnit.MILLISECONDS)
        )
        val repository = repo()
        try {
            val first = async(Dispatchers.IO) { repository.syncBookmarks(uid, fetchNextPage = false) }
            // Wait until the first sync's request reached the server, i.e. it is in flight.
            server.takeRequest(10, TimeUnit.SECONDS)

            val second = repository.syncBookmarks(uid, fetchNextPage = false)

            assertTrue(second.isFailure)
            assertTrue(second.exceptionOrNull() is SyncInProgressException)
            assertTrue(first.await().isSuccess)
            assertEquals("the rejected sync made no request", 1, server.requestCount)
            assertEquals(1, db.bookmarkDao().getBookmarksByUserDirect(uid).size)
        } finally {
            repository.close()
        }
    }

    @Test
    fun `the guard is released after a sync, whether it succeeded or failed`() = runBlocking {
        val repository = repo()
        try {
            server.enqueue(MockResponse().setResponseCode(500))
            assertTrue(repository.syncBookmarks(uid, fetchNextPage = false).isFailure)

            server.enqueue(MockResponse().setBody("""{"data":[{"id":"1","text":"t"}],"meta":{}}"""))
            assertTrue("a failed sync must not wedge the next one", repository.syncBookmarks(uid, fetchNextPage = false).isSuccess)
            server.enqueue(MockResponse().setBody("""{"data":[],"meta":{}}"""))
            assertTrue(repository.syncBookmarks(uid, fetchNextPage = false).isSuccess)
        } finally {
            repository.close()
        }
    }

    @Test
    fun `the guard is released when the running sync is cancelled`() = runBlocking {
        server.enqueue(
            MockResponse()
                .setBody("""{"data":[{"id":"1","text":"t"}],"meta":{}}""")
                .setBodyDelay(2, TimeUnit.SECONDS)
        )
        val repository = repo()
        try {
            val first = async(Dispatchers.IO) { repository.syncBookmarks(uid, fetchNextPage = false) }
            server.takeRequest(10, TimeUnit.SECONDS)
            first.cancel()
            first.join()

            server.enqueue(MockResponse().setBody("""{"data":[{"id":"2","text":"t"}],"meta":{}}"""))
            val next = repository.syncBookmarks(uid, fetchNextPage = false)

            assertFalse("the guard must be free after a cancellation: ${next.exceptionOrNull()}", next.exceptionOrNull() is SyncInProgressException)
        } finally {
            repository.close()
        }
    }
}
