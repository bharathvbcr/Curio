//
//  CurioTypography.swift
//  Curio
//
//  Ports: app/src/main/java/com/example/ui/theme/Type.kt (the bold Material3 `Typography`).
//
//  CONVENTIONS §8 (Typography): `CurioFont` role factories return `(Font, tracking, lineSpacing)`;
//  apply `.font()` + `.tracking()` + `.lineSpacing()` together via a `.curioText(_:)` modifier.
//  Heavy weights (Black/ExtraBold) and ALL-CAPS + wide tracking are intentional — apply
//  `.textCase(.uppercase)` + `.tracking()` explicitly. Sizes/weights/tracking are exact at the
//  default Dynamic Type size (`.large`) and scale proportionally via `@ScaledMetric` anchored
//  to semantic SwiftUI `Font.TextStyle` roles (WCAG 2.2 SC 1.4.4 Resize Text).
//
//  Mapping notes (Compose → SwiftUI):
//   - Compose `fontSize` (sp)        → base point size scaled via `@ScaledMetric(relativeTo:)`.
//   - Compose `letterSpacing` (sp)   → `.tracking()` in points, scaled via `@ScaledMetric`.
//   - Compose `lineHeight` (sp)      → carried as `lineHeight`; `lineSpacing` (the EXTRA gap
//                                       SwiftUI adds between lines) is derived as
//                                       `lineHeight - fontSize`, floored at 0, and scaled via
//                                       `@ScaledMetric` so multi-line text reproduces Compose's
//                                       line box height at every Dynamic Type size.
//   - Compose `FontWeight.Black`     → `.black`, `ExtraBold` → `.heavy`, `Bold` → `.bold`,
//                                       `Medium` → `.medium`, `Normal` → `.regular`.
//     (SwiftUI has no distinct "ExtraBold"; `.heavy` is the closest standard weight below
//      `.black`, preserving the Black > ExtraBold > Bold ordering Compose intends.)
//

import SwiftUI

/// A fully-specified Curio text style mirroring one Material3 `TextStyle` role or semantic
/// typography slot. Carries the exact base size / weight / tracking / line metrics at the
/// default Dynamic Type size (`.large`), anchored to a SwiftUI `Font.TextStyle` so
/// `CurioTextModifier` scales all metrics proportionally with Dynamic Type.
struct CurioTextStyle: Equatable, Sendable {
    /// Base point size at the default Dynamic Type size (Compose `fontSize.sp`).
    let size: CGFloat
    /// Standard system weight mapped from the Compose `FontWeight`.
    let weight: Font.Weight
    /// Base letter spacing in points (Compose `letterSpacing.sp`). May be negative (tight display).
    let tracking: CGFloat
    /// Base target line-box height in points (Compose `lineHeight.sp`).
    let lineHeight: CGFloat
    /// Semantic SwiftUI text style anchor driving `@ScaledMetric` Dynamic Type scaling.
    let textStyle: Font.TextStyle
    /// Font design family (defaults to `.default`; `.monospaced` for code, `.serif` for reader).
    let design: Font.Design

    init(
        size: CGFloat,
        weight: Font.Weight,
        tracking: CGFloat = 0,
        lineHeight: CGFloat? = nil,
        textStyle: Font.TextStyle,
        design: Font.Design = .default
    ) {
        self.size = size
        self.weight = weight
        self.tracking = tracking
        self.lineHeight = lineHeight ?? size
        self.textStyle = textStyle
        self.design = design
    }

    /// Dynamic-Type-scaling SwiftUI font anchored to `textStyle` with this role's design and weight.
    var font: Font {
        Font.system(textStyle, design: design, weight: weight)
    }

    /// Resolves a SwiftUI `Font` at a `@ScaledMetric`-computed point size while preserving
    /// this role's weight and design.
    func font(scaledSize: CGFloat) -> Font {
        Font.system(size: scaledSize, weight: weight, design: design)
    }

    /// Base extra inter-line spacing SwiftUI adds to reproduce Compose's `lineHeight`
    /// (SwiftUI `.lineSpacing` is additive on top of the natural line height; we approximate
    /// the line box as `lineHeight - size`, never negative).
    var lineSpacing: CGFloat { max(0, lineHeight - size) }

    /// Returns a copy of this role with selective overrides while preserving its Dynamic Type
    /// `textStyle` anchor and `design` unless explicitly overridden.
    func with(
        size: CGFloat? = nil,
        weight: Font.Weight? = nil,
        tracking: CGFloat? = nil,
        lineHeight: CGFloat? = nil,
        textStyle: Font.TextStyle? = nil,
        design: Font.Design? = nil
    ) -> CurioTextStyle {
        let resolvedSize = size ?? self.size
        let resolvedLineHeight: CGFloat
        if let lineHeight {
            resolvedLineHeight = lineHeight
        } else if size != nil {
            resolvedLineHeight = resolvedSize
        } else {
            resolvedLineHeight = self.lineHeight
        }
        return CurioTextStyle(
            size: resolvedSize,
            weight: weight ?? self.weight,
            tracking: tracking ?? self.tracking,
            lineHeight: resolvedLineHeight,
            textStyle: textStyle ?? self.textStyle,
            design: design ?? self.design
        )
    }
}

