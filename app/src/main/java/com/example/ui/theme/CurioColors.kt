package com.example.ui.theme

import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.ReadOnlyComposable
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.luminance
import com.example.domain.model.SourceType

/**
 * Semantic + brand color tokens that sit alongside the Material [androidx.compose.material3.ColorScheme].
 *
 * A handful of Curio's colors are *semantic* (favorite = pink) or *brand* (arXiv red,
 * GitHub green, Hugging Face amber) rather than something that should be derived from the
 * Material You seed. Before, these were copy-pasted `Color(0xFF…)` literals scattered across
 * CurioPostCard, ReaderViewScreen and BookmarkFeedScreen — drifting out of sync and never
 * adapting per surface. Centralising them here gives one place to tune them and one import
 * for every screen.
 */
object CurioColors {
    // Light-surface compliant semantic & brand accents (all >= 4.5:1 on #FFFFFF).
    internal val FavoriteLight = Color(0xFFC2184B)
    internal val ArxivRedLight = Color(0xFFC62828)
    internal val GithubGreenLight = Color(0xFF1B7A34)
    internal val HuggingAmberLight = Color(0xFF9A5B00)

    // Dark-surface compliant semantic & brand accents (all >= 4.5:1 on #14131A).
    internal val FavoriteDark = Color(0xFFFF5A6E)
    internal val ArxivRedDark = Color(0xFFFF6E6A)
    internal val GithubGreenDark = Color(0xFF66BB6A)
    internal val HuggingAmberDark = Color(0xFFFFB300)

    /** Favorite / like accent — adapts per surface so it stays WCAG AA legible in light and dark modes. */
    val Favorite: Color
        @Composable
        @ReadOnlyComposable
        get() = favorite(isDark = LocalCurioDarkTheme.current)

    /** Non-composable resolver for [Favorite], useful in unit tests and non-Compose contexts. */
    fun favorite(isDark: Boolean): Color = if (isDark) FavoriteDark else FavoriteLight

    /** Non-composable resolver for arXiv brand red. */
    fun arxivRed(isDark: Boolean): Color = if (isDark) ArxivRedDark else ArxivRedLight

    /** Non-composable resolver for GitHub brand green. */
    fun githubGreen(isDark: Boolean): Color = if (isDark) GithubGreenDark else GithubGreenLight

    /** Non-composable resolver for Hugging Face brand amber. */
    fun huggingAmber(isDark: Boolean): Color = if (isDark) HuggingAmberDark else HuggingAmberLight

    /**
     * Brand accent for a bookmark's [source], falling back to [fallback] (the theme primary
     * by default) for tweets and unknown sources.
     */
    @Composable
    @ReadOnlyComposable
    fun sourceAccent(
        source: SourceType?,
        fallback: Color = MaterialTheme.colorScheme.primary
    ): Color = sourceAccent(source = source, isDark = LocalCurioDarkTheme.current, fallback = fallback)

    /** Non-composable resolver for [sourceAccent]. */
    fun sourceAccent(
        source: SourceType?,
        isDark: Boolean,
        fallback: Color
    ): Color = when (source) {
        SourceType.ARXIV -> arxivRed(isDark)
        SourceType.GITHUB -> githubGreen(isDark)
        SourceType.HUGGING_FACE -> huggingAmber(isDark)
        else -> fallback
    }

    /**
     * Opaque black or white — whichever achieves higher WCAG 2.2 contrast (>= 4.5:1) on top of
     * [background]. Uses the WCAG relative luminance crossover threshold `0.179f`
     * (`sqrt(1.05 * 0.05) - 0.05`).
     */
    fun onColor(background: Color): Color =
        if (background.luminance() > 0.179f) Color.Black else Color.White
}
