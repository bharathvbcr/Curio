package com.example

import android.net.Uri
import android.os.Bundle
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * Dispatch decision for the OAuth redirect versus a re-delivered share. The activity must not
 * be started: these are the pure functions [MainActivity] calls from create, new-intent, and save.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class OAuthCallbackDispatchTest {

    @Test
    fun freshLaunch_noSavedUri_callback_exchangesOnce() {
        val uri = Uri.parse("curio-oauth://callback?code=fresh&state=s1")
        assertTrue(shouldExchange(uri, savedHandledUri = null))
        assertFalse(shouldExchange(uri, savedHandledUri = uri.toString()))
    }

    @Test
    fun processDeath_savedStateOmitsHandledUri_exchangesOnce() {
        val restored = Bundle()
        assertNull(restored.getString(HANDLED_OAUTH_CALLBACK_URI))
        val uri = Uri.parse("curio-oauth://callback?code=after-death&state=s2")
        assertTrue(shouldExchange(uri, savedHandledUri = restored.getString(HANDLED_OAUTH_CALLBACK_URI)))
        assertFalse(shouldExchange(uri, savedHandledUri = uri.toString()))
    }

    @Test
    fun configChange_savedHandledUriMatchesIntent_doesNotExchange() {
        val uri = Uri.parse("curio-oauth://callback?code=same&state=s3")
        val restored = Bundle().apply {
            putString(HANDLED_OAUTH_CALLBACK_URI, uri.toString())
        }
        assertFalse(shouldExchange(uri, savedHandledUri = restored.getString(HANDLED_OAUTH_CALLBACK_URI)))
    }

    @Test
    fun laterDifferentCallbackUri_exchangesOnce() {
        val first = Uri.parse("curio-oauth://callback?code=first&state=s4")
        val second = Uri.parse("curio-oauth://callback?code=second&state=s5")
        assertTrue(shouldExchange(second, savedHandledUri = first.toString()))
        assertFalse(shouldExchange(second, savedHandledUri = second.toString()))
        assertFalse(shouldExchange(first, savedHandledUri = first.toString()))
    }

    @Test
    fun actionSend_handledOnlyWhenSavedStateIsNull() {
        assertTrue(shouldHandleSendIntent(hasSavedState = false))
        assertFalse(shouldHandleSendIntent(hasSavedState = true))
    }

    @Test
    fun nonCallbackUri_doesNotExchange() {
        val https = Uri.parse("https://example.com/callback?code=abc")
        val wrongHost = Uri.parse("curio-oauth://not-callback?code=abc")
        val noData = Uri.parse("curio-oauth://callback?code=abc")
        assertFalse(shouldExchange(https, savedHandledUri = null))
        assertFalse(shouldExchange(wrongHost, savedHandledUri = null))
        assertFalse(
            shouldExchangeOAuthCallback(
                scheme = noData.scheme,
                host = noData.host,
                uriIdentity = null,
                savedHandledUri = null,
            ),
        )
        assertFalse(shouldExchangeOAuthCallback(null, null, null, null))
    }

    private fun shouldExchange(uri: Uri, savedHandledUri: String?): Boolean =
        shouldExchangeOAuthCallback(uri.scheme, uri.host, uri.toString(), savedHandledUri)
}
