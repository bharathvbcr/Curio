//
//  CurioColors.swift
//  Curio
//
//  Ports: app/src/main/java/com/example/ui/theme/CurioColors.kt.
//
//  Centralizes Curio's adaptive semantic (Favorite) and brand (arXiv, GitHub, Hugging Face)
//  accent tokens so light and dark surfaces both satisfy WCAG 2.2 AA (>= 4.5:1), alongside
//  the WCAG 2.2 relative-luminance `onColor` helper used by Space badges and swatches.
//

import Foundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Semantic + brand color tokens and WCAG 2.2 luminance helper mirroring `CurioColors.kt`.
enum CurioColors {

    // MARK: - Adaptive brand & semantic tokens

    // Light-surface compliant accents (all >= 4.5:1 on #FFFFFF).
    static let favoriteLight = Color(argb: 0xFFC2184B)       // 5.96:1 on #FFFFFF
    static let arxivRedLight = Color(argb: 0xFFC62828)       // 5.62:1 on #FFFFFF
    static let githubGreenLight = Color(argb: 0xFF1B7A34)    // 5.41:1 on #FFFFFF
    static let huggingAmberLight = Color(argb: 0xFF9A5B00)   // 5.43:1 on #FFFFFF

    // Dark-surface compliant accents (all >= 4.5:1 on #14131A).
    static let favoriteDark = Color(argb: 0xFFFF5A6E)        // 6.10:1 on #14131A
    static let arxivRedDark = Color(argb: 0xFFFF6E6A)        // 6.76:1 on #14131A
    static let githubGreenDark = Color(argb: 0xFF66BB6A)     // 7.81:1 on #14131A
    static let huggingAmberDark = Color(argb: 0xFFFFB300)    // 10.28:1 on #14131A

    /// Favorite / like accent — adapts per surface so it stays WCAG AA legible in light and dark modes.
    static func favorite(isDark: Bool) -> Color {
        isDark ? favoriteDark : favoriteLight
    }

    /// arXiv brand red — adapts per surface.
    static func arxivRed(isDark: Bool) -> Color {
        isDark ? arxivRedDark : arxivRedLight
    }

    /// GitHub brand green — adapts per surface.
    static func githubGreen(isDark: Bool) -> Color {
        isDark ? githubGreenDark : githubGreenLight
    }

    /// Hugging Face brand amber — adapts per surface.
    static func huggingAmber(isDark: Bool) -> Color {
        isDark ? huggingAmberDark : huggingAmberLight
    }

    /// Brand accent for a bookmark's `SourceType`, falling back to `fallback` for tweets and unknown sources.
    static func sourceAccent(
        _ source: SourceType?,
        isDark: Bool,
        fallback: Color
    ) -> Color {
        switch source {
        case .ARXIV: return arxivRed(isDark: isDark)
        case .GITHUB: return githubGreen(isDark: isDark)
        case .HUGGING_FACE: return huggingAmber(isDark: isDark)
        default: return fallback
        }
    }

    // MARK: - WCAG 2.2 relative luminance & foreground ink

    /// WCAG 2.2 relative luminance crossover where black and white ink achieve equal contrast
    /// (`sqrt(1.05 * 0.05) - 0.05 ≈ 0.1791`). Above this threshold, black ink yields >= 4.58:1;
    /// at or below it, white ink yields >= 4.58:1.
    static let luminanceThreshold: Double = 0.179

    /// Computes WCAG 2.2 relative luminance for sRGB channels in `0.0...1.0`.
    static func relativeLuminance(red: Double, green: Double, blue: Double) -> Double {
        func linearize(_ channel: Double) -> Double {
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(red) + 0.7152 * linearize(green) + 0.0722 * linearize(blue)
    }

    /// Computes WCAG 2.2 relative luminance from a packed `0xAARRGGBB` `Int64` value.
    static func relativeLuminance(packedARGB value: Int64) -> Double {
        let argb = UInt32(truncatingIfNeeded: value)
        let r = Double((argb >> 16) & 0xFF) / 255.0
        let g = Double((argb >> 8) & 0xFF) / 255.0
        let b = Double(argb & 0xFF) / 255.0
        return relativeLuminance(red: r, green: g, blue: b)
    }

    /// Returns opaque `Color.black` or `Color.white` — whichever achieves higher WCAG 2.2
    /// contrast (>= 4.5:1) on top of the packed `0xAARRGGBB` background.
    static func onColor(packedARGB background: Int64) -> Color {
        relativeLuminance(packedARGB: background) > luminanceThreshold ? .black : .white
    }

    /// Returns opaque `Color.black` or `Color.white` — whichever achieves higher WCAG 2.2
    /// contrast (>= 4.5:1) on top of `background`.
    static func onColor(_ background: Color) -> Color {
        let (r, g, b) = resolveSRGB(background)
        return relativeLuminance(red: r, green: g, blue: b) > luminanceThreshold ? .black : .white
    }

    private static func resolveSRGB(_ color: Color) -> (Double, Double, Double) {
        #if canImport(UIKit)
        let ui = UIColor(color)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        ui.getRed(&r, green: &g, blue: &b, alpha: &a)
        return (Double(r), Double(g), Double(b))
        #elseif canImport(AppKit)
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? .black
        return (Double(ns.redComponent), Double(ns.greenComponent), Double(ns.blueComponent))
        #else
        return (0, 0, 0)
        #endif
    }
}
