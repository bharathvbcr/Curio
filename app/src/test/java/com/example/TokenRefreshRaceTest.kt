package com.example

import android.content.Context
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.example.data.local.AppDatabase
import com.example.data.remote.BookmarkCloudMirror
import com.example.data.remote.CloudPullSnapshot
import com.example.data.remote.TokenStore
import com.example.data.remote.XAuthApi
import com.example.data.remote.XBookmarksApi
import com.example.data.repo.BookmarkRepositoryImpl
import com.example.domain.model.Bookmark
import com.squareup.moshi.Moshi
import com.squareup.moshi.kotlin.reflect.KotlinJsonAdapterFactory
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import retrofit2.Retrofit
import retrofit2.converter.moshi.MoshiConverterFactory

/**
 * The 401 -> refresh -> retry path against a sign-out or account switch that lands while the
 * refresh request is in flight. X rotates the refresh token on use, and the old code wrote the
 * rotated pair back unconditionally with whatever user id it re-read afterwards (blank after a
 * sign-out): a signed-out device got a live session again, and after a switch to account B the
 * old account's credentials were stored under B's user id.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class TokenRefreshRaceTest {

    private lateinit var server: MockWebServer
    private lateinit var db: AppDatabase
    private lateinit var repo: BookmarkRepositoryImpl
    private lateinit var tokenStore: TokenStore

    /** Runs while the token endpoint is being served — i.e. after the refresh token was read. */
    @Volatile private var duringRefresh: () -> Unit = {}

    private val uid = "userA"

    private val mirror = object : BookmarkCloudMirror {
        override suspend fun pushBookmark(userId: String, bookmark: Bookmark) = Unit
        override suspend fun pushBookmarks(userId: String, bookmarks: List<Bookmark>) = Unit
        override suspend fun pullBookmarks(userId: String) = CloudPullSnapshot(emptyList(), emptyMap())
        override suspend fun deleteBookmarks(ids: List<String>) = Unit
    }

    @Before
    fun setup() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        server = MockWebServer().also { it.start() }
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse = when {
                request.path?.startsWith("/2/oauth2/token") == true -> {
                    duringRefresh()
                    MockResponse().setBody("""{"access_token":"newacc","refresh_token":"newref","expires_in":7200}""")
                }
                request.getHeader("Authorization") == "Bearer acc" -> MockResponse().setResponseCode(401)
                else -> MockResponse().setBody("""{"data":[],"meta":{}}""")
            }
        }
        val moshi = Moshi.Builder().addLast(KotlinJsonAdapterFactory()).build()
        val retrofit = Retrofit.Builder()
            .baseUrl(server.url("/"))
            .addConverterFactory(MoshiConverterFactory.create(moshi))
            .build()
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java).allowMainThreadQueries().build()
        tokenStore = TokenStore(context)
        runBlocking {
            tokenStore.saveTokens("acc", "ref", uid, username = "ada", name = "Ada")
            tokenStore.saveProfile("ada", "Ada", "https://img/ada_normal.jpg")
        }
        repo = BookmarkRepositoryImpl(
            retrofit.create(XBookmarksApi::class.java), db.bookmarkDao(), db.spaceDao(),
            tokenStore, mirror, retrofit.create(XAuthApi::class.java)
        )
    }

    @After
    fun teardown() {
        repo.close()
        server.shutdown()
        db.close()
    }

    @Test
    fun `a refresh that finishes after sign-out does not resurrect the session`() = runBlocking {
        duringRefresh = { runBlocking { tokenStore.clear() } }

        val result = repo.syncBookmarks(uid, fetchNextPage = false)

        assertTrue("the sync cannot continue on a session that no longer exists", result.isFailure)
        assertFalse("no credential may survive sign-out", tokenStore.hasTokens())
        assertNull(tokenStore.getAccessToken())
        assertNull(tokenStore.getRefreshToken())
        assertNull("no blank/stale user binding", tokenStore.getUserId())
    }

    @Test
    fun `a refresh that finishes after an account switch leaves the new account's credentials alone`() = runBlocking {
        duringRefresh = { runBlocking { tokenStore.saveTokens("accB", "refB", "userB", username = "bob", name = "Bob") } }

        val result = repo.syncBookmarks(uid, fetchNextPage = false)

        assertTrue(result.isFailure)
        assertEquals("accB", tokenStore.getAccessToken())
        assertEquals("refB", tokenStore.getRefreshToken())
        assertEquals("userB", tokenStore.getUserId())
    }

    @Test
    fun `a normal refresh stores the rotated pair and keeps the user and profile`() = runBlocking {
        val result = repo.syncBookmarks(uid, fetchNextPage = false)

        assertTrue(result.isSuccess)
        assertEquals("newacc", tokenStore.getAccessToken())
        assertEquals("newref", tokenStore.getRefreshToken())
        assertEquals(uid, tokenStore.getUserId())
        assertEquals("ada", tokenStore.usernameFlow.first())
        assertEquals("https://img/ada_normal.jpg", tokenStore.getProfileImageUrl())
    }
}
