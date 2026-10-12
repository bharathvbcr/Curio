package com.example

import android.content.Context
import androidx.appfunctions.AppFunctionContext
import androidx.appfunctions.AppFunctionDeniedException
import androidx.appfunctions.AppFunctionInvalidArgumentException
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.example.appfunctions.CurioFunctions
import com.example.data.local.AppDatabase
import com.example.data.local.BookmarkEntity
import com.example.data.remote.FirebaseSyncManager
import com.example.data.remote.TokenStore
import com.example.data.remote.XAuthApi
import com.example.data.remote.XBookmarksApi
import com.example.data.repo.BookmarkRepositoryImpl
import com.example.interop.ChronosFlowBridge
import com.squareup.moshi.Moshi
import com.squareup.moshi.kotlin.reflect.KotlinJsonAdapterFactory
import kotlinx.coroutines.runBlocking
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
import java.lang.reflect.Proxy

/**
 * The assistant surface (AppFunctions) must only ever read or write the SIGNED-IN user's bookmarks.
 * Other accounts' rows can coexist in the same local database, and the functions used to look a
 * bookmark up by id alone, and several skipped the sign-in gate entirely.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class CurioFunctionsOwnershipTest {

    private lateinit var server: MockWebServer
    private lateinit var db: AppDatabase
    private lateinit var repo: BookmarkRepositoryImpl
    private lateinit var tokenStore: TokenStore
    private lateinit var functions: CurioFunctions

    private val me = "u1"
    private val other = "u2"

    /** The functions never touch the context; a proxy keeps the test independent of its shape. */
    private val appContext: AppFunctionContext = Proxy.newProxyInstance(
        AppFunctionContext::class.java.classLoader,
        arrayOf(AppFunctionContext::class.java),
    ) { _, _, _ -> null } as AppFunctionContext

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
        tokenStore = TokenStore(context)
        runBlocking { tokenStore.saveTokens(accessToken = "acc", refreshToken = "ref", userId = me) }
        repo = BookmarkRepositoryImpl(
            retrofit.create(XBookmarksApi::class.java),
            db.bookmarkDao(), db.spaceDao(), tokenStore,
            FirebaseSyncManager(context), retrofit.create(XAuthApi::class.java)
        )
        functions = CurioFunctions(repo, tokenStore, ChronosFlowBridge(context))
        runBlocking {
            db.bookmarkDao().insertBookmarks(
                listOf(
                    BookmarkEntity(id = "mine", text = "my text", createdAt = 1_700_000_000_000L, userId = me),
                    BookmarkEntity(
                        id = "theirs", text = "their private text", createdAt = 1_700_000_000_001L, userId = other,
                        notes = "their note", sourceType = "ARXIV", sourceId = "2401.00001", sourceTitle = "Secret Paper",
                    ),
                )
            )
        }
    }

    @After
    fun teardown() {
        server.shutdown()
        db.close()
    }

    private fun stored(id: String) = runBlocking { repo.getBookmarkById(id) }

    // ── Other account's rows are invisible and untouchable ────────────────────────────

    @Test
    fun `getBookmarkDetail hides another account's bookmark`() = runBlocking {
        assertNull(functions.getBookmarkDetail(appContext, "theirs"))
        assertNotNull(functions.getBookmarkDetail(appContext, "mine"))
    }

    @Test
    fun `addNoteToBookmark does not write to another account's bookmark`() = runBlocking {
        assertNull(functions.addNoteToBookmark(appContext, "theirs", "pwned"))
        assertEquals("their note", stored("theirs")?.notes)
    }

    @Test
    fun `toggleFavorite does not write to another account's bookmark`() = runBlocking {
        assertNull(functions.toggleFavorite(appContext, "theirs", true))
        assertFalse(stored("theirs")!!.isFavorite)
    }

    @Test
    fun `exportCitation does not export another account's bookmark`() = runBlocking {
        assertNull(functions.exportCitation(appContext, "theirs"))
    }

    @Test
    fun `chronos handoffs treat another account's bookmark as not found`() = runBlocking {
        assertNull(functions.remindToReadLater(appContext, "theirs", 5))
        assertNull(functions.captureToChronosInbox(appContext, "theirs"))
        assertNull(functions.createChronosTask(appContext, "theirs", null))
    }

    @Test
    fun `missing or blank ids are not found, not errors`() = runBlocking {
        assertNull(functions.getBookmarkDetail(appContext, "nope"))
        assertNull(functions.getBookmarkDetail(appContext, "   "))
        assertNull(functions.addNoteToBookmark(appContext, "", "x"))
        assertNull(functions.toggleFavorite(appContext, "nope", true))
        assertNull(functions.exportCitation(appContext, " "))
    }

    @Test
    fun `own bookmark still reads and writes`() = runBlocking {
        val noted = functions.addNoteToBookmark(appContext, "mine", "keep me")
        assertNotNull(noted)
        assertEquals("keep me", stored("mine")?.notes)
        assertTrue(functions.toggleFavorite(appContext, "mine", true)!!.isFavorite)
        assertTrue(stored("mine")!!.isFavorite)
    }

    // ── Signed-out: every function that touches a bookmark is denied ──────────────────

    private fun assertDenied(block: suspend () -> Unit) {
        try {
            runBlocking { block() }
            org.junit.Assert.fail("expected AppFunctionDeniedException")
        } catch (_: AppFunctionDeniedException) {
        }
    }

    @Test
    fun `signed-out calls are denied before any lookup`() {
        runBlocking { tokenStore.clear() }
        assertDenied { functions.getBookmarkDetail(appContext, "mine") }
        assertDenied { functions.addNoteToBookmark(appContext, "mine", "x") }
        assertDenied { functions.toggleFavorite(appContext, "mine", true) }
        assertDenied { functions.exportCitation(appContext, "mine") }
        assertDenied { functions.remindToReadLater(appContext, "mine", null) }
        assertDenied { functions.captureToChronosInbox(appContext, "mine") }
        assertDenied { functions.createChronosTask(appContext, "mine", null) }
        assertNull(stored("mine")?.notes)
        assertFalse(stored("mine")!!.isFavorite)
    }

    // ── Input caps (mirror iOS AgentLimits) ───────────────────────────────────────────

    @Test
    fun `addBookmark rejects blank and oversized text`() {
        for (bad in listOf("", "   \n", "x".repeat(100_001))) {
            try {
                runBlocking { functions.addBookmark(appContext, bad) }
                org.junit.Assert.fail("expected AppFunctionInvalidArgumentException for length ${bad.length}")
            } catch (_: AppFunctionInvalidArgumentException) {
            }
        }
        assertEquals(2, runBlocking { db.bookmarkDao().getBookmarksByUserDirect(me).size + db.bookmarkDao().getBookmarksByUserDirect(other).size })
    }

    @Test
    fun `addBookmark accepts text at the cap`() = runBlocking {
        val summary = functions.addBookmark(appContext, "y".repeat(100_000))
        assertEquals(300, summary.text.length)
        assertEquals(100_000, stored(summary.id)?.text?.length)
    }

    @Test
    fun `addNoteToBookmark rejects an oversized note and leaves the note unchanged`() {
        try {
            runBlocking { functions.addNoteToBookmark(appContext, "mine", "n".repeat(20_001)) }
            org.junit.Assert.fail("expected AppFunctionInvalidArgumentException")
        } catch (_: AppFunctionInvalidArgumentException) {
        }
        assertNull(stored("mine")?.notes)
        val ok = runBlocking { functions.addNoteToBookmark(appContext, "mine", "n".repeat(20_000)) }
        assertNotNull(ok)
        assertEquals(20_000, stored("mine")?.notes?.length)
    }
}
