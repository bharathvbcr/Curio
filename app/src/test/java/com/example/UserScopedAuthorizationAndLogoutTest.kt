package com.example

import android.content.Context
import androidx.appfunctions.AppFunctionContext
import androidx.appfunctions.AppFunctionDeniedException
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.example.appfunctions.CurioFunctions
import com.example.data.local.AppDatabase
import com.example.data.local.BookmarkEntity
import com.example.data.local.SemanticCacheEntity
import com.example.data.local.SpaceEntity
import com.example.data.remote.BookmarkDto
import com.example.data.remote.BookmarksResponse
import com.example.data.remote.TokenResponse
import com.example.data.remote.TokenStore
import com.example.data.remote.UserData
import com.example.data.remote.UserResponse
import com.example.data.remote.XAuthApi
import com.example.data.remote.XBookmarksApi
import com.example.data.repo.AuthRepositoryImpl
import com.example.data.repo.BookmarkRepositoryImpl
import com.example.domain.model.AuthState
import com.example.interop.ChronosFlowBridge
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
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

/**
 * Offline Robolectric verification test for:
 * - User-scoped authorization and ownership checks in [CurioFunctions], [BookmarkDao],
 *   and [BookmarkRepositoryImpl].
 * - Local user data wipe (bookmarks, spaces, semantic cache) on [AuthRepositoryImpl.logout],
 *   while preserving BYOK keys and appearance preferences in [TokenStore].
 * - Cancelling in-flight sync coroutines on logout so background writes cannot re-insert rows.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class UserScopedAuthorizationAndLogoutTest {

    private lateinit var context: Context
    private lateinit var db: AppDatabase
    private lateinit var tokenStore: TokenStore
    private lateinit var bookmarkRepo: BookmarkRepositoryImpl
    private lateinit var authRepo: AuthRepositoryImpl
    private lateinit var curioFunctions: CurioFunctions

    private val fnCtx = object : AppFunctionContext {
        override val context: Context get() = this@UserScopedAuthorizationAndLogoutTest.context
    }

    private val stubAuthApi = object : XAuthApi {
        override suspend fun exchangeToken(
            grantType: String, clientId: String, redirectUri: String, code: String, codeVerifier: String
        ) = TokenResponse("acc", "ref", 7200, "tweet.read")

        override suspend fun refreshToken(grantType: String, clientId: String, refreshToken: String) =
            TokenResponse("acc2", "ref2", 7200, "tweet.read")

        override suspend fun getUserMe(authorization: String, userFields: String) =
            UserResponse(UserData("user-A", "Alice", "alice"))
    }

    private var syncGate: CompletableDeferred<Unit>? = null
    private var syncStarted: CompletableDeferred<Unit>? = null
    private var xApiTweets: List<BookmarkDto> = emptyList()

    private val fakeBookmarksApi = object : XBookmarksApi {
        override suspend fun getBookmarks(
            authorization: String,
            userId: String,
            maxResults: Int,
            paginationToken: String?,
            tweetFields: String,
            expansions: String,
            mediaFields: String,
            userFields: String
        ): BookmarksResponse {
            syncStarted?.complete(Unit)
            syncGate?.await()
            return BookmarksResponse(data = xApiTweets, meta = null, includes = null)
        }
    }

    @Before
    fun setup() {
        context = ApplicationProvider.getApplicationContext()
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java)
            .allowMainThreadQueries()
            .build()
        tokenStore = TokenStore(context)
        bookmarkRepo = BookmarkRepositoryImpl(
            api = fakeBookmarksApi,
            dao = db.bookmarkDao(),
            spaceDao = db.spaceDao(),
            tokenStore = tokenStore,
            firebaseSyncManager = OfflineCloudMirror(),
            authApi = stubAuthApi
        )
        authRepo = AuthRepositoryImpl(
            api = stubAuthApi,
            tokenStore = tokenStore,
            onLogoutCleanup = { userId ->
                bookmarkRepo.clearLocalUserData(userId)
                db.semanticCacheDao().clearForUser(userId)
            }
        )
        curioFunctions = CurioFunctions(
            bookmarkRepository = bookmarkRepo,
            tokenStore = tokenStore,
            chronosFlowBridge = ChronosFlowBridge(context)
        )
        runBlocking {
            tokenStore.clear()
            tokenStore.setAgentWritesAllowed(true)
        }
    }

    @After
    fun teardown() {
        bookmarkRepo.close()
        db.close()
    }

    private fun academicBookmark(id: String, userId: String) = BookmarkEntity(
        id = id,
        text = "Great paper https://arxiv.org/abs/2401.12345",
        createdAt = 1_700_000_000_000L,
        userId = userId,
        title = "Attention Is All You Need",
        url = "https://arxiv.org/abs/2401.12345",
        sourceType = "ARXIV",
        sourceId = "2401.12345",
        sourceTitle = "Attention Is All You Need",
        sourceAuthors = "Vaswani et al.",
        isFavorite = false,
        notes = null
    )

    private suspend fun assertDeniedNotSignedIn(block: suspend () -> Any?) {
        var caught: AppFunctionDeniedException? = null
        try {
            block()
        } catch (e: AppFunctionDeniedException) {
            caught = e
        }
        assertNotNull("Expected AppFunctionDeniedException when signed out", caught)
        assertTrue(
            "Expected preserved not-signed-in message, got: ${caught?.errorMessage}",
            caught?.errorMessage?.contains("Not signed in") == true
        )
    }

    @Test
    fun `logout wipes local user data, preserves BYOK and preferences, and blocks signed-out and cross-account calls`() = runBlocking {
        // Seed user-A session, BYOK key, appearance preference, bookmark, space, and semantic cache.
        tokenStore.saveTokens(accessToken = "inert-token-A", refreshToken = "inert-refresh-A", userId = "user-A")
        tokenStore.saveXaiKey("xai-byok-key-test")
        tokenStore.setThemeSetting("DARK")

        db.bookmarkDao().insertBookmarks(listOf(academicBookmark("bookmark-owned-by-user-A", "user-A")))
        db.spaceDao().upsertSpace(
            SpaceEntity(
                id = "space-A", userId = "user-A", name = "Papers",
                colorValue = 0xFF1E88E5L, iconKey = "folder", createdAt = 1L
            )
        )
        db.semanticCacheDao().upsert(
            SemanticCacheEntity(
                id = "cache-A", userId = "user-A", queryText = "q", queryHash = "h",
                response = "r", createdAt = 1L, lastAccessAt = 1L, expiresAt = Long.MAX_VALUE
            )
        )

        // Logout user-A.
        authRepo.logout()

        // Local user-A rows must be wiped.
        assertTrue(db.bookmarkDao().getBookmarksByUserDirect("user-A").isEmpty())
        assertTrue(db.spaceDao().getSpacesDirect("user-A").isEmpty())
        assertEquals(0, db.semanticCacheDao().count("user-A"))

        // BYOK key and appearance preference must remain intact.
        assertEquals("xai-byok-key-test", tokenStore.getXaiKey())
        assertEquals("DARK", tokenStore.themeSettingFlow.first())

        // Signed-out calls must throw AppFunctionDeniedException without mutating DB.
        assertDeniedNotSignedIn { curioFunctions.exportCitation(fnCtx, "bookmark-owned-by-user-A") }
        assertDeniedNotSignedIn { curioFunctions.addNoteToBookmark(fnCtx, "bookmark-owned-by-user-A", "marker-note") }
        assertDeniedNotSignedIn { curioFunctions.toggleFavorite(fnCtx, "bookmark-owned-by-user-A", true) }
        assertDeniedNotSignedIn { curioFunctions.getBookmarkDetail(fnCtx, "bookmark-owned-by-user-A") }
        assertDeniedNotSignedIn { curioFunctions.remindToReadLater(fnCtx, "bookmark-owned-by-user-A", 60) }
        assertDeniedNotSignedIn { curioFunctions.captureToChronosInbox(fnCtx, "bookmark-owned-by-user-A") }
        assertDeniedNotSignedIn { curioFunctions.createChronosTask(fnCtx, "bookmark-owned-by-user-A", "Read") }

        // User-B signs in on the same device.
        tokenStore.saveTokens(accessToken = "inert-token-B", refreshToken = "inert-refresh-B", userId = "user-B")
        assertNull(curioFunctions.getBookmarkDetail(fnCtx, "bookmark-owned-by-user-A"))
    }

    @Test
    fun `defense in depth blocks cross-account reads and mutations even when another user's row exists in DB`() = runBlocking {
        // Insert rows for both user-A and user-B directly in Room.
        db.bookmarkDao().insertBookmarks(
            listOf(
                academicBookmark("bookmark-owned-by-user-A", "user-A"),
                academicBookmark("bookmark-owned-by-user-B", "user-B")
            )
        )
        tokenStore.saveTokens(accessToken = "inert-token-B", refreshToken = "inert-refresh-B", userId = "user-B")

        // Cross-account calls targeting user-A's bookmark must return null and never mutate user-A's row.
        assertNull(curioFunctions.getBookmarkDetail(fnCtx, "bookmark-owned-by-user-A"))
        assertNull(curioFunctions.exportCitation(fnCtx, "bookmark-owned-by-user-A"))
        assertNull(curioFunctions.addNoteToBookmark(fnCtx, "bookmark-owned-by-user-A", "cross-account-note"))
        assertNull(curioFunctions.toggleFavorite(fnCtx, "bookmark-owned-by-user-A", true))

        val userARow = db.bookmarkDao().getBookmarkById("bookmark-owned-by-user-A")
        assertNotNull(userARow)
        assertNull("user-A notes must not be mutated by user-B", userARow?.notes)
        assertFalse("user-A favorite must not be mutated by user-B", userARow?.isFavorite == true)

        // Same-account calls for user-B's own bookmark must succeed.
        assertNotNull(curioFunctions.getBookmarkDetail(fnCtx, "bookmark-owned-by-user-B"))
        assertNotNull(curioFunctions.exportCitation(fnCtx, "bookmark-owned-by-user-B"))
        assertNotNull(curioFunctions.addNoteToBookmark(fnCtx, "bookmark-owned-by-user-B", "my-note"))
        assertNotNull(curioFunctions.toggleFavorite(fnCtx, "bookmark-owned-by-user-B", true))

        val userBRow = db.bookmarkDao().getBookmarkByIdForUser("bookmark-owned-by-user-B", "user-B")
        assertEquals("my-note", userBRow?.notes)
        assertTrue(userBRow?.isFavorite == true)
    }

    @Test
    fun `logout cancels in-flight sync so it cannot re-insert rows, and re-login cleanly re-syncs`() = runBlocking {
        tokenStore.saveTokens(accessToken = "inert-token-A", refreshToken = "inert-refresh-A", userId = "user-A")
        xApiTweets = listOf(
            BookmarkDto(id = "tweet-1", text = "Synced bookmark", createdAt = "2026-01-01T00:00:00Z")
        )
        syncStarted = CompletableDeferred()
        syncGate = CompletableDeferred()

        val inFlightSync = async(Dispatchers.IO) {
            runCatching { bookmarkRepo.syncBookmarks("user-A", fetchNextPage = false) }
        }
        syncStarted!!.await()

        // Logout while sync is suspended on network I/O.
        authRepo.logout()
        syncGate!!.complete(Unit)
        inFlightSync.await()

        // No rows may have been re-inserted for user-A after logout.
        assertTrue(
            "In-flight sync must not re-insert bookmarks after logout",
            db.bookmarkDao().getBookmarksByUserDirect("user-A").isEmpty()
        )

        // Re-signing in cleanly re-syncs bookmarks from X.
        syncStarted = null
        syncGate = null
        tokenStore.saveTokens(accessToken = "inert-token-A2", refreshToken = "inert-refresh-A2", userId = "user-A")
        val resyncResult = bookmarkRepo.syncBookmarks("user-A", fetchNextPage = false)
        assertTrue(resyncResult.isSuccess)
        val resynced = db.bookmarkDao().getBookmarksByUserDirect("user-A")
        assertEquals(1, resynced.size)
        assertEquals("tweet-1", resynced.first().id)
    }

    @Test
    fun `a logout whose caller is cancelled still finishes the wipe and signs out`() = runBlocking {
        tokenStore.saveTokens(accessToken = "inert-token-A", refreshToken = "inert-refresh-A", userId = "user-A")
        db.bookmarkDao().insertBookmarks(listOf(academicBookmark("bookmark-owned-by-user-A", "user-A")))
        val wipeStarted = CompletableDeferred<Unit>()
        val wipeGate = CompletableDeferred<Unit>()
        val repo = AuthRepositoryImpl(
            api = stubAuthApi,
            tokenStore = tokenStore,
            onLogoutCleanup = { userId ->
                wipeStarted.complete(Unit)
                wipeGate.await()
                bookmarkRepo.clearLocalUserData(userId)
            }
        )
        repo.authState().first { it is AuthState.SignedIn }

        val logout = launch(Dispatchers.IO) { repo.logout() }
        wipeStarted.await()
        assertTrue("signed out is announced only after the wipe", repo.authState().first() is AuthState.SignedIn)
        logout.cancel()
        wipeGate.complete(Unit)
        logout.join()

        assertTrue(db.bookmarkDao().getBookmarksByUserDirect("user-A").isEmpty())
        assertEquals(AuthState.SignedOut, repo.authState().first())
    }
}
