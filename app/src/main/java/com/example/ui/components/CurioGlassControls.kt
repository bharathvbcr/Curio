package com.example.ui.components

import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.snap
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.indication
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.LocalRippleConfiguration
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.scale
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.example.ui.theme.CurioMotion
import com.example.ui.theme.GlassTier
import com.example.ui.theme.GlassTokens
import com.example.ui.theme.LocalReduceMotion
import com.example.ui.theme.bounceScale
import com.example.ui.theme.glassSurface
import com.example.ui.theme.rememberFocusOnlyIndication

/**
 * Material3 [Surface]-backed interactive glass container.
 *
 * Preserves the ripple-free iOS liquid-glass touch aesthetic (via null [LocalRippleConfiguration])
 * while attaching [com.example.ui.theme.FocusOnlyIndication] for WCAG 2.2 SC 2.4.7 keyboard/D-pad/
 * Switch Access focus rings and respecting [LocalReduceMotion] for tactile press bounce scaling
 * (WCAG 2.2 SC 2.3.3).
 */
@OptIn(ExperimentalMaterial3Api::class, ExperimentalFoundationApi::class)
@Composable
fun CurioGlassSurface(
    tier: GlassTier,
    modifier: Modifier = Modifier,
    onClick: (() -> Unit)? = null,
    onLongClick: (() -> Unit)? = null,
    enabled: Boolean = true,
    shape: Shape = GlassTokens.cardShape,
    tint: Color? = null,
    borderColor: Color? = null,
    edgeSheenColor: Color? = null,
    highlight: Boolean = true,
    pressedScale: Float = 0.96f,
    haptic: Boolean = true,
    contentColor: Color = MaterialTheme.colorScheme.onSurface,
    contentAlignment: Alignment = Alignment.TopStart,
    interactionSource: MutableInteractionSource = remember { MutableInteractionSource() },
    content: @Composable BoxScope.() -> Unit
) {
    val reduceMotion = LocalReduceMotion.current
    val haptics = LocalHapticFeedback.current
    val pressed by interactionSource.collectIsPressedAsState()
    val scale by animateFloatAsState(
        targetValue = if (onClick != null && pressed && !reduceMotion) pressedScale else 1f,
        animationSpec = if (reduceMotion) snap() else CurioMotion.snappy(),
        label = "curioGlassSurfaceScale"
    )
    val focusIndication = rememberFocusOnlyIndication(shape = shape)

    val triggerClick: () -> Unit = {
        if (haptic) haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
        onClick?.invoke()
    }

    CompositionLocalProvider(LocalRippleConfiguration provides null) {
        when {
            onLongClick != null && onClick != null -> {
                Surface(
                    modifier = modifier
                        .scale(scale)
                        .clip(shape)
                        .combinedClickable(
                            interactionSource = interactionSource,
                            indication = focusIndication,
                            enabled = enabled,
                            onLongClick = onLongClick,
                            onClick = triggerClick
                        ),
                    shape = shape,
                    color = Color.Transparent,
                    contentColor = contentColor
                ) {
                    Box(
                        modifier = Modifier.glassSurface(
                            tier = tier,
                            shape = shape,
                            tint = tint,
                            borderColor = borderColor,
                            edgeSheenColor = edgeSheenColor,
                            highlight = highlight
                        ),
                        contentAlignment = contentAlignment,
                        content = content
                    )
                }
            }

            onClick != null -> {
                Surface(
                    onClick = triggerClick,
                    modifier = modifier
                        .scale(scale)
                        .indication(interactionSource, focusIndication),
                    enabled = enabled,
                    shape = shape,
                    color = Color.Transparent,
                    contentColor = contentColor,
                    interactionSource = interactionSource
                ) {
                    Box(
                        modifier = Modifier.glassSurface(
                            tier = tier,
                            shape = shape,
                            tint = tint,
                            borderColor = borderColor,
                            edgeSheenColor = edgeSheenColor,
                            highlight = highlight
                        ),
                        contentAlignment = contentAlignment,
                        content = content
                    )
                }
            }

            else -> {
                Surface(
                    modifier = modifier,
                    shape = shape,
                    color = Color.Transparent,
                    contentColor = contentColor
                ) {
                    Box(
                        modifier = Modifier.glassSurface(
                            tier = tier,
                            shape = shape,
                            tint = tint,
                            borderColor = borderColor,
                            edgeSheenColor = edgeSheenColor,
                            highlight = highlight
                        ),
                        contentAlignment = contentAlignment,
                        content = content
                    )
                }
            }
        }
    }
}

