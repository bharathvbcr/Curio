package com.example

import androidx.compose.material3.MaterialTheme
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.test.assertHeightIsAtLeast
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertWidthIsAtLeast
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.unit.dp
import com.example.domain.model.Bookmark
import com.example.domain.model.RuleField
import com.example.domain.model.RuleMatch
import com.example.domain.model.RuleOp
import com.example.domain.model.Space
import com.example.domain.model.SpaceRule
import com.example.domain.model.SpaceRules
import com.example.ui.ReaderViewScreen
import com.example.ui.SpaceEditorDialog
import com.example.ui.XaiKeyCheck
import com.example.ui.XaiKeyOrigin
import com.example.ui.XaiKeyStatus
import com.example.ui.XaiKeyStatusRow
import com.example.ui.theme.GlassTier
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * Verifies WCAG 2.2 SC 2.5.8 / Material 48x48 dp minimum touch targets for the controls
 * expanded across SettingsScreen, ReaderViewScreen, and CurioSpacesScreen.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "w400dp-h800dp")
class TouchTargetAccessibilityTest {

    @get:Rule
    val composeRule = createComposeRule()

    @Test
    fun `xai key retry button meets 48dp minimum touch target and fires callback`() {
        var retried = false
        composeRule.setContent {
            MaterialTheme {
                XaiKeyStatusRow(
                    keyStatus = XaiKeyStatus.Present(
                        origin = XaiKeyOrigin.LOADED_FROM_STORAGE,
                        check = XaiKeyCheck.Unreachable
                    ),
                    statusColor = Color(0xFFFFA000),
                    statusText = "Key loaded from encrypted storage — couldn't reach xAI to verify it.",
                    onRetry = { retried = true }
                )
            }
        }

        val retryNode = composeRule.onNodeWithTag("xai_key_retry")
        retryNode.assertIsDisplayed()
        retryNode.assertWidthIsAtLeast(48.dp)
        retryNode.assertHeightIsAtLeast(48.dp)
        retryNode.performClick()
        assertTrue("onRetry callback should fire", retried)
    }

    @Test
    fun `reader view clickable bookmark URL meets 48dp minimum touch target`() {
        val url = "https://example.com/curio-article"
        val bookmark = Bookmark(
            id = "b1",
            text = "Body content for reader view test.",
            createdAt = 1_700_000_000_000L,
            userId = "u1",
            title = "Accessible Reader Test",
            url = url
        )

        composeRule.setContent {
            ReaderViewScreen(
                bookmark = bookmark,
                onClose = {},
                tier = GlassTier.Solid,
                darkTheme = false,
                dynamicColor = false
            )
        }

        val urlNode = composeRule.onNodeWithText(url)
        urlNode.assertIsDisplayed()
        urlNode.assertWidthIsAtLeast(48.dp)
        urlNode.assertHeightIsAtLeast(48.dp)
    }

    @Test
    fun `space editor remove rule button meets 48dp minimum touch target and removes rule`() {
        val space = Space(
            id = "s1",
            userId = "u1",
            name = "Research",
            color = 0xFF6750A4,
            icon = "science",
            createdAt = 1_700_000_000_000L,
            rules = SpaceRules(
                match = RuleMatch.ANY,
                autoFile = true,
                rules = listOf(SpaceRule(RuleField.TAG, RuleOp.CONTAINS, "ml"))
            )
        )

        composeRule.setContent {
            MaterialTheme {
                SpaceEditorDialog(
                    existing = space,
                    tier = GlassTier.Solid,
                    onDismiss = {},
                    onConfirm = { _, _, _, _, _, _ -> }
                )
            }
        }

        val removeRuleNode = composeRule.onNodeWithContentDescription("Remove rule")
        removeRuleNode.performScrollTo()
        removeRuleNode.assertIsDisplayed()
        removeRuleNode.assertWidthIsAtLeast(48.dp)
        removeRuleNode.assertHeightIsAtLeast(48.dp)
        removeRuleNode.performClick()
        composeRule.onNodeWithContentDescription("Remove rule").assertDoesNotExist()
    }
}
