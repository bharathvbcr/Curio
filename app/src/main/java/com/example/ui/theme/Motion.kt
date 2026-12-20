package com.example.ui.theme

import androidx.compose.animation.core.AnimationSpec
import androidx.compose.animation.core.EaseInOutCubic
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.SpringSpec
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.snap
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.foundation.IndicationNodeFactory
import androidx.compose.foundation.clickable
import androidx.compose.foundation.indication
import androidx.compose.foundation.interaction.FocusInteraction
import androidx.compose.foundation.interaction.InteractionSource
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.layout.sizeIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.composed
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.draw.scale
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.graphics.drawOutline
import androidx.compose.ui.graphics.drawscope.ContentDrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.inset
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.node.DelegatableNode
import androidx.compose.ui.node.DrawModifierNode
import androidx.compose.ui.node.invalidateDraw
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.launch

/**
 * Curio motion language — iOS-flavoured liquid & bouncy springs.
 *
 * The whole app should feel physical: things overshoot a touch, settle softly,
 * and react to the finger. These specs are deliberately tuned to mimic the
 * UIKit spring feel (gentle overshoot, low stiffness) rather than Material's
 * comparatively rigid defaults.
 */
object CurioMotion {

    /** Lively overshoot — great for appearance, FABs, selection pops. */
    fun <T> bouncy(): SpringSpec<T> =
        spring(dampingRatio = 0.52f, stiffness = Spring.StiffnessMediumLow)

    /** A softer, classier bounce for content size / expansion changes. */
    fun <T> liquid(): SpringSpec<T> =
        spring(dampingRatio = 0.72f, stiffness = Spring.StiffnessLow)

    /** Quick, controlled response for press feedback. */
    fun <T> snappy(): SpringSpec<T> =
        spring(dampingRatio = 0.78f, stiffness = Spring.StiffnessMedium)

    /** Almost no overshoot — for things that must not look jiggly. */
    fun <T> gentle(): SpringSpec<T> =
        spring(dampingRatio = 0.9f, stiffness = Spring.StiffnessMediumLow)

    /** Smooth fade timing used to pair with spring movement. */
    fun <T> fade(): AnimationSpec<T> = tween(durationMillis = 240, easing = EaseInOutCubic)
}

/** True when the user has disabled system animations (Developer options → Animator duration scale). */
@Composable
fun rememberReduceMotion(): Boolean = LocalReduceMotion.current

/** Returns [instant] when reduce-motion is on, otherwise [animated]. */
@Composable
fun <T> motionSpec(animated: AnimationSpec<T>, instant: AnimationSpec<T> = tween(0)): AnimationSpec<T> {
    return if (rememberReduceMotion()) instant else animated
}

/**
 * High-contrast, shape-matched focus-only indication ([IndicationNodeFactory]).
 *
 * Implements WCAG 2.2 SC 2.4.7 (Focus Visible) via techniques G195 and C40 (two-layer
 * contrasting outline) while drawing nothing on pointer press so liquid-glass controls keep
 * their ripple-free iOS tactile bounce.
 */
data class FocusOnlyIndication(
    val shape: Shape = RoundedCornerShape(16.dp),
    val color: Color,
    val haloColor: Color = Color.Transparent,
    val strokeWidth: Dp = 2.5.dp,
    val haloWidth: Dp = 1.dp
) : IndicationNodeFactory {
    override fun create(interactionSource: InteractionSource): DelegatableNode =
        FocusOnlyIndicationNode(
            interactionSource = interactionSource,
            shape = shape,
            color = color,
            haloColor = haloColor,
            strokeWidth = strokeWidth,
            haloWidth = haloWidth
        )
}

