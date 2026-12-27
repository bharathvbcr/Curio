package com.example

import android.content.Context
import androidx.room.Room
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
import com.example.domain.model.SourceType
import com.squareup.moshi.Moshi
import com.squareup.moshi.kotlin.reflect.KotlinJsonAdapterFactory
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
 * Last-writer-wins stamp semantics, run against a database built exactly as production builds it
 * ([AppDatabase.configure], `updatedAt` triggers ON). A trigger-free database cannot show these
 * properties: with no trigger nothing ever restamps a row, so "the cloud stamp survives the write"
 * is true by construction. Every stamp-bearing write is classified as one of
 *  - creation (stamp 0 -> the trigger stamps now),
 *  - sync adoption (stamp != 0 -> the trigger must leave it alone), or
 *  - local edit (the stamp must move strictly forward).
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class StampSemanticsTriggersOnTest {

    private class StampedMirror(
        var cloud: List<Bookmark> = emptyList(),
        var stamps: Map<String, Long> = emptyMap()
    ) : BookmarkCloudMirror {
        override suspend fun pushBookmark(userId: String, bookmark: Bookmark) = Unit
        override suspend fun pushBookmarks(userId: String, bookmarks: List<Bookmark>) = Unit
        override suspend fun pullBookmarks(userId: String) = CloudPullSnapshot(cloud, stamps)
        override suspend fun deleteBookmarks(ids: List<String>) = Unit
    }

    private val context: Context = ApplicationProvider.getApplicationContext()
    private val uid = "u1"
    private lateinit var server: MockWebServer
    private lateinit var db: AppDatabase
    private lateinit var tokenStore: TokenStore
    private lateinit var retrofit: Retrofit
    private val mirror = StampedMirror()
    private val repos = mutableListOf<BookmarkRepositoryImpl>()

    @Before
    fun setup() {
        server = MockWebServer().also { it.start() }
        val moshi = Moshi.Builder().addLast(KotlinJsonAdapterFactory()).build()
        retrofit = Retrofit.Builder().baseUrl(server.url("/"))
            .addConverterFactory(MoshiConverterFactory.create(moshi)).build()
        // The production configuration: triggers installed by the onCreate callback.
        db = AppDatabase.configure(Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java))
            .allowMainThreadQueries().build()
        tokenStore = TokenStore(context)
        runBlocking { tokenStore.saveTokens(accessToken = "acc", refreshToken = "ref", userId = uid) }
    }

    @After
    fun teardown() {
        repos.forEach { it.close() }
        server.shutdown()
        db.close()
    }

    private fun repo() = BookmarkRepositoryImpl(
        retrofit.create(XBookmarksApi::class.java), db.bookmarkDao(), db.spaceDao(), tokenStore,
        mirror, retrofit.create(XAuthApi::class.java)
    ).also { repos += it }

    private fun enqueueEmptyXPage() {
        server.enqueue(MockResponse().setBody("""{"data":[],"meta":{}}"""))
    }

    private fun row(id: String, updatedAt: Long = 0, text: String = "body $id") =
        BookmarkEntity(id = id, text = text, createdAt = 1_000L, userId = uid, updatedAt = updatedAt)

    private fun stored(id: String): BookmarkEntity = runBlocking { db.bookmarkDao().getBookmarkById(id) }!!

    private fun seed(vararg rows: BookmarkEntity) = runBlocking { db.bookmarkDao().insertBookmarks(rows.toList()) }

    // ── creation: stamp 0 -> the trigger stamps now ─────────────────────────

    @Test
    fun `a fresh insert with no stamp is stamped now`() {
        val before = System.currentTimeMillis()
        seed(row("a"))
        assertTrue("stamp ${stored("a").updatedAt} must be >= $before", stored("a").updatedAt >= before - 1_000)
    }

    @Test
    fun `addBookmark and restoreBookmarks create stamped rows`() = runBlocking {
        val before = System.currentTimeMillis()
        val added = repo().addBookmark(uid, "hello").getOrThrow()
        assertTrue(stored(added.id).updatedAt >= before - 1_000)

        repo().restoreBookmarks(listOf(Bookmark(id = "restored", text = "t", createdAt = 5, userId = uid)))
        assertTrue(stored("restored").updatedAt >= before - 1_000)
    }

    // ── sync adoption: a non-zero stamp on an inserted row is preserved ──────

    @Test
    fun `an insert carrying a stamp keeps it`() {
        seed(row("a", updatedAt = 777L))
        assertEquals(777L, stored("a").updatedAt)
    }

    @Test
    fun `an upsert over an existing row that carries a stamp keeps it`() {
        seed(row("a", updatedAt = 100L))
        seed(row("a", updatedAt = 777L, text = "replaced"))
        assertEquals(777L, stored("a").updatedAt)
        assertEquals("replaced", stored("a").text)
    }

    @Test
    fun `a cloud-only row adopts the cloud stamp`() = runBlocking {
        mirror.cloud = listOf(Bookmark(id = "c1", text = "", createdAt = 5, userId = uid, title = "Mirrored"))
        mirror.stamps = mapOf("c1" to 2_000L)
        enqueueEmptyXPage()

        assertTrue(repo().syncBookmarks(uid, fetchNextPage = false).isSuccess)

        assertEquals(2_000L, stored("c1").updatedAt)
    }

    @Test
    fun `provably newer cloud content wins and its stamp is stored`() = runBlocking {
        seed(row("lww1", updatedAt = 1_000L, text = "old body"))
        assertEquals("seeding must not restamp a row that carries a stamp", 1_000L, stored("lww1").updatedAt)
        mirror.cloud = listOf(
            Bookmark(id = "lww1", text = "new body from X sync mirror", createdAt = 1_000L, userId = uid, summary = "fresh summary")
        )
        mirror.stamps = mapOf("lww1" to 2_000L)
        enqueueEmptyXPage()

        assertTrue(repo().syncBookmarks(uid, fetchNextPage = false).isSuccess)

        val merged = stored("lww1")
        assertEquals("new body from X sync mirror", merged.text)
        assertEquals("fresh summary", merged.summary)
        assertEquals(2_000L, merged.updatedAt)
    }

    @Test
    fun `a newer local row keeps its content and its stamp over a stale cloud copy`() = runBlocking {
        seed(row("lww2", updatedAt = 5_000L, text = "local edit").copy(summary = "local analysis"))
        mirror.cloud = listOf(
            Bookmark(id = "lww2", text = "stale body", createdAt = 1_000L, userId = uid, summary = "stale analysis")
        )
        mirror.stamps = mapOf("lww2" to 3_000L)
        enqueueEmptyXPage()

        assertTrue(repo().syncBookmarks(uid, fetchNextPage = false).isSuccess)

        val merged = stored("lww2")
        assertEquals("local edit", merged.text)
        assertEquals("local analysis", merged.summary)
        assertEquals(5_000L, merged.updatedAt)
    }

    @Test
    fun `adopting a cloud stamp is stable across repeated pulls`() = runBlocking {
        seed(row("lww3", updatedAt = 1_000L, text = "old"))
        mirror.cloud = listOf(Bookmark(id = "lww3", text = "cloud text", createdAt = 1_000L, userId = uid))
        mirror.stamps = mapOf("lww3" to 2_000L)
        val repo = repo()
        enqueueEmptyXPage()
        enqueueEmptyXPage()

        assertTrue(repo.syncBookmarks(uid, fetchNextPage = false).isSuccess)
        assertTrue(repo.syncBookmarks(uid, fetchNextPage = false).isSuccess)

        assertEquals("a repeat pull is a no-op, not a new local write", 2_000L, stored("lww3").updatedAt)
    }

    @Test
    fun `an X sync over an existing row carries its stored stamp`() = runBlocking {
        seed(row("1", updatedAt = 777L, text = "t 1"))
        server.enqueue(
            MockResponse().setBody("""{"data":[{"id":"1","text":"t 1","created_at":"2024-01-01T00:00:00.000Z"}],"meta":{}}""")
        )

        assertTrue(repo().syncBookmarks(uid, fetchNextPage = false).isSuccess)

        assertEquals(777L, stored("1").updatedAt)
    }

    // ── local edits: the stamp moves strictly forward, even past a far-future cloud stamp ──

    private fun assertEditBumps(id: String, edit: suspend (BookmarkRepositoryImpl) -> Unit) {
        // A stamp a day ahead of the device clock (a skewed cloud adoption): an edit must still win.
        val seeded = System.currentTimeMillis() + 86_400_000L
        seed(
            row(id, updatedAt = seeded).copy(sourceType = "ARXIV", sourceId = "S-$id", createdAt = 10),
            row("other", updatedAt = seeded)
        )
        assertEquals(seeded, stored(id).updatedAt)
        runBlocking { edit(repo()) }
        assertTrue("edit must move $id past $seeded (was ${stored(id).updatedAt})", stored(id).updatedAt > seeded)
    }

    @Test fun `setFavorite bumps`() = assertEditBumps("e") { it.setFavorite("e", true) }
    @Test fun `setSavedForLater bumps`() = assertEditBumps("e") { it.setSavedForLater("e", true) }
    @Test fun `updateNotes bumps`() = assertEditBumps("e") { it.updateNotes("e", "note") }
    @Test fun `assignToSpace bumps`() = assertEditBumps("e") { it.assignToSpace(listOf("e"), "space_x") }
    @Test fun `updateCategoryForIds bumps`() = assertEditBumps("e") { it.updateCategoryForIds(listOf("e"), "ai") }
    @Test fun `updateAnalysisAndTags bumps`() =
        assertEditBumps("e") { it.updateAnalysisAndTags("e", "s", "c", listOf("t"), null) }
    @Test fun `updateOcrContent bumps`() = assertEditBumps("e") { it.updateOcrContent("e", "ocr", false) }
    @Test fun `updateDeepSummary bumps`() = assertEditBumps("e") { it.updateDeepSummary("e", "deep") }
    @Test fun `updateCreatedAt bumps`() = assertEditBumps("e") { it.updateCreatedAt("e", 99L) }
    @Test fun `updateSourceInfo bumps`() =
        assertEditBumps("e") { it.updateSourceInfo("e", SourceType.ARXIV, "S2", "t", null, null, null, 1) }
    @Test fun `swapAddedAt bumps`() = assertEditBumps("e") { it.swapAddedAt("e", 1L, "other", 2L) }

    @Test
    fun `a pair fold restamps the keeper past its stored stamp`() {
        val seeded = System.currentTimeMillis() + 86_400_000L
        seed(
            row("keep", updatedAt = seeded).copy(sourceType = "ARXIV", sourceId = "S", createdAt = 10),
            row("drop", updatedAt = seeded).copy(sourceType = "ARXIV", sourceId = "S", createdAt = 20, isFavorite = true)
        )
        runBlocking { repo().mergeDuplicates("keep", listOf("drop")) }
        assertTrue(stored("keep").updatedAt > seeded)
        assertTrue("the fold carried the duplicate's star", stored("keep").isFavorite)
    }

    @Test
    fun `a source fold restamps the keeper past its stored stamp`() {
        val seeded = System.currentTimeMillis() + 86_400_000L
        seed(
            row("keep", updatedAt = seeded).copy(sourceType = "ARXIV", sourceId = "S", createdAt = 10),
            row("drop", updatedAt = seeded).copy(sourceType = "ARXIV", sourceId = "S", createdAt = 20)
        )
        assertEquals(1, runBlocking { repo().deduplicateBySource(uid) })
        assertTrue(stored("keep").updatedAt > seeded)
    }

    // ── the UPDATE trigger on a full-column write (what Room's @Upsert issues on conflict) ──

    @Test
    fun `a full-column update that leaves the stamp unchanged bumps it and one that changes it keeps it`() {
        seed(row("a", updatedAt = 1_000L))
        val raw = db.openHelper.writableDatabase

        raw.execSQL("UPDATE bookmarks SET text = 'edited', updatedAt = 1000 WHERE id = 'a'")
        assertTrue("same stamp = local edit, restamped", stored("a").updatedAt > 1_000L)

        raw.execSQL("UPDATE bookmarks SET text = 'adopted', updatedAt = 4242 WHERE id = 'a'")
        assertEquals("a different stamp = sync adoption, kept", 4_242L, stored("a").updatedAt)
    }
}
