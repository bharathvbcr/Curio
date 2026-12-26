package com.example

import android.content.Context
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.stringPreferencesKey
import androidx.test.core.app.ApplicationProvider
import com.example.data.remote.TokenStore
import com.example.data.remote.tokenDataStore
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Assert.assertNull
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * Adversarial-input tests for [TokenStore] crypto envelopes: a corrupted or hostile blob must
 * degrade to a null credential, never crash the process. The huge-IV case reproduces the one
 * genuinely crashing path (Int overflow at 4 + ivSize → ~2GB allocation → OutOfMemoryError,
 * uncatchable by catch(Exception)); the others pin down graceful degradation.
 */
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE)
class HardeningTokenStoreTest {

    private val context = ApplicationProvider.getApplicationContext<Context>()
    private val store = TokenStore(context)

    /** The `tokenDataStore` singleton outlives a test inside one JVM, so start every test signed out. */
    @org.junit.Before
    fun signOut() = runBlocking { store.clear() }

    /** Builds a fake envelope: [4-byte big-endian length][payload bytes], Base64-encoded. */
    private fun blob(ivLen: Long, payload: Int): String {
        val buf = java.io.ByteArrayOutputStream()
        buf.write(((ivLen shr 24).toInt() and 0xFF))
        buf.write(((ivLen shr 16).toInt() and 0xFF))
        buf.write(((ivLen shr 8).toInt() and 0xFF))
        buf.write((ivLen.toInt() and 0xFF))
        buf.write(ByteArray(payload))
        return android.util.Base64.encodeToString(buf.toByteArray(), android.util.Base64.DEFAULT)
    }

    /** Persists a crafted envelope under the access-token key, then reads via [TokenStore.getAccessToken]. */
    private suspend fun decryptViaAccessSlot(envelopeBase64: String): String? {
        context.tokenDataStore.edit {
            it[stringPreferencesKey("access_token_surface")] = envelopeBase64
        }
        return store.getAccessToken()
    }

    @Test
    fun `roundtrip encrypt-decrypt survives`() = runBlocking {
        store.saveHuggingFaceToken("secret-token-value")
        assertEquals("secret-token-value", store.getHuggingFaceToken())
    }

    @Test
    fun `negative iv length returns null`() = runBlocking {
        // First header byte >= 0x80 makes the signed Int length negative. (Pre-fix this was
        // caught by catch(Exception) — guarded here so it can never regress to a crash.)
        assertNull(decryptViaAccessSlot(blob(0x80000000L, 32)))
    }

    @Test
    fun `huge iv length returns null not OOM`() = runBlocking {
        // 0x7FFFFFFF sits in the only band that crashes the old code: 4 + ivSize overflows
        // to a negative Int, so the old size check passes, then ByteArray(~2^31) attempts a
        // ~2GB allocation whose OutOfMemoryError the catch(Exception) guard cannot catch.
        assertNull(decryptViaAccessSlot(blob(0x7FFFFFFFL, 64)))
    }

    @Test
    fun `oversized but non-overflowing iv length returns null`() = runBlocking {
        assertNull(decryptViaAccessSlot(blob(4096L, 128)))
    }

    @Test
    fun `truncated envelope returns null`() = runBlocking {
        assertNull(decryptViaAccessSlot("QUJD")) // "ABC" — below the 4-byte header
    }

    @Test
    fun `non-base64 garbage returns null`() = runBlocking {
        assertNull(decryptViaAccessSlot("!!!!not-base64!!!!"))
    }

    // ── rotateTokens: compare-and-set of a refreshed pair ────────────────────