private class FocusOnlyIndicationNode(
    private val interactionSource: InteractionSource,
    private val shape: Shape,
    private val color: Color,
    private val haloColor: Color,
    private val strokeWidth: Dp,
    private val haloWidth: Dp
) : Modifier.Node(), DrawModifierNode {

    private var isFocused = false

    override fun onAttach() {
        coroutineScope.launch {
            var focusCount = 0
            interactionSource.interactions.collect { interaction ->
                when (interaction) {
                    is FocusInteraction.Focus -> focusCount++
                    is FocusInteraction.Unfocus -> focusCount = (focusCount - 1).coerceAtLeast(0)
                }
                val nowFocused = focusCount > 0
                if (isFocused != nowFocused) {
                    isFocused = nowFocused
                    invalidateDraw()
                }
            }
        }
    }

    override fun onDetach() {
        isFocused = false
    }

    override fun ContentDrawScope.draw() {
        drawContent()
        if (isFocused) {
            drawFocusRingOutline(
                shape = shape,
                color = color,
                haloColor = haloColor,
                strokeWidth = strokeWidth,
                haloWidth = haloWidth
            )
        }
    }
}

private fun ContentDrawScope.drawFocusRingOutline(
    shape: Shape,
    color: Color,
    haloColor: Color,
    strokeWidth: Dp,
    haloWidth: Dp
) {
    val outerPx = strokeWidth.toPx()
    if (outerPx <= 0f || size.width <= 0f || size.height <= 0f) return
    val outerInset = (outerPx / 2f).coerceAtMost(minOf(size.width, size.height) / 2f)
    inset(outerInset) {
        val outerOutline = shape.createOutline(size, layoutDirection, this)
        drawOutline(
            outline = outerOutline,
            color = color,
            style = Stroke(width = outerPx)
        )
    }
    val haloPx = haloWidth.toPx()
    if (haloColor.alpha > 0f && haloPx > 0f) {
        val innerInset = outerPx + haloPx / 2f
        if (size.width > innerInset * 2f && size.height > innerInset * 2f) {
            inset(innerInset) {
                val innerOutline = shape.createOutline(size, layoutDirection, this)
                drawOutline(
                    outline = innerOutline,
                    color = haloColor,
                    style = Stroke(width = haloPx)
                )
            }
        }
    }
}

@Composable
internal fun defaultFocusHaloColor(): Color =
    if (LocalCurioDarkTheme.current) CosmicBackgroundDark else CosmicSurfaceLight

/**
 * Remembers a [FocusOnlyIndication] styled with the current theme's high-contrast primary
 * color and a contrasting inner halo (>= 3:1 against both [CosmicSurfaceDark] and [CosmicSurfaceLight]).
 */
@Composable
fun rememberFocusOnlyIndication(
    shape: Shape = RoundedCornerShape(16.dp),
    color: Color = MaterialTheme.colorScheme.primary,
    haloColor: Color = defaultFocusHaloColor(),
    strokeWidth: Dp = 2.5.dp,
    haloWidth: Dp = 1.dp
): IndicationNodeFactory = remember(shape, color, haloColor, strokeWidth, haloWidth) {
    FocusOnlyIndication(
        shape = shape,
        color = color,
        haloColor = haloColor,
        strokeWidth = strokeWidth,
        haloWidth = haloWidth
    )
}

/**
 * Draws a high-contrast, shape-matched focus ring whenever this element has keyboard, D-pad,
 * or Switch Access focus, without adding a touch ripple.
 *
 * When [interactionSource] is supplied, attaches [FocusOnlyIndication] directly; otherwise
 * observes focus state via [onFocusChanged].
 */
fun Modifier.focusRing(
    shape: Shape = RoundedCornerShape(16.dp),
    color: Color = Color.Unspecified,
    haloColor: Color = Color.Unspecified,
    strokeWidth: Dp = 2.5.dp,
    haloWidth: Dp = 1.dp,
    interactionSource: InteractionSource? = null
): Modifier = composed {
    val resolvedColor = if (color != Color.Unspecified) color else MaterialTheme.colorScheme.primary
    val resolvedHalo = if (haloColor != Color.Unspecified) haloColor else defaultFocusHaloColor()
    if (interactionSource != null) {
        val indication = rememberFocusOnlyIndication(
            shape = shape,
            color = resolvedColor,
            haloColor = resolvedHalo,
            strokeWidth = strokeWidth,
            haloWidth = haloWidth
        )
        this.indication(interactionSource, indication)
    } else {
        var focused by remember { mutableStateOf(false) }
        this
            .onFocusChanged { focused = it.isFocused }
            .drawWithContent {
                drawContent()
                if (focused) {
                    drawFocusRingOutline(
                        shape = shape,
                        color = resolvedColor,
                        haloColor = resolvedHalo,
                        strokeWidth = strokeWidth,
                        haloWidth = haloWidth
                    )
                }
            }
    }
}

