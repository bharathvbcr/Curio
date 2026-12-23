package com.example

import android.provider.Settings
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.assertHasNoClickAction
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.unit.dp
import androidx.test.core.app.ApplicationProvider
import com.example.ui.SlideUpCard
import com.example.ui.components.CurioGlassButton
import com.example.ui.components.CurioGlassSurface
import com.example.ui.components.CurioSelectableChip
import com.example.ui.components.SwipeRevealActions
import com.example.ui.theme.BookmarkTheme
import com.example.ui.theme.FocusOnlyIndication
import com.example.ui.theme.GlassTier
import com.example.ui.theme.LocalReduceMotion
import com.example.ui.theme.bounceScale
import com.example.ui.theme.focusRing
import com.example.ui.theme.pressBounce
import com.example.ui.theme.rememberReduceMotion
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "w400dp-h800dp")
class FocusRingAndReduceMotionTest {

    @get:Rule
    val composeRule = createComposeRule()

    @Test
    fun `FocusOnlyIndication value equality holds for IndicationNodeFactory contract`() {
        val a = FocusOnlyIndication(shape = CircleShape, color = Color.Magenta, haloColor = Color.Black)
        val b = FocusOnlyIndication(shape = CircleShape, color = Color.Magenta, haloColor = Color.Black)
        val c = FocusOnlyIndication(shape = RoundedCornerShape(12.dp), color = Color.Magenta, haloColor = Color.Black)
        assertEquals(a, b)
        assertEquals(a.hashCode(), b.hashCode())
        assertNotEquals(a, c)
    }

    @Test
    fun `BookmarkTheme LocalReduceMotion updates live via ContentObserver without restarting`() {
        val context = ApplicationProvider.getApplicationContext<android.content.Context>()
        val uri = Settings.Global.getUriFor(Settings.Global.ANIMATOR_DURATION_SCALE)
        Settings.Global.putFloat(context.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f)

        var observedReduceMotion = true
        var observedHelper = true
        composeRule.setContent {
            BookmarkTheme {
                observedReduceMotion = LocalReduceMotion.current
                observedHelper = rememberReduceMotion()
                Text("reduce=$observedReduceMotion")
            }
        }
        composeRule.waitForIdle()
        assertFalse("Expected reduceMotion=false when ANIMATOR_DURATION_SCALE=1f", observedReduceMotion)
        assertFalse("rememberReduceMotion() should mirror LocalReduceMotion", observedHelper)

        // Flip system setting to 0f and notify ContentObserver live.
        composeRule.runOnUiThread {
            Settings.Global.putFloat(context.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 0f)
            context.contentResolver.notifyChange(uri, null)
            shadowOf(android.os.Looper.getMainLooper()).idle()
        }
        composeRule.waitForIdle()
        assertTrue("Expected LocalReduceMotion to update live to true", observedReduceMotion)
        assertTrue("rememberReduceMotion() should update live to true", observedHelper)

        // Flip back to 1f and verify it recovers live.
        composeRule.runOnUiThread {
            Settings.Global.putFloat(context.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f)
            context.contentResolver.notifyChange(uri, null)
            shadowOf(android.os.Looper.getMainLooper()).idle()
        }
        composeRule.waitForIdle()
        assertFalse("Expected LocalReduceMotion to update live back to false", observedReduceMotion)
    }

    @Test
    fun `pressBounce and bounceScale produce zero scale change when LocalReduceMotion is true`() {
        var pressWidthWhileDown = 0f
        var pressWidthIdle = 0f
        var bounceWidthActive = 0f
        var bounceWidthInactive = 0f
        val activeState = mutableStateOf(false)

        composeRule.setContent {
            BookmarkTheme {
                CompositionLocalProvider(LocalReduceMotion provides true) {
                    Column {
                        Box(
                            modifier = Modifier
                                .size(100.dp)
                                .pressBounce(pressedScale = 0.70f, haptic = false) {}
                                .onGloballyPositioned { coords ->
                                    val w = coords.boundsInRoot().width
                                    if (pressWidthIdle == 0f) pressWidthIdle = w
                                    pressWidthWhileDown = w
                                }
                                .testTag("press_box")
                        )
                        Box(
                            modifier = Modifier
                                .size(100.dp)
                                .bounceScale(active = activeState.value, activeScale = 1.25f)
                                .onGloballyPositioned { coords ->
                                    val w = coords.boundsInRoot().width
                                    if (activeState.value) bounceWidthActive = w else bounceWidthInactive = w
                                }
                                .testTag("bounce_box")
                        )
                    }
                }
            }
        }

        composeRule.waitForIdle()
        composeRule.onNodeWithTag("press_box").performTouchInput {
            down(center)
        }
        composeRule.mainClock.advanceTimeBy(300)
        composeRule.waitForIdle()
        assertEquals(
            "pressBounce must not shrink when LocalReduceMotion is true",
            pressWidthIdle,
            pressWidthWhileDown,
            0.5f
        )
        composeRule.onNodeWithTag("press_box").performTouchInput { up() }

        activeState.value = true
        composeRule.mainClock.advanceTimeBy(300)
        composeRule.waitForIdle()
        assertEquals(
            "bounceScale must not scale when LocalReduceMotion is true",
            bounceWidthInactive,
            bounceWidthActive,
            0.5f
        )
    }

