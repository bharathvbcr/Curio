package com.example.ui.theme

import android.content.Context
import android.database.ContentObserver
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.ColorScheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.dynamicDarkColorScheme
import androidx.compose.material3.dynamicLightColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext

// Cosmic Slate Theme Palette - Bold, X-inspired contrast with vivid accents.
// (Material You dynamic color still overrides this when available.)
val CosmicPrimary = Color(0xFFB69CFF)        // electric lavender accent
val CosmicSecondary = Color(0xFF7FD7FF)      // cyan secondary pop
val CosmicTertiary = Color(0xFFFF9EC4)        // warm pink tertiary
val CosmicBackgroundDark = Color(0xFF08080C)  // near-black, X-style canvas
val CosmicSurfaceDark = Color(0xFF14131A)

val CosmicPrimaryLight = Color(0xFF6750A4)
val CosmicSecondaryLight = Color(0xFF006A78)
val CosmicTertiaryLight = Color(0xFFB3105E)
val CosmicBackgroundLight = Color(0xFFFBF8FF)
val CosmicSurfaceLight = Color(0xFFFFFFFF)

internal val DarkColorScheme = darkColorScheme(
    primary = CosmicPrimary,
    onPrimary = Color(0xFF1F1147),
    primaryContainer = Color(0xFF2C2150),
    onPrimaryContainer = Color(0xFFE9DDFF),
    secondary = CosmicSecondary,
    onSecondary = Color(0xFF00344A),
    tertiary = CosmicTertiary,
    onTertiary = Color(0xFF5A1138),
    background = CosmicBackgroundDark,
    surface = CosmicSurfaceDark,
    surfaceVariant = Color(0xFF211F2A),
    onSurfaceVariant = Color(0xFFC9C5D4),
    onBackground = Color(0xFFF2EFF7),
    onSurface = Color(0xFFF2EFF7),
    outline = Color(0xFF8C8696),
    outlineVariant = Color(0xFF8C8696)
)

internal val LightColorScheme = lightColorScheme(
    primary = CosmicPrimaryLight,
    secondary = CosmicSecondaryLight,
    tertiary = CosmicTertiaryLight,
    background = CosmicBackgroundLight,
    surface = CosmicSurfaceLight,
    surfaceVariant = Color(0xFFEDE7F4),
    onPrimary = Color.White,
    onSecondary = Color.White,
    onTertiary = Color.White,
    onBackground = Color(0xFF15131C),
    onSurface = Color(0xFF15131C),
    outline = Color(0xFF7A757F),
    outlineVariant = Color(0xFF76717C)
)

/**
 * The app's *resolved* dark/light choice (from the in-app AppThemeSetting), not the raw OS
 * setting. Glass surfaces read this instead of [isSystemInDarkTheme] so that forcing Light or
 * Dark in Settings frosts correctly even when it disagrees with the phone's system setting.
 * Defaults to dark (X-style canvas) until [BookmarkTheme] provides the real value.
 */
val LocalCurioDarkTheme = staticCompositionLocalOf { true }

/**
 * Reactive reduced-motion flag backed by a single [ContentObserver] on
 * [Settings.Global.ANIMATOR_DURATION_SCALE] provided at [BookmarkTheme].
 * Updates live when the user toggles "Remove animations" in Android settings.
 */
val LocalReduceMotion = compositionLocalOf { false }

internal fun isReduceMotionEnabled(context: Context): Boolean =
    runCatching {
        Settings.Global.getFloat(
            context.contentResolver,
            Settings.Global.ANIMATOR_DURATION_SCALE,
            1f
        ) == 0f
    }.getOrDefault(false)

@Composable
private fun rememberSystemReduceMotion(): Boolean {
    val context = LocalContext.current
    var reduceMotion by remember(context) {
        mutableStateOf(isReduceMotionEnabled(context))
    }
    DisposableEffect(context) {
        val resolver = context.contentResolver
        val observer = object : ContentObserver(Handler(Looper.getMainLooper())) {
            override fun onChange(selfChange: Boolean) {
                reduceMotion = isReduceMotionEnabled(context)
            }
        }
        val uri = Settings.Global.getUriFor(Settings.Global.ANIMATOR_DURATION_SCALE)
        runCatching {
            resolver.registerContentObserver(uri, false, observer)
        }
        reduceMotion = isReduceMotionEnabled(context)
        onDispose {
            runCatching { resolver.unregisterContentObserver(observer) }
        }
    }
    return reduceMotion
}

/**
 * Creates an M3 dynamic/static theme with optional seed color styling.
 */
@Composable
fun BookmarkTheme(
    darkTheme: Boolean = true,
    dynamicColor: Boolean = false,
    brandSeed: Color? = null,
    content: @Composable () -> Unit
) {
    val context = LocalContext.current
    val reduceMotion = rememberSystemReduceMotion()
    val colorScheme: ColorScheme = when {
        // If a brand seed color is provided, we can build custom themes
        brandSeed != null -> {
            if (darkTheme) {
                darkColorScheme(
                    primary = brandSeed,
                    background = CosmicBackgroundDark,
                    surface = CosmicSurfaceDark
                )
            } else {
                lightColorScheme(
                    primary = brandSeed,
                    background = CosmicBackgroundLight,
                    surface = CosmicSurfaceLight
                )
            }
        }
        // Material You dynamic wallpapers
        dynamicColor -> {
            if (darkTheme) dynamicDarkColorScheme(context) else dynamicLightColorScheme(context)
        }
        darkTheme -> DarkColorScheme
        else -> LightColorScheme
    }

    CompositionLocalProvider(
        LocalCurioDarkTheme provides darkTheme,
        LocalReduceMotion provides reduceMotion
    ) {
        MaterialTheme(
            colorScheme = colorScheme,
            typography = Typography,
            content = content
        )
    }
}