/**
 * iOS-style "press to shrink, release to spring back" tap feedback.
 * Suppresses Material touch ripples while drawing a high-contrast [FocusOnlyIndication] ring
 * on keyboard/D-pad/Switch Access focus and disabling spring scale when [LocalReduceMotion] is on.
 */
fun Modifier.pressBounce(
    pressedScale: Float = 0.94f,
    enabled: Boolean = true,
    // Defaults make every bounce-press control announce as a Button to accessibility services and
    // emit a light haptic tick — both were missing app-wide. Pass role = null to opt out.
    role: Role? = Role.Button,
    haptic: Boolean = true,
    shape: Shape = RoundedCornerShape(16.dp),
    onClick: () -> Unit
): Modifier = composed {
    val interaction = remember { MutableInteractionSource() }
    val pressed by interaction.collectIsPressedAsState()
    val reduceMotion = LocalReduceMotion.current
    val haptics = LocalHapticFeedback.current
    val focusIndication = rememberFocusOnlyIndication(shape = shape)
    val scale by animateFloatAsState(
        targetValue = if (pressed && !reduceMotion) pressedScale else 1f,
        animationSpec = if (reduceMotion) snap() else CurioMotion.bouncy(),
        label = "pressBounceScale"
    )
    this
        .scale(scale)
        .clickable(
            interactionSource = interaction,
            indication = focusIndication,
            enabled = enabled,
            role = role,
            onClick = {
                if (haptic) haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                onClick()
            }
        )
}

/**
 * Animates an element's scale toward [activeScale] with a bouncy spring without
 * consuming the click — useful for selection / active states layered on top of
 * other gesture handling (e.g. combinedClickable).
 *
 * Immediately disables scale bounce when [LocalReduceMotion] is true.
 */
fun Modifier.bounceScale(active: Boolean, activeScale: Float = 1.04f): Modifier = composed {
    val reduceMotion = LocalReduceMotion.current
    val scale by animateFloatAsState(
        targetValue = if (active && !reduceMotion) activeScale else 1f,
        animationSpec = if (reduceMotion) snap() else CurioMotion.bouncy(),
        label = "bounceScaleState"
    )
    this.scale(scale)
}

/**
 * Guarantees a minimum interactive target (default 48dp, the Material/WCAG floor) around a
 * small control **without changing the drawn size of its content**. Apply to the clickable
 * element and let the inner glyph keep its visual size; the extra hit area centers on it.
 *
 * Many icon-only controls in Curio were sized well under 48dp (expand chevrons at 26dp,
 * selection rings at 20dp, clear-search 'x' at 18dp), making them hard to hit. Wrapping the
 * tap target with this restores an accessible hit area cheaply.
 */
fun Modifier.minTouchTarget(size: Dp = 48.dp): Modifier =
    this.sizeIn(minWidth = size, minHeight = size)

/**
 * Haptic + [Role.Button] tap feedback **without** the scale shrink of [pressBounce] — for
 * full-bleed rows and list items where an iOS press-shrink looks wrong, but we still want the
 * light haptic tick and the button semantics that a bare `Modifier.clickable` silently drops.
 */
fun Modifier.tappable(
    enabled: Boolean = true,
    role: Role? = Role.Button,
    haptic: Boolean = true,
    onClick: () -> Unit
): Modifier = composed {
    val haptics = LocalHapticFeedback.current
    this.clickable(enabled = enabled, role = role) {
        if (haptic) haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
        onClick()
    }
}
