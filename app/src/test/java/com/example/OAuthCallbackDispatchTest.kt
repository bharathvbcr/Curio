package com.example

import android.net.Uri
import android.os.Bundle
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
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

    @Test
    fun schemeAndHost_caseIsExact_notFolded() {
        val identity = "curio-oauth://callback?code=case"
        assertTrue(shouldExchangeOAuthCallback("curio-oauth", "callback", identity, null))
        assertFalse(shouldExchangeOAuthCallback("CURIO-OAUTH", "callback", identity, null))
        assertFalse(shouldExchangeOAuthCallback("Curio-OAuth", "callback", identity, null))
        assertFalse(shouldExchangeOAuthCallback("curio-oauth", "CALLBACK", identity, null))
        assertFalse(shouldExchangeOAuthCallback("curio-oauth", "Callback", identity, null))
        assertFalse(shouldExchangeOAuthCallback("CURIO-OAUTH", "CALLBACK", identity, null))
        assertFalse(shouldExchangeOAuthCallback("CURIO-OAUTH", "Callback", identity, null))

        val upperScheme = Uri.parse("CURIO-OAUTH://callback?code=case")
        val upperHost = Uri.parse("curio-oauth://CALLBACK?code=case")
        val mixedHost = Uri.parse("curio-oauth://Callback?code=case")
        assertFalse(
            "scheme=${upperScheme.scheme} host=${upperScheme.host}",
            shouldExchange(upperScheme, null),
        )
        assertFalse(
            "scheme=${upperHost.scheme} host=${upperHost.host}",
            shouldExchange(upperHost, null),
        )
        assertFalse(
            "scheme=${mixedHost.scheme} host=${mixedHost.host}",
            shouldExchange(mixedHost, null),
        )

        val exact = Uri.parse("curio-oauth://callback?code=case")
        assertEquals("curio-oauth", exact.scheme)
        assertEquals("callback", exact.host)
        assertTrue(shouldExchange(exact, null))
        assertFalse(shouldExchange(exact, exact.toString()))
        // A case-variant string is not the same identity, so the exact callback still exchanges.
        assertTrue(shouldExchange(exact, upperScheme.toString()))
        assertTrue(shouldExchange(exact, upperHost.toString()))
        assertTrue(shouldExchange(exact, mixedHost.toString()))
    }

    @Test
    fun evilHost_nullParts_andEmptyIdentity_doNotExchange() {
        val evil = Uri.parse("curio-oauth://callback.evil.com?code=abc&state=s")
        assertEquals("curio-oauth", evil.scheme)
        assertEquals("callback.evil.com", evil.host)
        assertFalse(shouldExchange(evil, null))
        assertFalse(shouldExchange(evil, ""))
        assertFalse(shouldExchange(evil, "curio-oauth://callback?code=abc&state=s"))

        val dotted = Uri.parse("curio-oauth://callback.?code=abc")
        val prefixed = Uri.parse("curio-oauth://.callback?code=abc")
        val suffixHost = Uri.parse("curio-oauth://notcallback?code=abc")
        val subdomain = Uri.parse("curio-oauth://evil.callback?code=abc")
        assertNotEquals("callback", dotted.host)
        assertNotEquals("callback", prefixed.host)
        assertNotEquals("callback", suffixHost.host)
        assertNotEquals("callback", subdomain.host)
        assertFalse(shouldExchange(dotted, null))
        assertFalse(shouldExchange(prefixed, null))
        assertFalse(shouldExchange(suffixHost, null))
        assertFalse(shouldExchange(subdomain, null))

        val opaque = Uri.parse("curio-oauth:callback?code=abc")
        assertEquals("curio-oauth", opaque.scheme)
        assertNull(opaque.host)
        assertFalse(shouldExchange(opaque, null))

        val schemeMissing = Uri.parse("//callback?code=abc")
        assertNull(schemeMissing.scheme)
        assertFalse(shouldExchange(schemeMissing, null))

        val identity = "curio-oauth://callback?code=abc"
        assertFalse(shouldExchangeOAuthCallback(null, "callback", identity, null))
        assertFalse(shouldExchangeOAuthCallback("curio-oauth", null, identity, null))
        assertFalse(shouldExchangeOAuthCallback(null, null, identity, null))
        assertFalse(shouldExchangeOAuthCallback("curio-oauth", "callback", "", null))
        assertFalse(shouldExchangeOAuthCallback("curio-oauth", "callback", "", ""))
        assertFalse(shouldExchangeOAuthCallback("curio-oauth", "callback", null, null))
        assertFalse(shouldExchangeOAuthCallback("curio-oauth", "callback", null, ""))
        assertFalse(shouldExchange(Uri.EMPTY, null))
        assertFalse(shouldExchange(Uri.EMPTY, ""))
    }

    @Test
    fun savedUri_thatIsPrefixOrSuffix_stillExchanges() {
        val identity = "curio-oauth://callback?code=abcdef"
        val uri = Uri.parse(identity)
        val prefix = identity.dropLast(3)
        val suffix = identity.takeLast(10)
        assertTrue(identity.startsWith(prefix) && prefix != identity)
        assertTrue(identity.endsWith(suffix) && suffix != identity)
        assertTrue(shouldExchange(uri, prefix))
        assertTrue(shouldExchange(uri, suffix))

        val longer = identity + "&extra=1"
        assertTrue(longer.startsWith(identity))
        assertTrue(shouldExchange(uri, longer))
        assertTrue(shouldExchange(Uri.parse(longer), identity))

        val wrapped = "note-$identity"
        assertTrue(wrapped.endsWith(identity))
        assertTrue(shouldExchange(uri, wrapped))
        assertFalse(shouldExchange(uri, identity))
    }

    @Test
    fun trailingSlash_difference_exchangesWhenUriStringsDiffer() {
        val bare = Uri.parse("curio-oauth://callback?code=slash")
        val slashed = Uri.parse("curio-oauth://callback/?code=slash")
        val bareNoQuery = Uri.parse("curio-oauth://callback")
        val slashedNoQuery = Uri.parse("curio-oauth://callback/")
        assertNotEquals(bare.toString(), slashed.toString())
        assertNotEquals(bareNoQuery.toString(), slashedNoQuery.toString())
        assertEquals("callback", bare.host)
        assertEquals("callback", slashed.host)
        assertTrue(shouldExchange(slashed, bare.toString()))
        assertTrue(shouldExchange(bare, slashed.toString()))
        assertTrue(shouldExchange(slashedNoQuery, bareNoQuery.toString()))
        assertTrue(shouldExchange(bareNoQuery, slashedNoQuery.toString()))
        assertFalse(shouldExchange(slashed, slashed.toString()))
        assertFalse(shouldExchange(bare, bare.toString()))
    }

    @Test
    fun queryCode_differenceExchanges_identicalFullStringDoesNot() {
        val first = Uri.parse("curio-oauth://callback?code=one&state=same")
        val second = Uri.parse("curio-oauth://callback?code=two&state=same")
        val sameCodeDifferentState = Uri.parse("curio-oauth://callback?code=one&state=other")
        val rebuilt = Uri.parse(first.toString())
        assertNotEquals(first.toString(), second.toString())
        assertNotEquals(first.getQueryParameter("code"), second.getQueryParameter("code"))
        assertEquals(first.getQueryParameter("code"), sameCodeDifferentState.getQueryParameter("code"))
        assertNotEquals(first.toString(), sameCodeDifferentState.toString())
        assertEquals(first.toString(), rebuilt.toString())

        assertTrue(shouldExchange(second, first.toString()))
        assertTrue(shouldExchange(first, second.toString()))
        assertTrue(shouldExchange(sameCodeDifferentState, first.toString()))
        assertFalse(shouldExchange(rebuilt, first.toString()))
        assertFalse(shouldExchange(first, first.toString()))
        assertFalse(shouldExchange(second, second.toString()))
    }

    @Test
    fun userinfoFragmentAndEncoding_doNotWidenHost_andStillUseFullString() {
        val plain = Uri.parse("curio-oauth://callback?code=ui")
        val withUser = Uri.parse("curio-oauth://alice:secret@callback?code=ui")
        assertEquals("callback", withUser.host)
        assertEquals("alice:secret", withUser.userInfo)
        assertNotEquals(plain.toString(), withUser.toString())
        assertTrue(shouldExchange(withUser, null))
        assertTrue(shouldExchange(withUser, plain.toString()))
        assertFalse(shouldExchange(withUser, withUser.toString()))

        val userIsHostLabel = Uri.parse("curio-oauth://callback@evil.com?code=ui")
        val userAndPort = Uri.parse("curio-oauth://callback:443@evil.com/path?code=ui")
        assertEquals("evil.com", userIsHostLabel.host)
        assertNotEquals("callback", userAndPort.host)
        assertFalse(shouldExchange(userIsHostLabel, null))
        assertFalse(shouldExchange(userAndPort, null))

        val withFragment = Uri.parse("curio-oauth://callback?code=ui#section")
        val fragmentOnly = Uri.parse("curio-oauth://callback#code=hidden")
        assertEquals("section", withFragment.fragment)
        assertEquals("code=hidden", fragmentOnly.fragment)
        assertEquals("callback", withFragment.host)
        assertEquals("callback", fragmentOnly.host)
        assertNotEquals(plain.toString(), withFragment.toString())
        assertTrue(shouldExchange(withFragment, plain.toString()))
        assertTrue(shouldExchange(fragmentOnly, plain.toString()))
        assertFalse(shouldExchange(withFragment, withFragment.toString()))
        assertFalse(shouldExchange(fragmentOnly, fragmentOnly.toString()))

        val encodedDot = Uri.parse("curio-oauth://callback%2Eevil.com?code=enc")
        val encodedSlash = Uri.parse("curio-oauth://callback%2F.evil.com?code=enc")
        val encodedNul = Uri.parse("curio-oauth://callback%00.evil.com?code=enc")
        val doubleEncodedDot = Uri.parse("curio-oauth://callback%252Eevil.com?code=enc")
        assertNotEquals("callback", encodedDot.host)
        assertNotEquals("callback", encodedSlash.host)
        assertNotEquals("callback", encodedNul.host)
        assertNotEquals("callback", doubleEncodedDot.host)
        assertFalse(shouldExchange(encodedDot, null))
        assertFalse(shouldExchange(encodedSlash, null))
        assertFalse(shouldExchange(encodedNul, null))
        assertFalse(shouldExchange(doubleEncodedDot, null))

        val encodedCode = Uri.parse("curio-oauth://callback?code=%61%2Fb")
        val plainCode = Uri.parse("curio-oauth://callback?code=a/b")
        assertEquals("callback", encodedCode.host)
        assertEquals("curio-oauth", encodedCode.scheme)
        assertNotEquals(encodedCode.toString(), plainCode.toString())
        assertTrue(shouldExchange(encodedCode, null))
        assertTrue(shouldExchange(encodedCode, plainCode.toString()))
        assertFalse(shouldExchange(encodedCode, encodedCode.toString()))

        // %62 decodes to "b", so the parsed host is the real callback and this string exchanges once.
        val percentHost = Uri.parse("curio-oauth://call%62ack?code=enc")
        assertEquals("curio-oauth", percentHost.scheme)
        assertEquals("callback", percentHost.host)
        assertTrue(shouldExchange(percentHost, null))
        assertFalse(shouldExchange(percentHost, percentHost.toString()))
    }

    @Test
    fun curioOauthCallback_isNotAnHttpUrlWhoseHostIsCallback() {
        val custom = Uri.parse("curio-oauth://callback?code=same")
        val http = Uri.parse("http://callback?code=same")
        val https = Uri.parse("https://callback/oauth?code=same")
        val httpUser = Uri.parse("http://alice@callback?code=same")
        val httpEvil = Uri.parse("http://callback.evil.com?code=same")
        assertEquals("callback", custom.host)
        assertEquals("callback", http.host)
        assertEquals("callback", https.host)
        assertEquals("callback", httpUser.host)
        assertTrue(shouldExchange(custom, null))
        assertFalse(shouldExchange(http, null))
        assertFalse(shouldExchange(https, null))
        assertFalse(shouldExchange(httpUser, null))
        assertFalse(shouldExchange(httpEvil, null))
        assertTrue(shouldExchange(custom, http.toString()))
        assertFalse(shouldExchange(http, custom.toString()))
        assertFalse(shouldExchange(https, custom.toString()))
    }

    @Test
    fun sendIntent_onlyFreshLaunch_nonNullSavedStateNeverHandlesSend() {
        val callback = Uri.parse("curio-oauth://callback?code=live&state=s")
        val fresh: Bundle? = null
        assertTrue(shouldHandleSendIntent(hasSavedState(fresh)))
        assertTrue(shouldExchange(callback, fresh?.getString(HANDLED_OAUTH_CALLBACK_URI)))

        val empty = Bundle()
        assertFalse(shouldHandleSendIntent(hasSavedState(empty)))
        assertTrue(shouldExchange(callback, empty.getString(HANDLED_OAUTH_CALLBACK_URI)))

        val unrelated = Bundle().apply { putString("unrelated", callback.toString()) }
        assertFalse(shouldHandleSendIntent(hasSavedState(unrelated)))
        assertNull(unrelated.getString(HANDLED_OAUTH_CALLBACK_URI))
        assertTrue(shouldExchange(callback, unrelated.getString(HANDLED_OAUTH_CALLBACK_URI)))

        val recorded = Bundle().apply {
            putString(HANDLED_OAUTH_CALLBACK_URI, callback.toString())
        }
        assertFalse(shouldHandleSendIntent(hasSavedState(recorded)))
        assertFalse(shouldExchange(callback, recorded.getString(HANDLED_OAUTH_CALLBACK_URI)))

        val explicitNull = Bundle().apply { putString(HANDLED_OAUTH_CALLBACK_URI, null) }
        assertFalse(shouldHandleSendIntent(hasSavedState(explicitNull)))
        assertNull(explicitNull.getString(HANDLED_OAUTH_CALLBACK_URI))
        assertTrue(shouldExchange(callback, explicitNull.getString(HANDLED_OAUTH_CALLBACK_URI)))
    }

    @Test
    fun blankSavedHandledString_doesNotSuppress_nullDoesNotEither() {
        val uri = Uri.parse("curio-oauth://callback?code=blank")
        assertTrue(shouldExchange(uri, null))
        assertTrue(shouldExchange(uri, ""))
        assertNotEquals("", uri.toString())

        val missing = Bundle()
        val blank = Bundle().apply { putString(HANDLED_OAUTH_CALLBACK_URI, "") }
        val spaces = Bundle().apply { putString(HANDLED_OAUTH_CALLBACK_URI, "   ") }
        assertNull(missing.getString(HANDLED_OAUTH_CALLBACK_URI))
        assertEquals("", blank.getString(HANDLED_OAUTH_CALLBACK_URI))
        assertEquals("   ", spaces.getString(HANDLED_OAUTH_CALLBACK_URI))
        assertTrue(shouldExchange(uri, missing.getString(HANDLED_OAUTH_CALLBACK_URI)))
        assertTrue(shouldExchange(uri, blank.getString(HANDLED_OAUTH_CALLBACK_URI)))
        assertTrue(shouldExchange(uri, spaces.getString(HANDLED_OAUTH_CALLBACK_URI)))
        assertFalse(shouldExchange(uri, uri.toString()))

        assertFalse(shouldExchangeOAuthCallback("curio-oauth", "callback", "", null))
        assertFalse(shouldExchangeOAuthCallback("curio-oauth", "callback", "", ""))
        assertFalse(shouldExchangeOAuthCallback("curio-oauth", "callback", null, ""))
    }

    @Test
    fun eightKilobyteIdentity_equalSkips_unequalExchanges() {
        val filler = "a".repeat(8 * 1024)
        val flipped = filler.dropLast(1) + "b"
        assertEquals(8 * 1024, filler.length)
        assertEquals(filler.length, flipped.length)
        assertNotEquals(filler, flipped)

        val long = Uri.parse("curio-oauth://callback?code=$filler")
        val other = Uri.parse("curio-oauth://callback?code=$flipped")
        assertEquals("curio-oauth", long.scheme)
        assertEquals("callback", long.host)
        assertTrue(long.toString().length > 8 * 1024)
        assertNotEquals(long.toString(), other.toString())

        assertTrue(shouldExchange(long, null))
        assertTrue(shouldExchange(other, null))
        assertFalse(shouldExchange(long, long.toString()))
        assertFalse(shouldExchange(other, other.toString()))
        assertTrue(shouldExchange(other, long.toString()))
        assertTrue(shouldExchange(long, other.toString()))

        val prefix = long.toString().dropLast(1)
        assertTrue(long.toString().startsWith(prefix) && prefix != long.toString())
        assertTrue(shouldExchange(long, prefix))
        assertTrue(shouldExchange(other, prefix))
        val suffix = long.toString().takeLast(64)
        assertTrue(long.toString().endsWith(suffix) && suffix != long.toString())
        assertTrue(shouldExchange(long, suffix))
    }

    private fun shouldExchange(uri: Uri, savedHandledUri: String?): Boolean =
        shouldExchangeOAuthCallback(uri.scheme, uri.host, uri.toString(), savedHandledUri)

    /** Same expression [MainActivity.onCreate] passes: a recreate has a non-null bundle. */
    private fun hasSavedState(savedInstanceState: Bundle?): Boolean = savedInstanceState != null
}
