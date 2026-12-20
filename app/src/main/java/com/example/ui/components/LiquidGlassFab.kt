package com.example.ui.components

import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Sync
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp
import com.example.ui.theme.GlassTier

/**
 * Liquid-glass Floating Action Button with an iOS-style bouncy press response,
 * soft accent-tinted frosted body, and WCAG-compliant focus-only ring.
 */
@Composable
fun LiquidGlassFab(
    onClick: () -> Unit,
    tier: GlassTier,
    modifier: Modifier = Modifier,
    icon: @Composable () -> Unit = {
        Icon(
            imageVector = Icons.Default.Sync,
            contentDescription = "Sync",
            tint = MaterialTheme.colorScheme.primary
        )
    }
) {
    CurioGlassSurface(
        tier = tier,
        onClick = onClick,
        shape = CircleShape,
        tint = MaterialTheme.colorScheme.primary.copy(alpha = 0.24f),
        borderColor = MaterialTheme.colorScheme.primary.copy(alpha = 0.4f),
        edgeSheenColor = Color.White.copy(alpha = 0.55f),
        pressedScale = 0.86f,
        contentAlignment = Alignment.Center,
        modifier = modifier.size(64.dp)
    ) {
        icon()
    }
}
