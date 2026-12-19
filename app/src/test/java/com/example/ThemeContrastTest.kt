package com.example

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.luminance
import com.example.domain.model.SourceType
import com.example.ui.spacePalette
import com.example.ui.theme.CosmicSurfaceDark
import com.example.ui.theme.CosmicSurfaceLight
import com.example.ui.theme.CurioColors
import com.example.ui.theme.DarkColorScheme
import com.example.ui.theme.GlassTokens
import com.example.ui.theme.LightColorScheme
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.max
import kotlin.math.min

class ThemeContrastTest {

    private fun compositeOver(foreground: Color, background: Color): Color {
        val a = foreground.alpha
        return Color(
            red = foreground.red * a + background.red * (1f - a),
            green = foreground.green * a + background.green * (1f - a),
            blue = foreground.blue * a + background.blue * (1f - a),
            alpha = 1f
        )
    }

    private fun contrastRatio(foreground: Color, background: Color): Double {
        val resolvedFg = if (foreground.alpha < 1f) compositeOver(foreground, background) else foreground
        val l1 = resolvedFg.luminance().toDouble()
        val l2 = background.luminance().toDouble()
        val lighter = max(l1, l2)
        val darker = min(l1, l2)
        return (lighter + 0.05) / (darker + 0.05)
    }

    @Test
    fun `onColor returns opaque black or white with at least 4_5 contrast for all 18 spacePalette colors`() {
        assertEquals(18, spacePalette.size)
        for (packed in spacePalette) {
            val bg = Color(packed)
            val fg = CurioColors.onColor(bg)
            assertTrue(
                "onColor must return opaque Black or White for 0x${packed.toString(16)}",
                fg == Color.Black || fg == Color.White
            )
            assertEquals("onColor alpha must be 1.0f", 1f, fg.alpha, 0f)
            val ratio = contrastRatio(fg, bg)
            assertTrue(
                "Expected >= 4.5:1 contrast for space color 0x${packed.toString(16)}, got $ratio",
                ratio >= 4.5
            )
        }
    }

    @Test
    fun `onColor switches at 0_179 WCAG luminance threshold`() {
        // Mid-bright colors with luminance between 0.179 and 0.5 previously received White and failed 4.5:1.
        val blue1E88E5 = Color(0xFF1E88E5) // luminance ~0.235
        val pinkE91E63 = Color(0xFFE91E63) // luminance ~0.192
        val purple8E24AA = Color(0xFF8E24AA) // luminance ~0.099

        assertEquals(Color.Black, CurioColors.onColor(blue1E88E5))
        assertEquals(Color.Black, CurioColors.onColor(pinkE91E63))
        assertEquals(Color.White, CurioColors.onColor(purple8E24AA))
    }

    @Test
    fun `adaptive brand and favorite tokens meet WCAG AA 4_5 on light and dark surfaces`() {
        val lightTokens = listOf(
            "FavoriteLight" to CurioColors.favorite(isDark = false),
            "ArxivRedLight" to CurioColors.sourceAccent(SourceType.ARXIV, isDark = false, fallback = Color.Black),
            "GithubGreenLight" to CurioColors.sourceAccent(SourceType.GITHUB, isDark = false, fallback = Color.Black),
            "HuggingAmberLight" to CurioColors.sourceAccent(SourceType.HUGGING_FACE, isDark = false, fallback = Color.Black)
        )
        for ((name, color) in lightTokens) {
            val ratio = contrastRatio(color, CosmicSurfaceLight)
            assertTrue("$name on #FFFFFF expected >= 4.5:1, got $ratio", ratio >= 4.5)
        }

        val darkTokens = listOf(
            "FavoriteDark" to CurioColors.favorite(isDark = true),
            "ArxivRedDark" to CurioColors.sourceAccent(SourceType.ARXIV, isDark = true, fallback = Color.White),
            "GithubGreenDark" to CurioColors.sourceAccent(SourceType.GITHUB, isDark = true, fallback = Color.White),
            "HuggingAmberDark" to CurioColors.sourceAccent(SourceType.HUGGING_FACE, isDark = true, fallback = Color.White)
        )
        for ((name, color) in darkTokens) {
            val ratio = contrastRatio(color, CosmicSurfaceDark)
            assertTrue("$name on #14131A expected >= 4.5:1, got $ratio", ratio >= 4.5)
        }
    }

    @Test
    fun `theme outlines and default glass borders meet WCAG 2_2 3_0 non-text contrast`() {
        assertTrue(
            "Dark outline on #14131A",
            contrastRatio(DarkColorScheme.outline, CosmicSurfaceDark) >= 3.0
        )
        assertTrue(
            "Dark outlineVariant on #14131A",
            contrastRatio(DarkColorScheme.outlineVariant, CosmicSurfaceDark) >= 3.0
        )
        assertTrue(
            "Light outline on #FFFFFF",
            contrastRatio(LightColorScheme.outline, CosmicSurfaceLight) >= 3.0
        )
        assertTrue(
            "Light outlineVariant on #FFFFFF",
            contrastRatio(LightColorScheme.outlineVariant, CosmicSurfaceLight) >= 3.0
        )
        assertTrue(
            "Dark default glass border on #14131A",
            contrastRatio(GlassTokens.defaultBorder(isDark = true), CosmicSurfaceDark) >= 3.0
        )
        assertTrue(
            "Light default glass border on #FFFFFF",
            contrastRatio(GlassTokens.defaultBorder(isDark = false), CosmicSurfaceLight) >= 3.0
        )
    }

    @Test
    fun `onPrimary meets WCAG AA 4_5 across curioAccentBrush stops in dark and light themes`() {
        fun lerp(a: Color, b: Color, t: Float) = Color(
            red = a.red + (b.red - a.red) * t,
            green = a.green + (b.green - a.green) * t,
            blue = a.blue + (b.blue - a.blue) * t,
            alpha = 1f
        )

        val darkEnd = lerp(DarkColorScheme.primary, DarkColorScheme.tertiary, 0.6f)
        assertTrue(contrastRatio(DarkColorScheme.onPrimary, DarkColorScheme.primary) >= 4.5)
        assertTrue(contrastRatio(DarkColorScheme.onPrimary, darkEnd) >= 4.5)
        assertTrue(contrastRatio(DarkColorScheme.onPrimary, DarkColorScheme.tertiary) >= 4.5)

        val lightEnd = lerp(LightColorScheme.primary, LightColorScheme.tertiary, 0.6f)
        assertTrue(contrastRatio(LightColorScheme.onPrimary, LightColorScheme.primary) >= 4.5)
        assertTrue(contrastRatio(LightColorScheme.onPrimary, lightEnd) >= 4.5)
        assertTrue(contrastRatio(LightColorScheme.onPrimary, LightColorScheme.tertiary) >= 4.5)
    }
}