// MARK: - CurioFont role registry

/// Bold type scale optimized for the X-inspired Curio look. One static role per Material3
/// `Typography` slot (with exact base values from `Type.kt`), plus semantic roles for
/// monospaced code, serif reader content, and compact UI metadata.
enum CurioFont {

    // Display — FontWeight.Black, tight negative tracking.
    static let displayLarge  = CurioTextStyle(size: 57, weight: .black, tracking: -1.5, lineHeight: 64, textStyle: .largeTitle)
    static let displayMedium = CurioTextStyle(size: 45, weight: .black, tracking: -1.0, lineHeight: 52, textStyle: .largeTitle)
    static let displaySmall  = CurioTextStyle(size: 36, weight: .black, tracking: -1.0, lineHeight: 44, textStyle: .largeTitle)

    // Headline — Black (large) then ExtraBold (medium/small).
    static let headlineLarge  = CurioTextStyle(size: 32, weight: .black, tracking: -1.0, lineHeight: 40, textStyle: .largeTitle)
    static let headlineMedium = CurioTextStyle(size: 28, weight: .heavy, tracking: -0.5, lineHeight: 36, textStyle: .title)
    static let headlineSmall  = CurioTextStyle(size: 24, weight: .heavy, tracking: -0.5, lineHeight: 32, textStyle: .title2)

    // Title — Black (large/medium) then Bold (small).
    static let titleLarge  = CurioTextStyle(size: 22, weight: .black, tracking: -0.5, lineHeight: 28, textStyle: .title2)
    static let titleMedium = CurioTextStyle(size: 18, weight: .black, tracking: -0.2, lineHeight: 24, textStyle: .headline)
    static let titleSmall  = CurioTextStyle(size: 14, weight: .bold,  tracking:  0.0, lineHeight: 20, textStyle: .subheadline)

    // Body — Normal (large), Medium (medium); positive tracking.
    static let bodyLarge  = CurioTextStyle(size: 16, weight: .regular, tracking: 0.5,  lineHeight: 24, textStyle: .body)
    static let bodyMedium = CurioTextStyle(size: 14, weight: .medium,  tracking: 0.25, lineHeight: 20, textStyle: .subheadline)

    // Label — Bold (large), ExtraBold (small); small caps style with wide tracking.
    static let labelLarge = CurioTextStyle(size: 14, weight: .bold,  tracking: 0.1, lineHeight: 20, textStyle: .subheadline)
    static let labelSmall = CurioTextStyle(size: 11, weight: .heavy, tracking: 1.0, lineHeight: 16, textStyle: .caption2)

    // Code — Monospaced roles for fenced code blocks and URLs.
    static let codeBlock = CurioTextStyle(size: 13, weight: .regular, tracking: 0.0, lineHeight: 18, textStyle: .footnote, design: .monospaced)
    static let codeSmall = CurioTextStyle(size: 12, weight: .regular, tracking: 0.0, lineHeight: 16, textStyle: .caption, design: .monospaced)

    // Reader — Serif & article reading roles composed with ReaderViewScreen's `fontScale`.
    static let readerBody         = CurioTextStyle(size: 16, weight: .regular, tracking: 0.0, lineHeight: 26, textStyle: .body, design: .serif)
    static let readerAbstract     = CurioTextStyle(size: 14, weight: .regular, tracking: 0.0, lineHeight: 22, textStyle: .body, design: .serif)
    static let readerDeepAnalysis = CurioTextStyle(size: 14, weight: .regular, tracking: 0.0, lineHeight: 22, textStyle: .body)
    static let readerHeadline     = CurioTextStyle(size: 18, weight: .bold,    tracking: 0.0, lineHeight: 24, textStyle: .headline)

    // UI metadata & compact labels (natural tracking = 0 for non-caps copy).
    static let bodySmall     = CurioTextStyle(size: 12, weight: .regular,  textStyle: .caption)
    static let bodySmallBold = CurioTextStyle(size: 12, weight: .bold,     textStyle: .caption)
    static let footnote      = CurioTextStyle(size: 13, weight: .regular,  textStyle: .footnote)
    static let footnoteBold  = CurioTextStyle(size: 13, weight: .semibold, textStyle: .footnote)
    static let caption       = CurioTextStyle(size: 11, weight: .regular,  textStyle: .caption2)
    static let captionBold   = CurioTextStyle(size: 11, weight: .bold,     textStyle: .caption2)
    static let captionBlack  = CurioTextStyle(size: 11, weight: .black,    textStyle: .caption2)
    static let micro         = CurioTextStyle(size: 10, weight: .regular,  textStyle: .caption2)
    static let microBold     = CurioTextStyle(size: 10, weight: .bold,     textStyle: .caption2)
    static let microBlack    = CurioTextStyle(size: 10, weight: .black,    textStyle: .caption2)

