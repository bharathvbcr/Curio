import SwiftUI
import Testing
#if canImport(UIKit)
import UIKit
#endif
@testable import Curio

/// Verifies `CurioTypography` Dynamic Type anchoring, exact default (`large`) metrics,
/// `Sendable` conformance, and scaled metric growth under larger Dynamic Type sizes
/// (WCAG 2.2 SC 1.4.4 Resize Text).
@Suite("CurioTypography Dynamic Type")
struct CurioTypographyTests {

    @Test("All 13 Material3 CurioFont roles preserve exact base metrics and semantic textStyle anchors")
    func coreMaterialRolesPreserveBaseMetrics() {
        #expect(CurioFont.displayLarge == CurioTextStyle(size: 57, weight: .black, tracking: -1.5, lineHeight: 64, textStyle: .largeTitle))
        #expect(CurioFont.displayMedium == CurioTextStyle(size: 45, weight: .black, tracking: -1.0, lineHeight: 52, textStyle: .largeTitle))
        #expect(CurioFont.displaySmall == CurioTextStyle(size: 36, weight: .black, tracking: -1.0, lineHeight: 44, textStyle: .largeTitle))

        #expect(CurioFont.headlineLarge == CurioTextStyle(size: 32, weight: .black, tracking: -1.0, lineHeight: 40, textStyle: .largeTitle))
        #expect(CurioFont.headlineMedium == CurioTextStyle(size: 28, weight: .heavy, tracking: -0.5, lineHeight: 36, textStyle: .title))
        #expect(CurioFont.headlineSmall == CurioTextStyle(size: 24, weight: .heavy, tracking: -0.5, lineHeight: 32, textStyle: .title2))

        #expect(CurioFont.titleLarge == CurioTextStyle(size: 22, weight: .black, tracking: -0.5, lineHeight: 28, textStyle: .title2))
        #expect(CurioFont.titleMedium == CurioTextStyle(size: 18, weight: .black, tracking: -0.2, lineHeight: 24, textStyle: .headline))
        #expect(CurioFont.titleSmall == CurioTextStyle(size: 14, weight: .bold, tracking: 0.0, lineHeight: 20, textStyle: .subheadline))

        #expect(CurioFont.bodyLarge == CurioTextStyle(size: 16, weight: .regular, tracking: 0.5, lineHeight: 24, textStyle: .body))
        #expect(CurioFont.bodyMedium == CurioTextStyle(size: 14, weight: .medium, tracking: 0.25, lineHeight: 20, textStyle: .subheadline))

        #expect(CurioFont.labelLarge == CurioTextStyle(size: 14, weight: .bold, tracking: 0.1, lineHeight: 20, textStyle: .subheadline))
        #expect(CurioFont.labelSmall == CurioTextStyle(size: 11, weight: .heavy, tracking: 1.0, lineHeight: 16, textStyle: .caption2))
    }

    @Test("Extension, code, and reader roles use semantic textStyle anchors and designs")
    func semanticAndExtensionRoles() {
        #expect(CurioFont.bodySmallLineHeight19.textStyle == .caption)
        #expect(CurioFont.bodySmallLineHeight19.size == 12)
        #expect(CurioFont.bodySmallLineHeight19.lineSpacing == 7)

        #expect(CurioFont.bodyMediumLineHeight21.textStyle == .subheadline)
        #expect(CurioFont.bodyMediumLineHeight21.size == 14)
        #expect(CurioFont.bodyMediumLineHeight21.lineSpacing == 7)

        #expect(CurioFont.codeBlock.design == .monospaced)
        #expect(CurioFont.codeBlock.textStyle == .footnote)
        #expect(CurioFont.codeSmall.design == .monospaced)
        #expect(CurioFont.codeSmall.textStyle == .caption)

        #expect(CurioFont.readerBody.design == .serif)
        #expect(CurioFont.readerBody.textStyle == .body)
        #expect(CurioFont.readerBody.lineSpacing == 10)
        #expect(CurioFont.readerAbstract.design == .serif)
        #expect(CurioFont.readerAbstract.textStyle == .body)
        #expect(CurioFont.readerAbstract.lineSpacing == 8)
    }

    @Test("CurioTextStyle.with preserves textStyle and design unless overridden")
    func withPreservesAnchorAndDesign() {
        let overridden = CurioFont.readerBody.with(weight: .bold)
        #expect(overridden.size == CurioFont.readerBody.size)
        #expect(overridden.weight == .bold)
        #expect(overridden.textStyle == .body)
        #expect(overridden.design == .serif)
        #expect(overridden.lineHeight == CurioFont.readerBody.lineHeight)

        let resized = CurioFont.titleLarge.with(size: 20, weight: .bold, tracking: 0)
        #expect(resized.size == 20)
        #expect(resized.weight == .bold)
        #expect(resized.tracking == 0)
        #expect(resized.lineSpacing == 0)
        #expect(resized.textStyle == .title2)
    }

    @Test("Every registered role has positive size and non-negative lineSpacing")
    func allCoreRolesAreWellFormed() {
        let validStyles = Set(Font.TextStyle.allCases)
        for (_, style) in CurioFont.allCoreRoles {
            #expect(style.size > 0)
            #expect(style.lineSpacing >= 0)
            #expect(validStyles.contains(style.textStyle))
        }
    }

    #if canImport(UIKit)
    private func uiTextStyle(for textStyle: Font.TextStyle) -> UIFont.TextStyle {
        switch textStyle {
        case .largeTitle: return .largeTitle
        case .title: return .title1
        case .title2: return .title2
        case .title3: return .title3
        case .headline: return .headline
        case .subheadline: return .subheadline
        case .body: return .body
        case .callout: return .callout
        case .footnote: return .footnote
        case .caption: return .caption1
        case .caption2: return .caption2
        @unknown default: return .body
        }
    }

    @Test("Dynamic Type scaling produces metrics strictly above 100% at accessibilityExtraExtraExtraLarge")
    func dynamicTypeScalingExceeds100Percent() {
        let defaultTraits = UITraitCollection(preferredContentSizeCategory: .large)
        let ax3Traits = UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge)

        for (name, style) in CurioFont.allCoreRoles {
            let metrics = UIFontMetrics(forTextStyle: uiTextStyle(for: style.textStyle))
            let baseScaled = metrics.scaledValue(for: style.size, compatibleWith: defaultTraits)
            let largeScaled = metrics.scaledValue(for: style.size, compatibleWith: ax3Traits)

            #expect(abs(baseScaled - style.size) < 0.01, "Base size should match at .large for \(name)")
            #expect(largeScaled > style.size, "Scaled size should exceed 100% at ax3 for \(name)")
        }

        // Readable body/label/code/reader roles must reach at least 200% at ax3 (WCAG 2.2 SC 1.4.4).
        let readableRoles: [CurioTextStyle] = [
            CurioFont.bodyLarge,
            CurioFont.bodyMedium,
            CurioFont.titleSmall,
            CurioFont.labelLarge,
            CurioFont.labelSmall,
            CurioFont.codeBlock,
            CurioFont.codeSmall,
            CurioFont.readerBody,
            CurioFont.readerAbstract,
            CurioFont.bodySmallLineHeight19,
            CurioFont.bodyMediumLineHeight21,
        ]
        for style in readableRoles {
            let metrics = UIFontMetrics(forTextStyle: uiTextStyle(for: style.textStyle))
            let ax3Size = metrics.scaledValue(for: style.size, compatibleWith: ax3Traits)
            #expect(ax3Size >= style.size * 2.0)
        }
    }
    #endif
}
