package com.example

import android.content.Context
import android.util.Log
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.example.data.local.AppDatabase
import com.example.data.remote.BookmarkCloudMirror
import com.example.data.remote.CloudPullSnapshot
import com.example.data.remote.KeySource
import com.example.data.remote.RotateOutcome
import com.example.data.remote.TokenStore
import com.example.data.remote.XAuthApi
import com.example.data.remote.XBookmarksApi
import com.example.data.repo.BookmarkRepositoryImpl
import com.example.domain.model.Bookmark
import com.squareup.moshi.Moshi
import com.squareup.moshi.kotlin.reflect.KotlinJsonAdapterFactory
import kotlinx.coroutines.runBlocking
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLog
import retrofit2.Retrofit
import retrofit2.converter.moshi.MoshiConverterFactory
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey

/**
 * A refresh whose rotated pair is not stored must say WHY. "The session changed while it was in
 * flight" is true for a sign-out or account switch; when the Keystore merely could not be read to
 * compare the stored refresh token, the session did not change and the log must not claim it did.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class TokenRotateLogTest {

    /** Serves a working key, then fails after [armAfter] more calls — enough to pass the two encrypts and break the compare. */
    private class ArmedKeySource : KeySource {
        private val key: SecretKey = KeyGenerator.getInstance("AES").apply { init(128) }.generateKey()
        @Volatile private var remaining = -1
        fun armAfter(calls: Int) { remaining = calls }
        fun disarm() { remaining = -1 }
        override fun secretKey(): SecretKey {
            if (remaining == 0) throw javax.crypto.IllegalBlockSizeException("KEY_OPERATION_FAILED")
            if (remaining > 0) remaining--
            return key
        }
        override fun discard() = Unit
    }

    private lateinit var server: MockWebServer
    private lateinit var db: AppDatabase
    private lateinit var repo: BookmarkRepositoryImpl
    private lateinit var tokenStore: TokenStore
    private val source = ArmedKeySource()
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
        ShadowLog.clear()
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
        val retrofit = Retrofit.Builder().baseUrl(server.url("/"))
            .addConverterFactory(MoshiConverterFactory.create(moshi)).build()
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java).allowMainThreadQueries().build()
        tokenStore = TokenStore(context, source)
        runBlocking { tokenStore.clear(); tokenStore.saveTokens("acc", "ref", uid) }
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

    private fun repoWarnings(): List<String> =
        ShadowLog.getLogsForTag("BookmarkRepo").filter { it.type == Log.WARN }.map { it.msg }

    @Test
    fun `a keystore failure during the compare is logged as unavailable, not as a changed session`() {
        // 2 calls pass (encrypting the new pair), the 3rd (decrypting the stored refresh token) fails.
        duringRefresh = { source.armAfter(2) }

        runBlocking { repo.syncBookmarks(uid, fetchNextPage = false) }

        val warnings = repoWarnings()
        assertTrue("expected a Keystore-unavailable warning, got $warnings", warnings.any { it.contains("Keystore unavailable") })
        assertFalse("the session did not change: $warnings", warnings.any { it.contains("session changed") })
        assertEquals("the stored session is untouched", uid, runBlocking { tokenStore.getUserId() })
    }

    @Test
    fun `a sign-out during the refresh is still logged as a changed session`() {
        duringRefresh = { runBlocking { tokenStore.clear() } }

        runBlocking { repo.syncBookmarks(uid, fetchNextPage = false) }

        val warnings = repoWarnings()
        assertTrue("expected the session-changed warning, got $warnings", warnings.any { it.contains("session changed") })
        assertFalse(warnings.any { it.contains("Keystore unavailable") })
    }

    @Test
    fun `rotateTokensDetailed names the reason a pair was not stored`() = runBlocking {
        assertEquals(RotateOutcome.SessionChanged, tokenStore.rotateTokensDetailed("other", "a2", "r2"))
        assertEquals(RotateOutcome.SessionChanged, tokenStore.rotateTokensDetailed("", "a2", "r2"))

        source.armAfter(2)
        assertEquals(RotateOutcome.KeystoreUnavailable, tokenStore.rotateTokensDetailed("ref", "a2", "r2"))

        source.disarm()
        assertEquals("a transient failure left the pair in place", "ref", tokenStore.getRefreshToken())
        assertEquals(RotateOutcome.Rotated, tokenStore.rotateTokensDetailed("ref", "a2", "r2"))
        assertEquals("a2", tokenStore.getAccessToken())
    }
}
