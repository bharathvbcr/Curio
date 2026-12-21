package com.example

import android.app.Application
import android.content.Intent
import androidx.activity.ComponentActivity
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import com.example.domain.model.Bookmark
import com.example.ui.ReaderViewScreen
import com.example.ui.theme.GlassTier
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows
import org.robolectric.annotation.Config

/** Regression tests ensuring ReaderViewScreen only dispatches http(s) URLs. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "w400dp-h800dp", application = Application::class)
class ReaderViewUrlSafetyTest {

    @get:Rule
    val composeRule = createAndroidComposeRule<ComponentActivity>()

    private fun sampleBookmark(url: String) = Bookmark(
        id = "reader-1",
        text = "Sample bookmark body text",
        title = "Sample Title",
        url = url,
        createdAt = 1_700_000_000_000L,
        userId = "u1"
    )

    @Test
    fun `tapping https and http links in ReaderViewScreen opens browser intent`() {
        val validUrl = "https://example.com/article?id=42"
        composeRule.setContent {
            ReaderViewScreen(
                bookmark = sampleBookmark(validUrl),
                onClose = {},
                tier = GlassTier.Solid,
                darkTheme = false,
                dynamicColor = false
            )
        }

        composeRule.onNodeWithText(validUrl).assertIsDisplayed().performClick()
        val started = Shadows.shadowOf(composeRule.activity).nextStartedActivity
        assertNotNull("Valid https link should launch ACTION_VIEW", started)
        assertEquals(Intent.ACTION_VIEW, started.action)
        assertEquals(validUrl, started.dataString)
    }

    @Test
    fun `tapping uppercase HTTPS link in ReaderViewScreen opens normalized https intent`() {
        val validUrl = "HTTPS://example.com/upper"
        composeRule.setContent {
            ReaderViewScreen(
                bookmark = sampleBookmark(validUrl),
                onClose = {},
                tier = GlassTier.Solid,
                darkTheme = false,
                dynamicColor = false
            )
        }

        composeRule.onNodeWithText(validUrl).assertIsDisplayed().performClick()
        val started = Shadows.shadowOf(composeRule.activity).nextStartedActivity
        assertNotNull("Uppercase HTTPS link should launch ACTION_VIEW", started)
        assertEquals(Intent.ACTION_VIEW, started.action)
        assertEquals("https", started.data?.scheme)
        assertEquals("example.com", started.data?.host)
    }

    @Test
    fun `tapping custom scheme link in ReaderViewScreen is blocked`() {
        assertHostileUrlBlocked("curio-test-scheme://example/action")
    }

    @Test
    fun `tapping tel link in ReaderViewScreen is blocked`() {
        assertHostileUrlBlocked("tel:5550100")
    }

    @Test
    fun `tapping file link in ReaderViewScreen is blocked`() {
        assertHostileUrlBlocked("file:///etc/passwd")
    }

    @Test
    fun `tapping intent link in ReaderViewScreen is blocked`() {
        assertHostileUrlBlocked("intent://scan/#Intent;scheme=zxing;package=com.google.zxing.client.android;end")
    }

    @Test
    fun `tapping javascript link in ReaderViewScreen is blocked`() {
        assertHostileUrlBlocked("javascript:alert(1)")
    }

    private fun assertHostileUrlBlocked(hostileUrl: String) {
        composeRule.setContent {
            ReaderViewScreen(
                bookmark = sampleBookmark(hostileUrl),
                onClose = {},
                tier = GlassTier.Solid,
                darkTheme = false,
                dynamicColor = false
            )
        }

        composeRule.onNodeWithText(hostileUrl).assertIsDisplayed().performClick()
        val started = Shadows.shadowOf(composeRule.activity).nextStartedActivity
        assertNull("Hostile URL '$hostileUrl' must not launch an Activity", started)
    }
}