/**
 * Material3 [Button]-backed glass/accent action button.
 *
 * Suppresses Material touch ripples while displaying a crisp shape-matched
 * [com.example.ui.theme.FocusOnlyIndication] focus ring and reduced-motion-aware press bounce.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun CurioGlassButton(
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    shape: Shape = RoundedCornerShape(16.dp),
    tier: GlassTier? = null,
    tint: Color? = null,
    borderColor: Color? = null,
    containerBrush: Brush? = null,
    containerColor: Color = Color.Transparent,
    contentColor: Color = LocalContentColor.current,
    contentPadding: PaddingValues = PaddingValues(horizontal = 16.dp, vertical = 10.dp),
    pressedScale: Float = 0.94f,
    haptic: Boolean = true,
    interactionSource: MutableInteractionSource = remember { MutableInteractionSource() },
    content: @Composable RowScope.() -> Unit
) {
    val reduceMotion = LocalReduceMotion.current
    val haptics = LocalHapticFeedback.current
    val pressed by interactionSource.collectIsPressedAsState()
    val scale by animateFloatAsState(
        targetValue = if (pressed && !reduceMotion) pressedScale else 1f,
        animationSpec = if (reduceMotion) snap() else CurioMotion.bouncy(),
        label = "curioGlassButtonScale"
    )
    val focusIndication = rememberFocusOnlyIndication(shape = shape)

    val backgroundModifier = when {
        tier != null -> Modifier.glassSurface(
            tier = tier,
            shape = shape,
            tint = tint,
            borderColor = borderColor
        )
        containerBrush != null -> Modifier
            .clip(shape)
            .background(containerBrush, shape)
            .then(
                if (borderColor != null) Modifier.border(1.dp, borderColor, shape)
                else Modifier
            )
        else -> Modifier
            .clip(shape)
            .background(containerColor, shape)
            .then(
                if (borderColor != null) Modifier.border(1.dp, borderColor, shape)
                else Modifier
            )
    }

    CompositionLocalProvider(LocalRippleConfiguration provides null) {
        Button(
            onClick = {
                if (haptic) haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                onClick()
            },
            modifier = modifier
                .scale(scale)
                .then(backgroundModifier)
                .indication(interactionSource, focusIndication),
            enabled = enabled,
            shape = shape,
            colors = ButtonDefaults.buttonColors(
                containerColor = Color.Transparent,
                contentColor = contentColor,
                disabledContainerColor = Color.Transparent,
                disabledContentColor = contentColor.copy(alpha = 0.45f)
            ),
            elevation = ButtonDefaults.buttonElevation(
                defaultElevation = 0.dp,
                pressedElevation = 0.dp,
                focusedElevation = 0.dp,
                hoveredElevation = 0.dp,
                disabledElevation = 0.dp
            ),
            contentPadding = contentPadding,
            interactionSource = interactionSource,
            content = content
        )
    }
}

/**
 * Material3 [Surface]-backed selectable chip/tab control.
 *
 * Provides built-in selection semantics, ripple-free touch bounce, reduced-motion-aware
 * [bounceScale], and shape-matched [com.example.ui.theme.FocusOnlyIndication].
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun CurioSelectableChip(
    selected: Boolean,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    shape: Shape = RoundedCornerShape(50),
    containerColor: Color = Color.Transparent,
    contentColor: Color = MaterialTheme.colorScheme.onSurface,
    borderColor: Color = Color.Transparent,
    borderWidth: Dp = 1.dp,
    pressedScale: Float = 0.93f,
    selectedScale: Float = 1.04f,
    haptic: Boolean = true,
    contentPadding: PaddingValues = PaddingValues(horizontal = 12.dp, vertical = 7.dp),
    horizontalArrangement: Arrangement.Horizontal = Arrangement.spacedBy(5.dp),
    interactionSource: MutableInteractionSource = remember { MutableInteractionSource() },
    content: @Composable RowScope.() -> Unit
) {
    val reduceMotion = LocalReduceMotion.current
    val haptics = LocalHapticFeedback.current
    val pressed by interactionSource.collectIsPressedAsState()
    val pressScale by animateFloatAsState(
        targetValue = if (pressed && !reduceMotion) pressedScale else 1f,
        animationSpec = if (reduceMotion) snap() else CurioMotion.bouncy(),
        label = "curioSelectableChipPressScale"
    )
    val focusIndication = rememberFocusOnlyIndication(shape = shape)

    CompositionLocalProvider(LocalRippleConfiguration provides null) {
        Surface(
            selected = selected,
            onClick = {
                if (haptic) haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                onClick()
            },
            modifier = modifier
                .bounceScale(active = selected, activeScale = selectedScale)
                .scale(pressScale)
                .indication(interactionSource, focusIndication),
            enabled = enabled,
            shape = shape,
            color = containerColor,
            contentColor = contentColor,
            border = if (borderColor.alpha > 0f && borderWidth > 0.dp) {
                androidx.compose.foundation.BorderStroke(borderWidth, borderColor)
            } else null,
            interactionSource = interactionSource
        ) {
            Row(
                modifier = Modifier.padding(contentPadding),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = horizontalArrangement,
                content = content
            )
        }
    }
}
