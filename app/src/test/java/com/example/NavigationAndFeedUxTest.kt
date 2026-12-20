package com.example

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.BarChart
import androidx.compose.material.icons.filled.Bookmarks
import androidx.compose.material.icons.filled.Psychology
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material.icons.filled.Workspaces
import androidx.compose.material.icons.outlined.Bookmarks
import androidx.compose.material.icons.outlined.Workspaces
import androidx.compose.material3.MaterialTheme
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performClick
import androidx.compose.ui.unit.dp
import com.example.ui.DrawerNavRow
import com.example.ui.XAccountCard
import com.example.ui.components.GlassBottomBar
import com.example.ui.components.GlassNavigationItem
import com.example.ui.theme.BookmarkTheme
import com.example.ui.theme.GlassTier
import com.github.takahirom.roborazzi.RobolectricDeviceQualifiers
import com.github.takahirom.roborazzi.captureRoboImage
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(qualifiers = RobolectricDeviceQualifiers.Pixel8, sdk = [34])
class NavigationAndFeedUxTest {

    @get:Rule
    val composeRule = createComposeRule()

    private val bottomBarItems = listOf(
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
            selectedIcon = Icons.Filled.Psychology,
            unselectedIcon = Icons.Filled.Psychology,
            label = "Curio AI",
            route = "chatbot"
        )
    )

    @Test
    fun `GlassBottomBar shows persistent labels for all tabs in selected and unselected states`() {
        var navigatedRoute: String? = null
        composeRule.setContent {
            BookmarkTheme(darkTheme = true, dynamicColor = false) {
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .background(MaterialTheme.colorScheme.background)
                        .padding(vertical = 12.dp)
                ) {
                    GlassBottomBar(
                        items = bottomBarItems,
                        currentRoute = "bookmarks",
                        tier = GlassTier.Solid,
                        onNavigate = { navigatedRoute = it }
                    )
                }
            }
        }

        // All three labels must be visible simultaneously (selected + unselected tabs).
        composeRule.onNodeWithText("Bookmarks").assertIsDisplayed()
        composeRule.onNodeWithText("Spaces").assertIsDisplayed()
        composeRule.onNodeWithText("Curio AI").assertIsDisplayed()

        composeRule.onRoot().captureRoboImage(filePath = "/tmp/glass_bottom_bar.png")

        composeRule.onNodeWithText("Spaces").performClick()
        assertEquals("spaces", navigatedRoute)
    }

    @Test
    fun `Drawer Settings row and XAccountCard open Settings with accessible cue`() {
        var settingsRowClicks = 0
        var accountCardClicks = 0

        composeRule.setContent {
            BookmarkTheme(darkTheme = true, dynamicColor = false) {
                Column(
                    modifier = Modifier
                        .width(310.dp)
                        .background(MaterialTheme.colorScheme.background)
                        .padding(20.dp),
                    verticalArrangement = Arrangement.spacedBy(12.dp)
                ) {
                    DrawerNavRow(
                        icon = Icons.Filled.Bookmarks,
                        label = "My Bookmarks",
                        selected = true,
                        onClick = {}
                    )
                    DrawerNavRow(
                        icon = Icons.Filled.Workspaces,
                        label = "Spaces",
                        selected = false,
                        onClick = {}
                    )
                    DrawerNavRow(
                        icon = Icons.Filled.BarChart,
                        label = "Insights",
                        selected = false,
                        onClick = {}
                    )
                    DrawerNavRow(
                        icon = Icons.Filled.Psychology,
                        label = "Curio AI Chat",
                        selected = false,
                        onClick = {}
                    )
                    DrawerNavRow(
                        icon = Icons.Filled.Settings,
                        label = "Settings",
                        selected = false,
                        onClick = { settingsRowClicks++ }
                    )
                    XAccountCard(
                        name = "Ada Lovelace",
                        username = "ada",
                        userId = "42",
                        tier = GlassTier.Solid,
                        onClick = { accountCardClicks++ }
                    )
                }
            }
        }

        composeRule.onNodeWithText("Settings").assertIsDisplayed()
        composeRule.onNodeWithText("Settings").performClick()
        assertEquals(1, settingsRowClicks)

        composeRule.onNodeWithContentDescription("Ada Lovelace, @ada. Open Settings")
            .assertIsDisplayed()
            .performClick()
        assertTrue("XAccountCard should invoke onClick", accountCardClicks == 1)

        composeRule.onRoot().captureRoboImage(filePath = "/tmp/drawer_settings_and_account_card.png")
    }
}
