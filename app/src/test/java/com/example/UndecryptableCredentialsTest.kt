package com.example

import android.content.Context
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.util.Base64
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.stringPreferencesKey
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.example.data.local.AppDatabase
import com.example.data.remote.BookmarkCloudMirror
import com.example.data.remote.CloudPullSnapshot
import com.example.data.remote.KeySource
import com.example.data.remote.TokenResponse
import com.example.data.remote.TokenStore
import com.example.data.remote.UserData
import com.example.data.remote.UserResponse
import com.example.data.remote.XAuthApi
import com.example.data.remote.XBookmarksApi
import com.example.data.remote.tokenDataStore
import com.example.data.repo.AuthRepositoryImpl
import com.example.data.repo.BookmarkRepositoryImpl
import com.example.domain.model.AuthState
import com.example.domain.model.Bookmark
import com.squareup.moshi.Moshi
import com.squareup.moshi.kotlin.reflect.KotlinJsonAdapterFactory
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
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
import java.security.UnrecoverableKeyException
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey

/**
 * Credentials that cannot be decrypted (a tampered or truncated envelope, or a key that no longer
 * matches) used to leave a zombie session: `hasTokens()` only checked that a blob existed, so the
 * user was "signed in" with a token nobody could read, and a sync that found no token reported
 * success. Now an undecryptable credential means signed out, everywhere.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class UndecryptableCredentialsTest {

    private val context: Context = ApplicationProvider.getApplicationContext()
    private val accessSlot = stringPreferencesKey("access_token_surface")
    private val refreshSlot = stringPreferencesKey("refresh_token_surface")
    private lateinit var server: MockWebServer
    private lateinit var store: TokenStore

    @Before
    fun setup() {
        server = MockWebServer().also { it.start() }
        store = TokenStore(context)
        runBlocking { store.clear() }
    }

    @After
    fun teardown() {
        server.shutdown()
    }

    private fun flipLastByte(blob: String): String {
        val bytes = Base64.decode(blob, Base64.DEFAULT)
        bytes[bytes.size - 1] = (bytes[bytes.size - 1].toInt() xor 0x01).toByte()
        return Base64.encodeToString(bytes, Base64.DEFAULT)
    }

    /** Leaves a well-formed envelope whose GCM tag no longer verifies — the real "undecryptable" shape. */
    private suspend fun tamperAccessToken() {
        context.tokenDataStore.edit { it[accessSlot] = flipLastByte(it[accessSlot]!!) }
    }

    private val authApi = object : XAuthApi {
        override suspend fun exchangeToken(
            grantType: String, clientId: String, redirectUri: String, code: String, codeVerifier: String
        ) = TokenResponse("x", null, null, null)

        override suspend fun refreshToken(grantType: String, clientId: String, refreshToken: String) =
            TokenResponse("x", null, null, null)

        override suspend fun getUserMe(authorization: String, userFields: String) =
            UserResponse(UserData("1", "n", "h"))
    }

    // ── hasTokens means a decryptable access token ───────────────────────────

    @Test
    fun `a tampered access token is not a token and signs the session out`() = runBlocking {
        store.saveTokens("acc", "ref", "user1", username = "ada", name = "Ada")
        tamperAccessToken()

        assertFalse("an unreadable blob must not count as having tokens", store.hasTokens())
        assertNull(store.getAccessToken())
        assertNull("the whole session is dropped, not just one slot", store.getRefreshToken())
        assertNull(store.getUserId())
        assertNull(store.usernameFlow.first())
    }

    @Test
    fun `an intact session still reports tokens`() = runBlocking {
        store.saveTokens("acc", "ref", "user1")
        assertTrue(store.hasTokens())
        assertEquals("acc", store.getAccessToken())
    }

    @Test
    fun `no session at all has no tokens`() = runBlocking {
        assertFalse(store.hasTokens())
    }

    // ── a sync with no usable token is an auth error, not a success ──────────

    private fun repoOver(tokenStore: TokenStore): BookmarkRepositoryImpl {
        val moshi = Moshi.Builder().addLast(KotlinJsonAdapterFactory()).build()
        val retrofit = Retrofit.Builder()
            .baseUrl(server.url("/"))
            .addConverterFactory(MoshiConverterFactory.create(moshi))
            .build()
        val db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java).allowMainThreadQueries().build()
        val mirror = object : BookmarkCloudMirror {
            override suspend fun pushBookmark(userId: String, bookmark: Bookmark) = Unit
            override suspend fun pushBookmarks(userId: String, bookmarks: List<Bookmark>) = Unit
            override suspend fun pullBookmarks(userId: String) = CloudPullSnapshot(emptyList(), emptyMap())
            override suspend fun deleteBookmarks(ids: List<String>) = Unit
        }
        return BookmarkRepositoryImpl(
            retrofit.create(XBookmarksApi::class.java), db.bookmarkDao(), db.spaceDao(),
            tokenStore, mirror, retrofit.create(XAuthApi::class.java)
        )
    }

    @Test
    fun `sync with an undecryptable access token fails as an auth error and never calls X`() = runBlocking {
        store.saveTokens("acc", "ref", "user1")
        tamperAccessToken()
        val repo = repoOver(store)
        try {
            val result = repo.syncBookmarks("user1", fetchNextPage = false)

            assertTrue("a sync that could not authenticate is not a success", result.isFailure)
            assertTrue(result.exceptionOrNull()?.message?.contains("sign in", ignoreCase = true) == true)
            assertEquals(0, server.requestCount)
        } finally {
            repo.close()
        }
    }

    @Test
    fun `sync with no session at all fails as an auth error`() = runBlocking {
        val repo = repoOver(store)
        try {
            assertTrue(repo.syncBookmarks("user1", fetchNextPage = false).isFailure)
            assertEquals(0, server.requestCount)
        } finally {
            repo.close()
        }
    }

    @Test
    fun `a cloud pull that succeeded does not mask the missing token`() = runBlocking {
        // Firestore "succeeded" (empty pull), X could not authenticate: the X failure wins.
        val repo = repoOver(store)
        try {
            val result = repo.syncBookmarks("user1", fetchNextPage = true)
            assertTrue(result.isFailure)
        } finally {
            repo.close()
        }
    }

    // ── authState: the user lands signed out, never in a zombie signed-in state ──

    private suspend fun AuthRepositoryImpl.awaitState(want: (AuthState) -> Boolean): AuthState =
        withTimeout(10_000) {
            var s: AuthState = authState().first()
            while (!want(s)) {
                kotlinx.coroutines.delay(20)
                s = authState().first()
            }
            s
        }

    @Test
    fun `booting with an undecryptable session is signed out`() = runBlocking {
        store.saveTokens("acc", "ref", "user1", username = "ada", name = "Ada")
        tamperAccessToken()

        val auth = AuthRepositoryImpl(authApi, store)
        // The boot check runs asynchronously; give it time to settle, then it must be SignedOut.
        kotlinx.coroutines.delay(500)
        assertEquals(AuthState.SignedOut, auth.authState().first())
        assertNull(store.getUserId())
    }

    @Test
    fun `booting while the Keystore is transiently unavailable keeps the stored session signed in`() = runBlocking {
        val source = ScriptedKeySource()
        val flaky = TokenStore(context, source)
        flaky.saveTokens("acc", "ref", "user1", username = "ada", name = "Ada")
        source.failure = javax.crypto.IllegalBlockSizeException("KEY_OPERATION_FAILED")

        val auth = AuthRepositoryImpl(authApi, flaky)

        val state = auth.awaitState { it is AuthState.SignedIn }
        assertEquals("user1", (state as AuthState.SignedIn).userId)
        assertEquals("ada", state.username)
        assertEquals("the transient failure drops nothing", "user1", flaky.getUserId())
        assertEquals(0, source.discards)

        // The Keystore recovers: the very same session is readable, and the user never saw the login screen.
        source.failure = null
        assertEquals("acc", flaky.getAccessToken())
        assertTrue(auth.authState().first() is AuthState.SignedIn)
    }

    @Test
    fun `booting after the key was permanently invalidated is signed out`() = runBlocking {
        val source = ScriptedKeySource()
        val tokens = TokenStore(context, source)
        tokens.saveTokens("acc", "ref", "user1")
        source.failure = KeyPermanentlyInvalidatedException("lock screen changed")

        val auth = AuthRepositoryImpl(authApi, tokens)

        kotlinx.coroutines.delay(500)
        assertEquals(AuthState.SignedOut, auth.authState().first())
        assertNull(tokens.getUserId())
        assertEquals(1, source.discards)
    }

    @Test
    fun `booting with no stored session is signed out even when the Keystore is unavailable`() = runBlocking {
        val source = ScriptedKeySource().apply { failure = java.security.KeyStoreException("daemon restarting") }
        val auth = AuthRepositoryImpl(authApi, TokenStore(context, source).also { it.clear() })

        kotlinx.coroutines.delay(500)
        assertEquals(AuthState.SignedOut, auth.authState().first())
    }

    @Test
    fun `booting with an intact session is signed in`() = runBlocking {
        store.saveTokens("acc", "ref", "user1", username = "ada", name = "Ada")

        val auth = AuthRepositoryImpl(authApi, store)

        val state = auth.awaitState { it is AuthState.SignedIn }
        assertEquals("user1", (state as AuthState.SignedIn).userId)
    }

    @Test
    fun `a session that becomes undecryptable while signed in drops to signed out`() = runBlocking {
        store.saveTokens("acc", "ref", "user1")
        val auth = AuthRepositoryImpl(authApi, store)
        auth.awaitState { it is AuthState.SignedIn }
        val repo = repoOver(store)
        try {
            tamperAccessToken()

            assertTrue(repo.syncBookmarks("user1", fetchNextPage = false).isFailure)

            val state = auth.awaitState { it is AuthState.SignedOut }
            assertEquals(AuthState.SignedOut, state)
        } finally {
            repo.close()
        }
    }

    // ── Keystore failures: transient keeps the session, definitive loss drops it ──

    /** A key source whose key and failures the test controls. */
    private class ScriptedKeySource : KeySource {
        @Volatile var failure: Exception? = null
        @Volatile var key: SecretKey = newKey()
        @Volatile var discards = 0

        private fun newKey(): SecretKey = KeyGenerator.getInstance("AES").apply { init(128) }.generateKey()

        override fun secretKey(): SecretKey = failure?.let { throw it } ?: key
        override fun discard() {
            discards++
            key = newKey()
            failure = null
        }
    }

    @Test
    fun `constructing a store never throws, whatever the Keystore does`() {
        listOf<Exception>(
            SecurityException("keystore daemon down"),
            java.security.KeyStoreException("not loaded"),
            UnrecoverableKeyException("key gone"),
            KeyPermanentlyInvalidatedException("lock screen changed")
        ).forEach { failure ->
            val source = ScriptedKeySource().apply { this.failure = failure }
            TokenStore(context, source) // must not throw
        }
    }

    @Test
    fun `a transient Keystore failure reads as no token but keeps the stored session`() = runBlocking {
        val source = ScriptedKeySource()
        val flaky = TokenStore(context, source)
        flaky.saveTokens("acc", "ref", "user1", username = "ada", name = "Ada")

        source.failure = java.security.KeyStoreException("daemon restarting")
        assertNull(flaky.getAccessToken())
        assertFalse(flaky.hasTokens())
        assertNull(flaky.getRefreshToken())
        assertEquals("the session must not be dropped over a transient error", "user1", flaky.getUserId())
        assertEquals("ada", flaky.usernameFlow.first())
        assertEquals(0, source.discards)

        source.failure = null
        assertEquals("acc", flaky.getAccessToken())
        assertTrue(flaky.hasTokens())
        assertEquals("ref", flaky.getRefreshToken())
    }

    @Test
    fun `a transient failure while encrypting surfaces to the caller and stores nothing`() = runBlocking {
        val source = ScriptedKeySource()
        val flaky = TokenStore(context, source)
        source.failure = SecurityException("keystore unavailable")

        val thrown = runCatching { flaky.saveTokens("acc", "ref", "user1") }.exceptionOrNull()

        assertTrue("expected the Keystore failure, got $thrown", thrown is SecurityException)
        assertNull(flaky.getUserId())
        assertEquals(0, source.discards)
    }

    @Test
    fun `losing the key for good drops the session and a new key can sign in again`() = runBlocking {
        val source = ScriptedKeySource()
        val tokens = TokenStore(context, source)
        tokens.saveTokens("acc", "ref", "user1", username = "ada", name = "Ada")

        source.failure = KeyPermanentlyInvalidatedException("lock screen changed")
        assertNull(tokens.getAccessToken())

        assertEquals("the dead key is discarded exactly once", 1, source.discards)
        assertNull(tokens.getUserId())
        assertNull(tokens.usernameFlow.first())
        assertFalse(tokens.hasTokens())

        // The regenerated key works: signing in again just succeeds.
        tokens.saveTokens("acc2", "ref2", "user2")
        assertEquals("acc2", tokens.getAccessToken())
        assertEquals("user2", tokens.getUserId())
    }

    // ── Classification, pinned to the AOSP sources ───────────────────────────
    // AndroidKeyStoreCipherSpiBase.engineDoFinal: KeyStoreException KM_ERROR_VERIFICATION_FAILED ->
    // AEADBadTagException, KM_ERROR_INVALID_ARGUMENT -> BadPaddingException, EVERY OTHER code (and any
    // failure to start the operation) -> IllegalBlockSizeException. AndroidKeyStoreProvider
    // .loadAndroidKeyStoreKeyFromKeystore: KEY_PERMANENTLY_INVALIDATED -> KeyPermanentlyInvalidatedException,
    // EVERY OTHER KeyStoreException -> UnrecoverableKeyException("Failed to obtain information about key").
    // So IllegalBlockSizeException and UnrecoverableKeyException are catch-alls that carry transient
    // failures; only the tag mismatch, a malformed envelope and KeyPermanentlyInvalidatedException are
    // definitive.

    private fun transientFailures(): List<Exception> = listOf(
        javax.crypto.IllegalBlockSizeException().apply { initCause(java.security.KeyStoreException("KEY_OPERATION_FAILED")) },
        UnrecoverableKeyException("Failed to obtain information about key"),
        java.security.KeyStoreException("daemon restarting"),
        SecurityException("AndroidKeyStore unavailable"),
        java.security.ProviderException("Unexpected exception type")
    )

    @Test
    fun `a transient Keystore failure of any catch-all type keeps the session and the key`() = runBlocking {
        for (failure in transientFailures()) {
            val source = ScriptedKeySource()
            val tokens = TokenStore(context, source)
            tokens.saveTokens("acc", "ref", "user1", username = "ada")
            tokens.saveHuggingFaceToken("hf-secret")
            val keyBefore = source.key

            source.failure = failure
            assertNull("$failure", tokens.getAccessToken())
            assertNull("$failure", tokens.getRefreshToken())
            assertNull("$failure", tokens.getHuggingFaceToken())
            assertFalse("$failure", tokens.hasTokens())

            assertEquals("$failure must not delete the Keystore key", 0, source.discards)
            assertEquals("$failure must keep the session", "user1", tokens.getUserId())
            assertEquals("ada", tokens.usernameFlow.first())

            source.failure = null
            assertEquals("the same key still opens everything afterwards", keyBefore, source.key)
            assertEquals("acc", tokens.getAccessToken())
            assertEquals("hf-secret", tokens.getHuggingFaceToken())
        }
    }

    @Test
    fun `an unrecoverable-key lookup failure while encrypting surfaces and never deletes the key`() = runBlocking {
        val source = ScriptedKeySource()
        val tokens = TokenStore(context, source)
        source.failure = UnrecoverableKeyException("Failed to obtain information about key")

        val thrown = runCatching { tokens.saveTokens("acc", "ref", "user1") }.exceptionOrNull()

        assertTrue("expected the lookup failure, got $thrown", thrown is UnrecoverableKeyException)
        assertEquals(0, source.discards)
        assertNull(tokens.getUserId())
    }

    @Test
    fun `an authentication-tag failure drops the session but keeps the key`() = runBlocking {
        listOf<Exception>(
            javax.crypto.AEADBadTagException("Tag mismatch"),
            javax.crypto.BadPaddingException("KM_ERROR_INVALID_ARGUMENT"),
            java.security.InvalidAlgorithmParameterException("Invalid IV")
        ).forEach { failure ->
            val source = ScriptedKeySource()
            val tokens = TokenStore(context, source)
            tokens.saveTokens("acc", "ref", "user1")

            source.failure = failure
            assertNull("$failure", tokens.getAccessToken())

            assertNull("$failure: the unreadable session is dropped", tokens.getUserId())
            assertEquals("$failure: a healthy key is not deleted", 0, source.discards)
        }
    }

    @Test
    fun `an envelope shorter than a GCM tag is undecryptable whatever the Keystore would say`() = runBlocking {
        val source = ScriptedKeySource()
        val tokens = TokenStore(context, source)
        tokens.saveTokens("acc", "ref", "user1")
        // [iv length = 12][12 IV bytes][5 ciphertext bytes]: structurally impossible for AES-GCM (tag is 16).
        val iv = ByteArray(12)
        val short = byteArrayOf(0, 0, 0, 12) + iv + ByteArray(5)
        context.tokenDataStore.edit { it[accessSlot] = Base64.encodeToString(short, Base64.DEFAULT) }
        source.failure = javax.crypto.IllegalBlockSizeException("what a Keystore reports for a short input")

        assertNull(tokens.getAccessToken())

        assertNull("a structurally broken envelope drops the session", tokens.getUserId())
        assertEquals(0, source.discards)
    }

    @Test
    fun `a permanently invalidated key wrapped in an IllegalBlockSizeException is still key loss`() = runBlocking {
        // engineDoFinal wraps a failure to start the operation (which is where the platform throws
        // KeyPermanentlyInvalidatedException) as IllegalBlockSizeException.initCause(e).
        val source = ScriptedKeySource()
        val tokens = TokenStore(context, source)
        tokens.saveTokens("acc", "ref", "user1")

        source.failure = javax.crypto.IllegalBlockSizeException()
            .apply { initCause(KeyPermanentlyInvalidatedException("lock screen changed")) }
        assertNull(tokens.getAccessToken())

        assertEquals(1, source.discards)
        assertNull(tokens.getUserId())
    }

    @Test
    fun `encrypting after the key was lost replaces it and retries once`() = runBlocking {
        val source = ScriptedKeySource()
        val tokens = TokenStore(context, source)
        source.failure = KeyPermanentlyInvalidatedException("lock screen changed")

        tokens.saveTokens("acc", "ref", "user1")

        assertEquals(1, source.discards)
        assertEquals("acc", tokens.getAccessToken())
    }

    @Test
    fun `a key replaced behind the store's back makes the old blobs undecryptable`() = runBlocking {
        val source = ScriptedKeySource()
        val tokens = TokenStore(context, source)
        tokens.saveTokens("acc", "ref", "user1")

        source.key = KeyGenerator.getInstance("AES").apply { init(128) }.generateKey()

        assertNull(tokens.getAccessToken())
        assertNull("authentication failure drops the session", tokens.getUserId())
    }

    @Test
    fun `signing in again after the session was dropped as undecryptable works`() = runBlocking {
        store.saveTokens("acc", "ref", "user1")
        tamperAccessToken()
        assertNull(store.getAccessToken())

        store.saveTokens("acc2", "ref2", "user1")

        assertEquals("acc2", store.getAccessToken())
        assertEquals("user1", store.getUserId())
    }

    @Test
    fun `a session without a refresh token is not treated as corrupt`() = runBlocking {
        store.saveTokens("acc", null, "user1")

        assertNull(store.getRefreshToken())

        assertEquals("acc", store.getAccessToken())
        assertEquals("user1", store.getUserId())
        assertTrue(store.hasTokens())
    }

    @Test
    fun `an empty stored envelope is absent, not corrupt`() = runBlocking {
        store.saveTokens("acc", "ref", "user1")
        context.tokenDataStore.edit { it[refreshSlot] = "" }

        assertNull(store.getRefreshToken())

        assertEquals("acc", store.getAccessToken())
    }

    @Test
    fun `a session cleared elsewhere drops signed-in state`() = runBlocking {
        store.saveTokens("acc", "ref", "user1")
        val auth = AuthRepositoryImpl(authApi, store)
        auth.awaitState { it is AuthState.SignedIn }

        store.clear()

        assertEquals(AuthState.SignedOut, auth.awaitState { it is AuthState.SignedOut })
        assertNotNull(auth)
    }
}