    @Test
    fun `Material3 wrappers support focus, clicks, and zero scale bounce under LocalReduceMotion`() {
        var surfaceClicks = 0
        var buttonClicks = 0
        var chipClicks = 0
        val chipSelected = mutableStateOf(false)
        val buttonFocusRequester = FocusRequester()
        var buttonIdleWidth = 0f
        var buttonPressedWidth = 0f

        composeRule.setContent {
            BookmarkTheme {
                CompositionLocalProvider(LocalReduceMotion provides true) {
                    Column {
                        CurioGlassSurface(
                            tier = GlassTier.Full,
                            shape = RoundedCornerShape(18.dp),
                            haptic = false,
                            onClick = { surfaceClicks++ },
                            modifier = Modifier
                                .size(100.dp)
                                .testTag("glass_surface")
                        ) {
                            Text("Surface")
                        }
                        CurioGlassButton(
                            onClick = { buttonClicks++ },
                            tier = GlassTier.Full,
                            shape = RoundedCornerShape(16.dp),
                            pressedScale = 0.70f,
                            haptic = false,
                            modifier = Modifier
                                .focusRequester(buttonFocusRequester)
                                .onGloballyPositioned { coords ->
                                    val w = coords.boundsInRoot().width
                                    if (buttonIdleWidth == 0f) buttonIdleWidth = w
                                    buttonPressedWidth = w
                                }
                                .testTag("glass_button")
                        ) {
                            Text("Action")
                        }
                        CurioSelectableChip(
                            selected = chipSelected.value,
                            onClick = {
                                chipSelected.value = !chipSelected.value
                                chipClicks++
                            },
                            haptic = false,
                            modifier = Modifier.testTag("selectable_chip")
                        ) {
                            Text("Filter")
                        }
                    }
                }
            }
        }

        composeRule.waitForIdle()
        composeRule.runOnUiThread { buttonFocusRequester.requestFocus() }
        composeRule.waitForIdle()
        composeRule.onNodeWithTag("glass_button").assertIsFocused()

        // Press down on button under reduceMotion=true -> width must not shrink.
        composeRule.onNodeWithTag("glass_button").performTouchInput { down(center) }
        composeRule.mainClock.advanceTimeBy(250)
        composeRule.waitForIdle()
        assertEquals(
            "CurioGlassButton must not scale on press when LocalReduceMotion is true",
            buttonIdleWidth,
            buttonPressedWidth,
            0.5f
        )
        composeRule.onNodeWithTag("glass_button").performTouchInput { up() }

        composeRule.onNodeWithTag("glass_surface").performClick()
        composeRule.onNodeWithTag("selectable_chip").performClick()
        composeRule.waitForIdle()

        assertEquals(1, surfaceClicks)
        assertEquals(1, buttonClicks)
        assertEquals(1, chipClicks)
        assertTrue(chipSelected.value)
    }

    @Test
    fun `Modifier focusRing attaches cleanly and receives focus`() {
        val requester = FocusRequester()
        composeRule.setContent {
            BookmarkTheme {
                Box(
                    modifier = Modifier
                        .size(64.dp)
                        .focusRequester(requester)
                        .focusRing(shape = CircleShape)
                        .focusable()
                        .testTag("focus_ring_target")
                )
            }
        }
        composeRule.waitForIdle()
        composeRule.runOnUiThread { requester.requestFocus() }
        composeRule.waitForIdle()
        composeRule.onNodeWithTag("focus_ring_target").assertIsFocused()
    }

    @Test
    fun `SlideUpCard container is not exposed as a clickable button`() {
        composeRule.setContent {
            BookmarkTheme {
                SlideUpCard(
                    onDismissRequest = {},
                    tier = GlassTier.Full,
                    modifier = Modifier.testTag("dialog_sheet_card")
                ) {
                    Text("Sheet Content")
                }
            }
        }
        composeRule.waitForIdle()
        composeRule.onNodeWithTag("dialog_sheet_card").assertHasNoClickAction()
    }

    @Test
    fun `SwipeRevealActions close overlay is accessible and closes the dock`() {
        val revealed = mutableStateOf(true)
        composeRule.setContent {
            BookmarkTheme {
                SwipeRevealActions(
                    revealed = revealed.value,
                    onRevealChange = { revealed.value = it },
                    onDelete = {},
                    onReadLater = {},
                    deleteTestTag = "delete_dock"
                ) {
                    Box(Modifier.fillMaxWidth().height(96.dp))
                }
            }
        }
        composeRule.waitForIdle()
        composeRule.onNodeWithContentDescription("Close swipe actions")
            .assertIsDisplayed()
            .performClick()
        composeRule.waitForIdle()
        assertFalse("Activating close overlay should close the revealed dock", revealed.value)
    }
}
