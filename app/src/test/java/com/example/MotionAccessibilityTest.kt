package com.example

import android.provider.Settings
import androidx.compose.foundation.IndicationNodeFactory
import androidx.compose.foundation.LocalIndication
import androidx.compose.foundation.interaction.FocusInteraction
import androidx.compose.foundation.interaction.InteractionSource
import androidx.compose.foundation.interaction.PressInteraction
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.size
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.drawscope.ContentDrawScope
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.node.DelegatableNode
import androidx.compose.ui.node.DrawModifierNode
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.assertCountEquals
import androidx.compose.ui.test.assertHasClickAction
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.hasClickAction
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.requestFocus
import androidx.compose.ui.unit.dp
import androidx.test.core.app.ApplicationProvider
import com.example.ui.SlideUpCard
import com.example.ui.components.SwipeRevealActions
import com.example.ui.theme.GlassTier
import com.example.ui.theme.bounceScale
import com.example.ui.theme.pressBounce
import com.example.ui.theme.rememberReduceMotion
import kotlinx.coroutines.launch
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/**
 * Accessibility and motion tests verifying:
 * - [Modifier.pressBounce] preserves [LocalIndication.current] for keyboard/D-pad focus indicators.
 * - [rememberReduceMotion] reacts live to [Settings.Global.ANIMATOR_DURATION_SCALE] changes and
 *   cleans up its [android.database.ContentObserver] on disposal.
 * - [Modifier.pressBounce] and [Modifier.bounceScale] suppress spring scale changes when reduced
 *   motion is enabled at runtime.
 * - [SlideUpCard] does not expose its scrim or card container as unlabeled clickable focus stops.
 * - [SwipeRevealActions] close overlay exposes [LocalIndication.current] and an accessible label.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "w400dp-h800dp")
class MotionAccessibilityTest {

    @get:Rule
    val composeRule = createComposeRule()

    private val context: android.content.Context
        get() = ApplicationProvider.getApplicationContext()

    private val animatorScaleUri =
        Settings.Global.getUriFor(Settings.Global.ANIMATOR_DURATION_SCALE)

    @Before
    fun resetAnimatorScaleBefore() {
        setAnimatorDurationScale(1f)
    }

    @After
    fun resetAnimatorScaleAfter() {
        setAnimatorDurationScale(1f)
    }

    private fun setAnimatorDurationScale(scale: Float) {
        val resolver = context.contentResolver
        Settings.Global.putFloat(resolver, Settings.Global.ANIMATOR_DURATION_SCALE, scale)
        resolver.notifyChange(animatorScaleUri, null)
    }

    /** Spy [IndicationNodeFactory] that records whether [LocalIndication.current] is wired up. */
    private class SpyIndication : IndicationNodeFactory {
        var createCalls = 0
        var receivedFocus = false
        var receivedPress = false

        override fun create(interactionSource: InteractionSource): DelegatableNode {
            createCalls++
            return object : Modifier.Node(), DrawModifierNode {
                override fun onAttach() {
                    coroutineScope.launch {
                        interactionSource.interactions.collect { interaction ->
                            when (interaction) {
                                is FocusInteraction.Focus -> receivedFocus = true
                                is PressInteraction.Press -> receivedPress = true
                            }
                        }
                    }
                }

                override fun ContentDrawScope.draw() {
                    drawContent()
                }
            }
        }

        override fun equals(other: Any?): Boolean = other === this
        override fun hashCode(): Int = System.identityHashCode(this)
    }

    @Test
    fun `pressBounce wires LocalIndication and receives focus and press interactions`() {
        val spy = SpyIndication()
        var clicked = false

        composeRule.setContent {
            MaterialTheme {
                CompositionLocalProvider(LocalIndication provides spy) {
                    Box(
                        modifier = Modifier
                            .size(64.dp)
                            .pressBounce { clicked = true }
                            .testTag("bounce_button")
                    )
                }
            }
        }

        assertTrue("pressBounce must use LocalIndication.current", spy.createCalls > 0)

        composeRule.onNodeWithTag("bounce_button").requestFocus()
        composeRule.waitForIdle()
        composeRule.onNodeWithTag("bounce_button").assertIsFocused()
        assertTrue("Focus interaction must reach LocalIndication", spy.receivedFocus)

        composeRule.onNodeWithTag("bounce_button").performClick()
        composeRule.waitForIdle()
        assertTrue("onClick must fire", clicked)
        assertTrue("Press interaction must reach LocalIndication", spy.receivedPress)
    }

    @Test
    fun `rememberReduceMotion updates live on ANIMATOR_DURATION_SCALE change and unregisters on dispose`() {
        val show = mutableStateOf(true)

        composeRule.setContent {
            if (show.value) {
                val reduceMotion = rememberReduceMotion()
                Text(if (reduceMotion) "REDUCED" else "NORMAL")
            }
        }

        composeRule.onNodeWithText("NORMAL").assertIsDisplayed()

        // Toggle Remove animations ON while composition is live.
        composeRule.runOnUiThread {
            setAnimatorDurationScale(0f)
        }
        composeRule.waitForIdle()
        composeRule.onNodeWithText("REDUCED").assertIsDisplayed()

        // Toggle Remove animations OFF while composition is live.
        composeRule.runOnUiThread {
            setAnimatorDurationScale(1f)
        }
        composeRule.waitForIdle()
        composeRule.onNodeWithText("NORMAL").assertIsDisplayed()

        // Dispose and ensure the ContentObserver is unregistered.
        show.value = false
        composeRule.waitForIdle()
        val remainingObservers = shadowOf(context.contentResolver)
            .getContentObservers(animatorScaleUri)
        assertTrue("ContentObserver must be unregistered on dispose", remainingObservers.isEmpty())
    }

    @Test
    fun `bounceScale and pressBounce disable scale animation when reduced motion turns on`() {
        val active = mutableStateOf(true)
        var bounceBoundsWidth = 0f
        var pressBoundsWidth = 0f
        var baseWidth = 0f

        composeRule.setContent {
            MaterialTheme {
                Box(
                    modifier = Modifier
                        .size(100.dp)
                        .onGloballyPositioned { baseWidth = it.boundsInRoot().width }
                )
                Box(
                    modifier = Modifier
                        .size(100.dp)
                        .bounceScale(active = active.value, activeScale = 1.2f)
                ) {
                    Box(
                        modifier = Modifier
                            .size(100.dp)
                            .onGloballyPositioned { bounceBoundsWidth = it.boundsInRoot().width }
                    )
                }
                Box(
                    modifier = Modifier
                        .size(100.dp)
                        .pressBounce(pressedScale = 0.8f) {}
                        .testTag("press_bounce_box")
                ) {
                    Box(
                        modifier = Modifier
                            .size(100.dp)
                            .onGloballyPositioned { pressBoundsWidth = it.boundsInRoot().width }
                    )
                }
            }
        }

        composeRule.waitForIdle()
        assertTrue(
            "Expected bounceScale to scale up when animations are enabled (was $bounceBoundsWidth vs base $baseWidth)",
            bounceBoundsWidth > baseWidth * 1.1f
        )

        // Hold press on pressBounce while animations are enabled: scale should shrink.
        composeRule.onNodeWithTag("press_bounce_box").performTouchInput {
            down(center)
        }
        composeRule.waitForIdle()
        assertTrue(
            "Expected pressBounce to shrink when animations are enabled (was $pressBoundsWidth vs base $baseWidth)",
            pressBoundsWidth < baseWidth * 0.9f
        )
        composeRule.onNodeWithTag("press_bounce_box").performTouchInput {
            up()
        }
        composeRule.waitForIdle()

        // Enable reduced motion at runtime without recreating the screen.
        composeRule.runOnUiThread {
            setAnimatorDurationScale(0f)
        }
        composeRule.waitForIdle()

        assertEquals(
            "Expected bounceScale to stay at 1f when reduced motion is active",
            baseWidth,
            bounceBoundsWidth,
            1f
        )

        // Hold press on pressBounce while reduced motion is active: scale must remain 1f.
        composeRule.onNodeWithTag("press_bounce_box").performTouchInput {
            down(center)
        }
        composeRule.waitForIdle()
        assertEquals(
            "Expected pressBounce to stay at 1f when reduced motion is active",
            baseWidth,
            pressBoundsWidth,
            1f
        )
        composeRule.onNodeWithTag("press_bounce_box").performTouchInput {
            up()
        }
    }

    @Test
    fun `SlideUpCard card and scrim are not exposed as unlabeled clickable focus targets`() {
        var dismissed = false
        var actionClicked = false

        composeRule.setContent {
            MaterialTheme {
                SlideUpCard(
                    onDismissRequest = { dismissed = true },
                    tier = GlassTier.Solid
                ) {
                    Box(
                        modifier = Modifier
                            .size(48.dp)
                            .pressBounce { actionClicked = true }
                            .testTag("dialog_action")
                    ) {
                        Text("Confirm")
                    }
                }
            }
        }

        composeRule.waitForIdle()
        // Only the actual dialog action should be clickable — neither the scrim nor the card wrapper.
        composeRule.onAllNodes(hasClickAction()).assertCountEquals(1)
        composeRule.onNodeWithTag("dialog_action").assertIsDisplayed().performClick()
        assertTrue("Dialog action button should still work", actionClicked)
        assertFalse("Clicking dialog action must not dismiss via scrim", dismissed)
    }

    @Test
    fun `SwipeRevealActions close overlay uses LocalIndication and has accessible label`() {
        val spy = SpyIndication()
        val revealed = mutableStateOf(true)

        composeRule.setContent {
            MaterialTheme {
                CompositionLocalProvider(LocalIndication provides spy) {
                    SwipeRevealActions(
                        revealed = revealed.value,
                        onRevealChange = { revealed.value = it },
                        onDelete = {},
                        onReadLater = {}
                    ) {
                        Box(
                            modifier = Modifier
                                .fillMaxWidth()
                                .height(96.dp)
                        )
                    }
                }
            }
        }

        composeRule.waitForIdle()
        assertTrue("Swipe close overlay must use LocalIndication.current", spy.createCalls > 0)
        composeRule.onNodeWithContentDescription("Close actions")
            .assertIsDisplayed()
            .assertHasClickAction()
            .performClick()
        composeRule.waitForIdle()
        assertFalse("Clicking Close actions should collapse revealed actions", revealed.value)
    }
}
