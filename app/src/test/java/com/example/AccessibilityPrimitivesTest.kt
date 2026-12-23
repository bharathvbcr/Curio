package com.example

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.assert
import androidx.compose.ui.test.assertHasClickAction
import androidx.compose.ui.test.assertIsOff
import androidx.compose.ui.test.assertIsOn
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.assertIsNotSelected
import androidx.compose.ui.test.assertTextContains
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import com.example.domain.model.AuthState
import com.example.ui.CurioRadioRow
import com.example.ui.CurioSectionHeader
import com.example.ui.CurioStatusBanner
import com.example.ui.CurioToggleRow
import com.example.ui.screens.auth.LoginScreen
import com.example.ui.theme.GlassTier
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * Verifies WCAG 2.2 semantic guarantees on shared Compose primitives:
 * - SC 4.1.2: merged CurioToggleRow (Role.Switch) and CurioRadioRow (Role.RadioButton)
 * - SC 1.3.1: CurioSectionHeader exposes heading()
 * - SC 4.1.3: CurioStatusBanner and LoginScreen error banner expose liveRegion
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "w400dp-h800dp")
class AccessibilityPrimitivesTest {

    @get:Rule
    val composeRule = createComposeRule()

    @Test
    fun `CurioToggleRow merges title and subtitle into a single Switch node`() {
        var checked by mutableStateOf(false)
        composeRule.setContent {
            MaterialTheme {
                CurioToggleRow(
                    title = "Material You Theme",
                    subtitle = "Toggle wallpaper-based dynamic colors",
                    checked = checked,
                    onCheckedChange = { checked = it },
                    testTag = "dynamic_color_switch"
                )
            }
        }

        val node = composeRule.onNodeWithTag("dynamic_color_switch")
        node.assert(SemanticsMatcher.expectValue(SemanticsProperties.Role, Role.Switch))
        node.assertTextContains("Material You Theme")
        node.assertTextContains("Toggle wallpaper-based dynamic colors")
        node.assertIsOff()
        node.assertHasClickAction()

        // Clicking toggles the merged row once (no duplicate inner Switch click handler).
        node.performClick()
        composeRule.waitForIdle()
        assertTrue("checked should toggle to true", checked)
        node.assertIsOn()

        // Ensure there is only one Switch role node in the tree (inner Switch has onCheckedChange = null).
        val switchNodes = composeRule.onAllNodes(
            SemanticsMatcher.expectValue(SemanticsProperties.Role, Role.Switch),
            useUnmergedTree = true
        ).fetchSemanticsNodes()
        assertEquals(1, switchNodes.size)
    }

    @Test
    fun `CurioRadioRow exposes merged RadioButton semantics inside selectableGroup`() {
        var selectedOption by mutableStateOf("system")
        composeRule.setContent {
            MaterialTheme {
                Column(modifier = Modifier.selectableGroup()) {
                    CurioRadioRow(
                        label = "System Aware",
                        selected = selectedOption == "system",
                        onClick = { selectedOption = "system" },
                        testTag = "radio_system"
                    )
                    CurioRadioRow(
                        label = "Dark Mode",
                        selected = selectedOption == "dark",
                        onClick = { selectedOption = "dark" },
                        testTag = "radio_dark"
                    )
                }
            }
        }

        val systemNode = composeRule.onNodeWithTag("radio_system")
        val darkNode = composeRule.onNodeWithTag("radio_dark")

        systemNode.assert(SemanticsMatcher.expectValue(SemanticsProperties.Role, Role.RadioButton))
        systemNode.assertTextContains("System Aware")
        systemNode.assertIsSelected()
        darkNode.assertIsNotSelected()

        darkNode.performClick()
        composeRule.waitForIdle()
        assertEquals("dark", selectedOption)
        darkNode.assertIsSelected()
        systemNode.assertIsNotSelected()

        // Only 2 RadioButton role nodes exist (inner RadioButtons have onClick = null).
        val radioNodes = composeRule.onAllNodes(
            SemanticsMatcher.expectValue(SemanticsProperties.Role, Role.RadioButton),
            useUnmergedTree = true
        ).fetchSemanticsNodes()
        assertEquals(2, radioNodes.size)
    }

    @Test
    fun `CurioSectionHeader exposes heading semantics`() {
        composeRule.setContent {
            MaterialTheme {
                CurioSectionHeader(text = "Aesthetics & Colors")
            }
        }

        composeRule.onNodeWithText("Aesthetics & Colors")
            .assert(SemanticsMatcher.keyIsDefined(SemanticsProperties.Heading))
    }

    @Test
    fun `CurioStatusBanner exposes polite and assertive liveRegion modes`() {
        composeRule.setContent {
            MaterialTheme {
                Column {
                    CurioStatusBanner(
                        tier = GlassTier.Solid,
                        liveRegionMode = LiveRegionMode.Polite,
                        modifier = Modifier
                    ) {
                        Text("Sync complete")
                    }
                    CurioStatusBanner(
                        tier = GlassTier.Solid,
                        liveRegionMode = LiveRegionMode.Assertive,
                        modifier = Modifier
                    ) {
                        Text("Sync failed")
                    }
                }
            }
        }

        composeRule.onNode(
            SemanticsMatcher.expectValue(SemanticsProperties.LiveRegion, LiveRegionMode.Polite)
        ).assertExists()

        composeRule.onNode(
            SemanticsMatcher.expectValue(SemanticsProperties.LiveRegion, LiveRegionMode.Assertive)
        ).assertExists()
    }

    @Test
    fun `LoginScreen error banner exposes assertive liveRegion and preserves testTag`() {
        composeRule.setContent {
            LoginScreen(
                state = AuthState.SignedOut,
                tier = GlassTier.Solid,
                onLoginClick = {},
                errorMessage = "Authentication failed"
            )
        }

        composeRule.onNodeWithTag("login_error_banner")
            .assert(SemanticsMatcher.expectValue(SemanticsProperties.LiveRegion, LiveRegionMode.Assertive))
        assertEquals(1, composeRule.onAllNodesWithTag("login_error_banner").fetchSemanticsNodes().size)
    }
}
