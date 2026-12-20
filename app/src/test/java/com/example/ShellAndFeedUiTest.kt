package com.example

import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.BarChart
import androidx.compose.material.icons.filled.Bookmarks
import androidx.compose.material.icons.filled.Psychology
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material.icons.filled.Workspaces
import androidx.compose.material.icons.outlined.BarChart
import androidx.compose.material.icons.outlined.Bookmarks
import androidx.compose.material.icons.outlined.Workspaces
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsNotSelected
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import com.example.ui.components.GlassBottomBar
import com.example.ui.components.GlassNavigationItem
import com.example.ui.components.GlassTopBar
import com.example.ui.theme.BookmarkTheme
import com.example.ui.theme.GlassTier
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * Compose UI tests for the simplified 4-tab navigation bar and top-bar Settings/Back chrome
 * verified at a narrow 360dp viewport width.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "w360dp-h800dp")
class ShellAndFeedUiTest {

    @get:Rule
    val composeRule = createComposeRule()

    private val fourTabs = listOf(
        GlassNavigationItem(
            selectedIcon = Icons.Filled.Bookmarks,
            unselectedIcon = Icons.Outlined.Bookmarks,
            label = "Bookmarks",
            route = "bookmarks"
        ),
        GlassNavigationItem(
            selectedIcon = Icons.Filled.Workspaces,
            unselectedIcon = Icons.Outlined.Workspaces,
            label = "Spaces",
            route = "spaces"
        ),
        GlassNavigationItem(
            selectedIcon = Icons.Filled.BarChart,
            unselectedIcon = Icons.Outlined.BarChart,
            label = "Insights",
            route = "insights"
        ),
        GlassNavigationItem(
            selectedIcon = Icons.Filled.Psychology,
            unselectedIcon = Icons.Filled.Psychology,
            label = "Curio AI",
            route = "chat"
        )
    )

    @Test
    fun `four-tab bottom bar shows persistent labels for all tabs at 360dp and navigates on click`() {
        var currentRoute by mutableStateOf("bookmarks")

        composeRule.setContent {
            BookmarkTheme(darkTheme = false, dynamicColor = false) {
                GlassBottomBar(
                    items = fourTabs,
                    currentRoute = currentRoute,
                    tier = GlassTier.Solid,
                    onNavigate = { currentRoute = it }
                )
            }
        }

        // All four tab labels must be persistently visible even when unselected.
        composeRule.onNodeWithText("Bookmarks").assertIsDisplayed().assertIsSelected()
        composeRule.onNodeWithText("Spaces").assertIsDisplayed().assertIsNotSelected()
        composeRule.onNodeWithText("Insights").assertIsDisplayed().assertIsNotSelected()
        composeRule.onNodeWithText("Curio AI").assertIsDisplayed().assertIsNotSelected()

        // Clicking Insights selects it while keeping all four labels visible.
        composeRule.onNodeWithText("Insights").performClick()
        assertEquals("insights", currentRoute)
        composeRule.onNodeWithText("Insights").assertIsSelected()
        composeRule.onNodeWithText("Bookmarks").assertIsDisplayed().assertIsNotSelected()
        composeRule.onNodeWithText("Spaces").assertIsDisplayed().assertIsNotSelected()
        composeRule.onNodeWithText("Curio AI").assertIsDisplayed().assertIsNotSelected()

        // Clicking Curio AI selects it.
        composeRule.onNodeWithText("Curio AI").performClick()
        assertEquals("chat", currentRoute)
        composeRule.onNodeWithText("Curio AI").assertIsSelected()
    }

    @Test
    fun `top bar renders trailing settings action on tabs and back button on settings`() {
        var inSettings by mutableStateOf(false)
        var settingsOpened = false
        var backPressed = false

        composeRule.setContent {
            BookmarkTheme(darkTheme = false, dynamicColor = false) {
                GlassTopBar(
                    title = if (inSettings) "Settings" else "Insights",
                    tier = GlassTier.Solid,
                    navigationIcon = if (inSettings) {
                        {
                            IconButton(
                                onClick = {
                                    backPressed = true
                                    inSettings = false
                                },
                                modifier = Modifier.testTag("settings_back_button")
                            ) {
                                Icon(
                                    imageVector = Icons.AutoMirrored.Filled.ArrowBack,
                                    contentDescription = "Back"
                                )
                            }
                        }
                    } else null,
                    actions = if (!inSettings) {
                        {
                            IconButton(
                                onClick = {
                                    settingsOpened = true
                                    inSettings = true
                                },
                                modifier = Modifier.testTag("topbar_settings_button")
                            ) {
                                Icon(
                                    imageVector = Icons.Filled.Settings,
                                    contentDescription = "Settings"
                                )
                            }
                        }
                    } else null
                )
            }
        }

        composeRule.onNodeWithText("Insights").assertIsDisplayed()
        composeRule.onNodeWithTag("topbar_settings_button").assertIsDisplayed().performClick()
        assertTrue("Settings button should trigger callback", settingsOpened)

        composeRule.onNodeWithText("Settings").assertIsDisplayed()
        composeRule.onNodeWithTag("settings_back_button").assertIsDisplayed().performClick()
        assertTrue("Back button should trigger callback", backPressed)
        composeRule.onNodeWithText("Insights").assertIsDisplayed()
    }
}
