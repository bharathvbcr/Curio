package com.example.ui.theme

import android.content.Context
import android.database.ContentObserver
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import androidx.compose.animation.core.AnimationSpec
import androidx.compose.animation.core.EaseInOutCubic
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.SpringSpec
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.foundation.LocalIndication
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.layout.sizeIn
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.composed
import androidx.compose.ui.draw.scale
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp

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

private fun readReduceMotion(context: Context): Boolean = runCatching {
    Settings.Global.getFloat(
        context.contentResolver,
        Settings.Global.ANIMATOR_DURATION_SCALE,
        1f
    ) == 0f
}.getOrDefault(false)

/** True when the user has disabled system animations (Developer options → Animator duration scale). */
@Composable
fun rememberReduceMotion(): Boolean {
    val context = LocalContext.current
    var reduceMotion by remember(context) { mutableStateOf(readReduceMotion(context)) }
    DisposableEffect(context) {
        val resolver = context.contentResolver
        val uri = Settings.Global.getUriFor(Settings.Global.ANIMATOR_DURATION_SCALE)
        val observer = object : ContentObserver(Handler(Looper.getMainLooper())) {
            override fun onChange(selfChange: Boolean) {
                reduceMotion = readReduceMotion(context)
            }
        }
        val registered = runCatching {
            resolver.registerContentObserver(uri, false, observer)
            true
        }.getOrDefault(false)
        reduceMotion = readReduceMotion(context)
        onDispose {
            if (registered) {
                runCatching { resolver.unregisterContentObserver(observer) }
            }
        }
    }
    return reduceMotion
}

/** Returns [instant] when reduce-motion is on, otherwise [animated]. */
@Composable
fun <T> motionSpec(animated: AnimationSpec<T>, instant: AnimationSpec<T> = tween(0)): AnimationSpec<T> {
    return if (rememberReduceMotion()) instant else animated
}

/**
 * iOS-style "press to shrink, release to spring back" tap feedback.
 * Preserves [LocalIndication.current] so keyboard, D-pad, and Switch Access focus indicators remain visible,
 * and disables the spring scale bounce when system reduced motion is enabled.
 */
fun Modifier.pressBounce(
    pressedScale: Float = 0.94f,
    enabled: Boolean = true,
    // Defaults make every bounce-press control announce as a Button to accessibility services and
    // emit a light haptic tick — both were missing app-wide. Pass role = null to opt out.
    role: Role? = Role.Button,
    haptic: Boolean = true,
    onClick: () -> Unit
): Modifier = composed {
    val interaction = remember { MutableInteractionSource() }
    val pressed by interaction.collectIsPressedAsState()
    val haptics = LocalHapticFeedback.current
    val reduceMotion = rememberReduceMotion()
    val scale by animateFloatAsState(
        targetValue = if (pressed && !reduceMotion) pressedScale else 1f,
        animationSpec = if (reduceMotion) tween(0) else CurioMotion.bouncy(),
        label = "pressBounceScale"
    )
    this
        .scale(scale)
        .clickable(
            interactionSource = interaction,
            indication = LocalIndication.current,
            enabled = enabled,
            role = role,
            onClick = {
                if (haptic) haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                onClick()
            }
        )
}

/**
 * Animates an element's scale toward [target] with a bouncy spring without
 * consuming the click — useful for selection / active states layered on top of
 * other gesture handling (e.g. combinedClickable).
 */
fun Modifier.bounceScale(active: Boolean, activeScale: Float = 1.04f): Modifier = composed {
    val reduceMotion = rememberReduceMotion()
    val scale by animateFloatAsState(
        targetValue = if (active && !reduceMotion) activeScale else 1f,
        animationSpec = if (reduceMotion) tween(0) else CurioMotion.bouncy(),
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
