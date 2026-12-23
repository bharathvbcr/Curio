import Foundation
import SwiftUI
import Testing
@testable import Curio
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Verifies WCAG 2.2 Level AA contrast compliance for Curio's shared theme tokens,
/// `CurioColors.onColor` luminance helper, outline roles, and Reduce Transparency glass fallbacks.
/// Mirrors `app/src/test/java/com/example/ThemeContrastTest.kt`.
@Suite("ThemeContrast (mirrors ThemeContrastTest.kt)")
struct ThemeContrastTests {

    private func srgbComponents(_ color: Color) -> (r: Double, g: Double, b: Double, a: Double) {
        #if canImport(UIKit)
        let ui = UIColor(color)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        ui.getRed(&r, green: &g, blue: &b, alpha: &a)
        return (Double(r), Double(g), Double(b), Double(a))
        #elseif canImport(AppKit)
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? .black
        return (Double(ns.redComponent), Double(ns.greenComponent), Double(ns.blueComponent), Double(ns.alphaComponent))
        #else
        return (0, 0, 0, 1)
        #endif
    }

    private func contrastRatio(foreground: Color, background: Color) -> Double {
        let fg = srgbComponents(foreground)
        let bg = srgbComponents(background)
        let r = fg.r * fg.a + bg.r * (1.0 - fg.a)
        let g = fg.g * fg.a + bg.g * (1.0 - fg.a)
        let b = fg.b * fg.a + bg.b * (1.0 - fg.a)
        let l1 = CurioColors.relativeLuminance(red: r, green: g, blue: b)
        let l2 = CurioColors.relativeLuminance(red: bg.r, green: bg.g, blue: bg.b)
        let lighter = max(l1, l2)
        let darker = min(l1, l2)
        return (lighter + 0.05) / (darker + 0.05)
    }

    @Test("onColor returns opaque black or white with >= 4.5:1 contrast for all 18 spacePalette colors")
    func onColorSpacePaletteContrast() {
        #expect(spacePalette.count == 18)
        for packed in spacePalette {
            let bg = Color(packedARGB: packed)
            let fg = CurioColors.onColor(packedARGB: packed)
            let comps = srgbComponents(fg)
            #expect(comps.a == 1.0)
            #expect(fg == .black || fg == .white)
            let ratio = contrastRatio(foreground: fg, background: bg)
            #expect(ratio >= 4.5, "Expected >= 4.5:1 for 0x\(String(packed, radix: 16)), got \(ratio)")
        }
    }

    @Test("onColor switches at 0.179 WCAG relative luminance threshold")
    func onColorLuminanceThreshold() {
        #expect(CurioColors.onColor(packedARGB: 0xFF1E88E5) == .black)
        #expect(CurioColors.onColor(packedARGB: 0xFFE91E63) == .black)
        #expect(CurioColors.onColor(packedARGB: 0xFF8E24AA) == .white)
    }

    @Test("adaptive brand and favorite tokens meet WCAG AA 4.5:1 on light and dark surfaces")
    func adaptiveBrandAndFavoriteContrast() {
        let lightSurface = CosmicPalette.surfaceLight
        let darkSurface = CosmicPalette.surfaceDark

        #expect(contrastRatio(foreground: CurioColors.favorite(isDark: false), background: lightSurface) >= 4.5)
        #expect(contrastRatio(foreground: CurioColors.sourceAccent(.ARXIV, isDark: false, fallback: .black), background: lightSurface) >= 4.5)
        #expect(contrastRatio(foreground: CurioColors.sourceAccent(.GITHUB, isDark: false, fallback: .black), background: lightSurface) >= 4.5)
        #expect(contrastRatio(foreground: CurioColors.sourceAccent(.HUGGING_FACE, isDark: false, fallback: .black), background: lightSurface) >= 4.5)

        #expect(contrastRatio(foreground: CurioColors.favorite(isDark: true), background: darkSurface) >= 4.5)
        #expect(contrastRatio(foreground: CurioColors.sourceAccent(.ARXIV, isDark: true, fallback: .white), background: darkSurface) >= 4.5)
        #expect(contrastRatio(foreground: CurioColors.sourceAccent(.GITHUB, isDark: true, fallback: .white), background: darkSurface) >= 4.5)
        #expect(contrastRatio(foreground: CurioColors.sourceAccent(.HUGGING_FACE, isDark: true, fallback: .white), background: darkSurface) >= 4.5)
    }

    @Test("scheme outlines and default glass borders meet WCAG 2.2 3.0:1 non-text contrast")
    func outlineAndGlassBorderContrast() {
        #expect(contrastRatio(foreground: CurioColorScheme.dark.outline, background: CosmicPalette.surfaceDark) >= 3.0)
        #expect(contrastRatio(foreground: CurioColorScheme.dark.outlineVariant, background: CosmicPalette.surfaceDark) >= 3.0)
        #expect(contrastRatio(foreground: CurioColorScheme.light.outline, background: CosmicPalette.surfaceLight) >= 3.0)
        #expect(contrastRatio(foreground: CurioColorScheme.light.outlineVariant, background: CosmicPalette.surfaceLight) >= 3.0)
        #expect(contrastRatio(foreground: GlassTokens.defaultBorder(isDark: true), background: CosmicPalette.surfaceDark) >= 3.0)
        #expect(contrastRatio(foreground: GlassTokens.defaultBorder(isDark: false), background: CosmicPalette.surfaceLight) >= 3.0)
    }

    @Test("onPrimary meets WCAG AA 4.5:1 across curioAccentBrush stops")
    func onPrimaryOverAccentBrushContrast() {
        let dark = CurioColorScheme.dark
        #expect(contrastRatio(foreground: dark.onPrimary, background: dark.primary) >= 4.5)
        #expect(contrastRatio(foreground: dark.onPrimary, background: dark.tertiary) >= 4.5)

        let light = CurioColorScheme.light
        #expect(contrastRatio(foreground: light.onPrimary, background: light.primary) >= 4.5)
        #expect(contrastRatio(foreground: light.onPrimary, background: light.tertiary) >= 4.5)
    }

    @Test("Reduce Transparency resolves to .solid with 1.0 opaque surface fill")
    @MainActor
    func reduceTransparencyOpaqueSurface() {
        #expect(resolveGlassTier(reduceTransparency: true) == .solid)
        #expect(GlassTokens.solidSurfaceOpacity == 1.0)
        #expect(srgbComponents(GlassTokens.solidSurfaceFill(isDark: true)).a == 1.0)
        #expect(srgbComponents(GlassTokens.solidSurfaceFill(isDark: false)).a == 1.0)
    }
}
