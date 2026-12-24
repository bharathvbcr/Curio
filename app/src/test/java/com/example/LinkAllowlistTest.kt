package com.example

import android.app.Application
import com.example.notifications.reminderLinkUri
import com.example.ui.safeOAuthUri
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * The OAuth browser launcher (MainActivity) and reminder notifications (CurioNotifier) hand URLs to
 * ACTION_VIEW, so they must go through the shared http(s) allowlist like the reader view does.
 */
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class)
class LinkAllowlistTest {

    private val hostile = listOf(
        null,
        "",
        "   ",
        "javascript:alert(1)",
        "intent://scan/#Intent;scheme=zxing;end",
        "file:///data/data/com.example/databases/curio_database",
        "content://com.example.provider/secret",
        "market://details?id=evil",
        "data:text/html,<script>alert(1)</script>",
        "https://",
        "https:example.com",
        "example.com",
    )

    @Test
    fun `reminder links allow http and https only`() {
        assertEquals("https://example.com/a?b=1", reminderLinkUri("https://example.com/a?b=1")?.toString())
        assertEquals("http://example.com", reminderLinkUri("  http://example.com  ")?.toString())
        assertEquals("https://example.com/x", reminderLinkUri("HTTPS://example.com/x")?.toString())
        hostile.forEach { assertNull("expected rejection for $it", reminderLinkUri(it)) }
    }

    @Test
    fun `OAuth launcher allows https only`() {
        val authorize = "https://twitter.com/i/oauth2/authorize?response_type=code&client_id=abc"
        assertEquals(authorize, safeOAuthUri(authorize)?.toString())
        assertNull(safeOAuthUri("http://twitter.com/i/oauth2/authorize?client_id=abc"))
        hostile.forEach { assertNull("expected rejection for $it", safeOAuthUri(it)) }
    }
}
