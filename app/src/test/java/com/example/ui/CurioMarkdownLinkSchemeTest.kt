package com.example.ui

import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.UriHandler
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "w400dp-h800dp")
class CurioMarkdownLinkSchemeTest {

    @get:Rule
    val composeRule = createComposeRule()

    @Test
    fun `only http and https markdown links dispatch to LocalUriHandler`() {
        val dispatched = mutableListOf<String>()
        val recordingHandler = object : UriHandler {
            override fun openUri(uri: String) {
                dispatched.add(uri)
            }
        }

        val markdown = listOf(
            "[Safe link](https://example.com/ok)",
            "[Check details](curio-oauth://callback?state=marker&code=marker)",
            "[Call support](tel:5550100)",
            "[Send text](sms:5550100)",
            "[Open intent](intent://scan/#Intent;scheme=zxing;package=com.example;end)",
            "[Local file](file:///etc/passwd)",
            "[Run script](javascript:void)"
        ).joinToString("\n")

        composeRule.setContent {
            CompositionLocalProvider(LocalUriHandler provides recordingHandler) {
                MarkdownText(markdown = markdown)
            }
        }

        composeRule.onNodeWithText("Safe link").assertIsDisplayed().performClick()
        composeRule.onNodeWithText("Check details").assertIsDisplayed().performClick()
        composeRule.onNodeWithText("Call support").assertIsDisplayed().performClick()
        composeRule.onNodeWithText("Send text").assertIsDisplayed().performClick()
        composeRule.onNodeWithText("Open intent").assertIsDisplayed().performClick()
        composeRule.onNodeWithText("Local file").assertIsDisplayed().performClick()
        composeRule.onNodeWithText("Run script").assertIsDisplayed().performClick()

        assertEquals(listOf("https://example.com/ok"), dispatched)
    }

    @Test
    fun `http and case-insensitive scheme links remain clickable while malformed links render as plain text`() {
        val dispatched = mutableListOf<String>()
        val recordingHandler = object : UriHandler {
            override fun openUri(uri: String) {
                dispatched.add(uri)
            }
        }

        val markdown = listOf(
            "[Plain HTTP](http://example.org/docs)",
            "[Uppercase HTTPS](HTTPS://EXAMPLE.COM/path?q=1)",
            "[Uppercase HTTP](HTTP://example.net/item)",
            "[Empty host](https:///no-host)",
            "[Malformed brackets](https://example.com/[bad])",
            "[Embedded space](https://example.com/has space)"
        ).joinToString("\n")

        composeRule.setContent {
            CompositionLocalProvider(LocalUriHandler provides recordingHandler) {
                MarkdownText(markdown = markdown)
            }
        }

        composeRule.onNodeWithText("Plain HTTP").assertIsDisplayed().performClick()
        composeRule.onNodeWithText("Uppercase HTTPS").assertIsDisplayed().performClick()
        composeRule.onNodeWithText("Uppercase HTTP").assertIsDisplayed().performClick()
        composeRule.onNodeWithText("Empty host").assertIsDisplayed().performClick()
        composeRule.onNodeWithText("Malformed brackets").assertIsDisplayed().performClick()
        composeRule.onNodeWithText("Embedded space").assertIsDisplayed().performClick()

        assertEquals(
            listOf(
                "http://example.org/docs",
                "HTTPS://EXAMPLE.COM/path?q=1",
                "HTTP://example.net/item"
            ),
            dispatched
        )
    }

    @Test
    fun `isSafeMarkdownUrl validates schemes hosts whitespace and control characters`() {
        assertTrue(isSafeMarkdownUrl("https://example.com/ok"))
        assertTrue(isSafeMarkdownUrl("http://example.com"))
        assertTrue(isSafeMarkdownUrl("HTTPS://EXAMPLE.COM/a/b?x=1#top"))
        assertTrue(isSafeMarkdownUrl("HTTP://127.0.0.1:8080/test"))
        assertTrue(isSafeMarkdownUrl("https://[::1]/ipv6"))

        assertFalse(isSafeMarkdownUrl(""))
        assertFalse(isSafeMarkdownUrl("   "))
        assertFalse(isSafeMarkdownUrl(" https://example.com"))
        assertFalse(isSafeMarkdownUrl("https://example.com "))
        assertFalse(isSafeMarkdownUrl("https://example.com/a b"))
        assertFalse(isSafeMarkdownUrl("https://example.com/\u0000null"))
        assertFalse(isSafeMarkdownUrl("\u0007https://example.com"))
        assertFalse(isSafeMarkdownUrl("https://"))
        assertFalse(isSafeMarkdownUrl("https:///path"))
        assertFalse(isSafeMarkdownUrl("http:opaque.example.com"))
        assertFalse(isSafeMarkdownUrl("https://example.com/[unescaped]"))
        assertFalse(isSafeMarkdownUrl("//example.com/protocol-relative"))
        assertFalse(isSafeMarkdownUrl("/relative/path"))
        assertFalse(isSafeMarkdownUrl("curio-oauth://callback?state=marker&code=marker"))
        assertFalse(isSafeMarkdownUrl("tel:5550100"))
        assertFalse(isSafeMarkdownUrl("sms:5550100"))
        assertFalse(isSafeMarkdownUrl("intent://scan/#Intent;end"))
        assertFalse(isSafeMarkdownUrl("file:///etc/passwd"))
        assertFalse(isSafeMarkdownUrl("javascript:alert(1)"))
        assertFalse(isSafeMarkdownUrl("JAVASCRIPT:alert(1)"))
    }
}