    /// All core Material3 + semantic Curio roles, exposed for automated Dynamic Type tests.
    static let allCoreRoles: [(name: String, style: CurioTextStyle)] = [
        ("displayLarge", displayLarge),
        ("displayMedium", displayMedium),
        ("displaySmall", displaySmall),
        ("headlineLarge", headlineLarge),
        ("headlineMedium", headlineMedium),
        ("headlineSmall", headlineSmall),
        ("titleLarge", titleLarge),
        ("titleMedium", titleMedium),
        ("titleSmall", titleSmall),
        ("bodyLarge", bodyLarge),
        ("bodyMedium", bodyMedium),
        ("labelLarge", labelLarge),
        ("labelSmall", labelSmall),
        ("codeBlock", codeBlock),
        ("codeSmall", codeSmall),
        ("readerBody", readerBody),
        ("readerAbstract", readerAbstract),
        ("readerDeepAnalysis", readerDeepAnalysis),
        ("readerHeadline", readerHeadline),
    ]
}

// MARK: - .curioText(_:scale:) modifier

private struct CurioTextModifier: ViewModifier {
    let style: CurioTextStyle
    let scaleMultiplier: CGFloat
    @ScaledMetric private var scaledSize: CGFloat
    @ScaledMetric private var scaledLineSpacing: CGFloat
    @ScaledMetric private var scaledTrackingMagnitude: CGFloat

    init(style: CurioTextStyle, scaleMultiplier: CGFloat = 1.0) {
        self.style = style
        self.scaleMultiplier = scaleMultiplier
        self._scaledSize = ScaledMetric(wrappedValue: style.size, relativeTo: style.textStyle)
        self._scaledLineSpacing = ScaledMetric(wrappedValue: style.lineSpacing, relativeTo: style.textStyle)
        self._scaledTrackingMagnitude = ScaledMetric(wrappedValue: abs(style.tracking), relativeTo: style.textStyle)
    }

    private var effectiveTracking: CGFloat {
        let signed = style.tracking < 0 ? -scaledTrackingMagnitude : scaledTrackingMagnitude
        return signed * scaleMultiplier
    }

    func body(content: Content) -> some View {
        content
            .font(style.font(scaledSize: scaledSize * scaleMultiplier))
            .tracking(effectiveTracking)
            .lineSpacing(scaledLineSpacing * scaleMultiplier)
    }
}

// MARK: - .curioSymbol(size:weight:design:relativeTo:) modifier

private struct CurioSymbolModifier: ViewModifier {
    let weight: Font.Weight
    let design: Font.Design
    @ScaledMetric private var scaledSize: CGFloat

    init(
        size: CGFloat,
        weight: Font.Weight,
        design: Font.Design,
        relativeTo textStyle: Font.TextStyle
    ) {
        self.weight = weight
        self.design = design
        self._scaledSize = ScaledMetric(wrappedValue: size, relativeTo: textStyle)
    }

    func body(content: Content) -> some View {
        content.font(Font.system(size: scaledSize, weight: weight, design: design))
    }
}

extension View {
    /// Applies a Curio type role's Dynamic-Type-scaled font, tracking, and line spacing together.
    /// For ALL-CAPS label roles, pair with `.textCase(.uppercase)` at the call site
    /// (the role tracking — e.g. `labelSmall`'s `1.0` — is already tuned for caps).
    /// Pass `scale` (e.g. `ReaderViewScreen`'s in-app `fontScale` or `CurioMarkdown` heading
    /// multipliers) to compose an explicit multiplier on top of system Dynamic Type scaling.
    func curioText(_ style: CurioTextStyle, scale: CGFloat = 1.0) -> some View {
        modifier(CurioTextModifier(style: style, scaleMultiplier: scale))
    }

    /// Applies a Dynamic-Type-scaled font size for SF Symbols and decorative icon glyphs,
    /// preserving exact base point sizes at the default Dynamic Type setting (`.large`).
    func curioSymbol(
        size: CGFloat,
        weight: Font.Weight = .regular,
        design: Font.Design = .default,
        relativeTo textStyle: Font.TextStyle = .body
    ) -> some View {
        modifier(CurioSymbolModifier(size: size, weight: weight, design: design, relativeTo: textStyle))
    }
}
