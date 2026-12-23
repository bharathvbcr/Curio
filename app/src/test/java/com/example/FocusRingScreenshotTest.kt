package com.example

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Bookmarks
import androidx.compose.material.icons.filled.Explore
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material.icons.outlined.Bookmarks
import androidx.compose.material.icons.outlined.Explore
import androidx.compose.material.icons.outlined.Settings
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.InputModeManager
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.requestFocus
import androidx.compose.ui.unit.dp
import com.example.ui.components.CurioGlassButton
import com.example.ui.components.CurioGlassSurface
import com.example.ui.components.CurioSelectableChip
import com.example.ui.components.GlassBottomBar
import com.example.ui.components.GlassNavigationItem
import com.example.ui.components.LiquidGlassFab
import com.example.ui.theme.BookmarkTheme
import com.example.ui.theme.GlassTier
import com.github.takahirom.roborazzi.RobolectricDeviceQualifiers
import com.github.takahirom.roborazzi.captureRoboImage
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(qualifiers = RobolectricDeviceQualifiers.Pixel8, sdk = [36])
class FocusRingScreenshotTest {

    @get:Rule
    val composeTestRule = createComposeRule()

    private val navItems = listOf(
        GlassNavigationItem(Icons.Filled.Bookmarks, Icons.Outlined.Bookmarks, "Feed", "feed"),
        GlassNavigationItem(Icons.Filled.Explore, Icons.Outlined.Explore, "Spaces", "spaces"),
        GlassNavigationItem(Icons.Filled.Settings, Icons.Outlined.Settings, "Settings", "settings")
    )

    @Composable
    private fun FocusShowcase(
        darkTheme: Boolean,
        fabRequester: FocusRequester,
        buttonRequester: FocusRequester,
        chipRequester: FocusRequester,
        surfaceRequester: FocusRequester
    ) {
        BookmarkTheme(darkTheme = darkTheme) {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(MaterialTheme.colorScheme.background)
                    .padding(24.dp),
                verticalArrangement = Arrangement.spacedBy(20.dp),
                horizontalAlignment = Alignment.CenterHorizontally
            ) {
                Text(
                    text = if (darkTheme) "Curio Focus Ring — Dark Theme" else "Curio Focus Ring — Light Theme",
                    style = MaterialTheme.typography.titleMedium.copy(fontWeight = FontWeight.Bold),
                    color = MaterialTheme.colorScheme.onBackground
                )

                Row(
                    horizontalArrangement = Arrangement.spacedBy(16.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    LiquidGlassFab(
                        onClick = {},
                        tier = GlassTier.Full,
                        modifier = Modifier
                            .focusRequester(fabRequester)
                            .testTag("showcase_fab")
                    )
                    CurioGlassButton(
                        onClick = {},
                        tier = GlassTier.Full,
                        shape = RoundedCornerShape(16.dp),
                        contentColor = MaterialTheme.colorScheme.primary,
                        modifier = Modifier
                            .focusRequester(buttonRequester)
                            .testTag("showcase_button")
                    ) {
                        Text("OPEN SETTINGS", fontWeight = FontWeight.Bold)
                    }
                }

                Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                    CurioSelectableChip(
                        selected = true,
                        onClick = {},
                        containerColor = MaterialTheme.colorScheme.primary.copy(alpha = 0.18f),
                        borderColor = MaterialTheme.colorScheme.primary.copy(alpha = 0.55f),
                        modifier = Modifier
                            .focusRequester(chipRequester)
                            .testTag("showcase_chip")
                    ) {
                        Text("Favorites", color = MaterialTheme.colorScheme.primary, fontWeight = FontWeight.Bold)
                    }
                    CurioSelectableChip(
                        selected = false,
                        onClick = {},
                        containerColor = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.06f)
                    ) {
                        Text("Read later", color = MaterialTheme.colorScheme.onSurface)
                    }
                }

                CurioGlassSurface(
                    tier = GlassTier.Full,
                    shape = RoundedCornerShape(22.dp),
                    onClick = {},
                    modifier = Modifier
                        .fillMaxWidth()
                        .focusRequester(surfaceRequester)
                        .testTag("showcase_surface")
                ) {
                    Column(modifier = Modifier.padding(16.dp)) {
                        Text(
                            text = "Bookmark Card Surface",
                            style = MaterialTheme.typography.titleSmall.copy(fontWeight = FontWeight.Bold),
                            color = MaterialTheme.colorScheme.onSurface
                        )
                        Text(
                            text = "Two-layer focus ring matches 22dp card corners on translucent glass.",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.7f)
                        )
                    }
                }

                GlassBottomBar(
                    items = navItems,
                    currentRoute = "feed",
                    tier = GlassTier.Full,
                    onNavigate = {}
                )
            }
        }
    }

    private fun focusAndCapture(
        darkTheme: Boolean,
        targetTag: String,
        targetRequesterSelector: (FocusRequester, FocusRequester, FocusRequester, FocusRequester) -> FocusRequester,
        filePath: String
    ) {
        val fabRequester = FocusRequester()
        val buttonRequester = FocusRequester()
        val chipRequester = FocusRequester()
        val surfaceRequester = FocusRequester()

        var inputModeManager: InputModeManager? = null
        composeTestRule.setContent {
            inputModeManager = LocalInputModeManager.current
            FocusShowcase(
                darkTheme = darkTheme,
                fabRequester = fabRequester,
                buttonRequester = buttonRequester,
                chipRequester = chipRequester,
                surfaceRequester = surfaceRequester
            )
        }
        composeTestRule.waitForIdle()
        composeTestRule.runOnUiThread {
            inputModeManager?.requestInputMode(InputMode.Keyboard)
            targetRequesterSelector(fabRequester, buttonRequester, chipRequester, surfaceRequester).requestFocus()
        }
        composeTestRule.waitForIdle()
        composeTestRule.onNodeWithTag(targetTag).assertIsFocused()
        composeTestRule.onRoot().captureRoboImage(filePath = filePath)
    }

    @Test
    fun focusRing_darkTheme_fabFocused() {
        focusAndCapture(
            darkTheme = true,
            targetTag = "showcase_fab",
            targetRequesterSelector = { fab, _, _, _ -> fab },
            filePath = "src/test/screenshots/focus_ring_dark_fab.png"
        )
    }

    @Test
    fun focusRing_lightTheme_fabFocused() {
        focusAndCapture(
            darkTheme = false,
            targetTag = "showcase_fab",
            targetRequesterSelector = { fab, _, _, _ -> fab },
            filePath = "src/test/screenshots/focus_ring_light_fab.png"
        )
    }

    @Test
    fun focusRing_darkTheme_surfaceFocused() {
        focusAndCapture(
            darkTheme = true,
            targetTag = "showcase_surface",
            targetRequesterSelector = { _, _, _, surface -> surface },
            filePath = "src/test/screenshots/focus_ring_dark_surface.png"
        )
    }

    @Test
    fun focusRing_lightTheme_chipFocused() {
        focusAndCapture(
            darkTheme = false,
            targetTag = "showcase_chip",
            targetRequesterSelector = { _, _, chip, _ -> chip },
            filePath = "src/test/screenshots/focus_ring_light_chip.png"
        )
    }
}