    @Test
    fun `rotate swaps the pair when the consumed refresh token is still stored and leaves the account alone`() = runBlocking {
        store.saveTokens("acc1", "ref1", "user1", username = "ada", name = "Ada")
        store.saveProfile("ada", "Ada", "https://img/a.jpg")

        assertTrue(store.rotateTokens("ref1", "acc2", "ref2"))

        assertEquals("acc2", store.getAccessToken())
        assertEquals("ref2", store.getRefreshToken())
        assertEquals("user1", store.getUserId())
        assertEquals("ada", store.usernameFlow.first())
        assertEquals("Ada", store.nameFlow.first())
        assertEquals("https://img/a.jpg", store.getProfileImageUrl())
    }

    @Test
    fun `rotate after clear is a no-op and the store stays signed out`() = runBlocking {
        store.saveTokens("acc1", "ref1", "user1")
        store.clear()

        assertFalse(store.rotateTokens("ref1", "acc2", "ref2"))

        assertFalse(store.hasTokens())
        assertNull(store.getAccessToken())
        assertNull(store.getRefreshToken())
        assertNull(store.getUserId())
    }

    @Test
    fun `rotate with a stale consumed refresh token changes nothing`() = runBlocking {
        store.saveTokens("acc1", "ref1", "user1")
        assertTrue(store.rotateTokens("ref1", "acc2", "ref2"))

        // A second refresher that read ref1 before the first rotation landed.
        assertFalse(store.rotateTokens("ref1", "accX", "refX"))

        assertEquals("acc2", store.getAccessToken())
        assertEquals("ref2", store.getRefreshToken())
    }

    @Test
    fun `rotate cannot overwrite a different account's login`() = runBlocking {
        store.saveTokens("accA", "refA", "userA")
        store.saveTokens("accB", "refB", "userB") // account switch while A's refresh is in flight

        assertFalse(store.rotateTokens("refA", "accA2", "refA2"))

        assertEquals("accB", store.getAccessToken())
        assertEquals("refB", store.getRefreshToken())
        assertEquals("userB", store.getUserId())
    }

    @Test
    fun `rotate rejects blank inputs and never stores them`() = runBlocking {
        store.saveTokens("acc1", "ref1", "user1")

        assertFalse(store.rotateTokens("ref1", "", "ref2"))
        assertFalse(store.rotateTokens("ref1", "  ", "ref2"))
        assertFalse(store.rotateTokens("ref1", "acc2", ""))
        assertFalse(store.rotateTokens("", "acc2", "ref2"))

        assertEquals("acc1", store.getAccessToken())
        assertEquals("ref1", store.getRefreshToken())
    }

    @Test
    fun `rotate when no refresh token was ever stored is a no-op`() = runBlocking {
        store.saveTokens("acc1", null, "user1")

        assertFalse(store.rotateTokens("anything", "acc2", "ref2"))

        assertEquals("acc1", store.getAccessToken())
    }

    @Test
    fun `concurrent rotations with the same consumed token let exactly one win`() = runBlocking {
        store.saveTokens("acc0", "ref0", "user1")

        val results = (1..16).map { i ->
            async(kotlinx.coroutines.Dispatchers.IO) { store.rotateTokens("ref0", "acc$i", "ref$i") }
        }.map { it.await() }

        assertEquals(1, results.count { it })
        val winner = results.indexOf(true) + 1
        assertEquals("acc$winner", store.getAccessToken())
        assertEquals("ref$winner", store.getRefreshToken())
    }

    // ── saveTokens: an account-bound session ─────────────────────────────────

    @Test
    fun `saveTokens rejects a blank or whitespace user id and stores nothing`() = runBlocking {
        listOf("", "   ", "\t\n").forEach { blank ->
            assertThrows(IllegalArgumentException::class.java) {
                runBlocking { store.saveTokens("acc", "ref", blank) }
            }
        }
        assertFalse(store.hasTokens())
        assertNull(store.getUserId())
    }

    @Test
    fun `saveTokens rejects a blank access token`() = runBlocking {
        assertThrows(IllegalArgumentException::class.java) {
            runBlocking { store.saveTokens("  ", "ref", "user1") }
        }
        assertFalse(store.hasTokens())
    }
}
