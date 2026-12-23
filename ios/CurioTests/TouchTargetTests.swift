import SwiftUI
import Testing
@testable import Curio

#if canImport(UIKit)
import UIKit

/// Verifies that the shared `View.minTouchTarget(_:)` modifier expands undersized interactive
/// SwiftUI controls to at least Apple's 44x44 pt minimum hit target (WCAG 2.2 SC 2.5.8) without
/// clipping larger controls or causing adjacent banner actions to overlap.
@Suite("TouchTargetAccessibility (44pt minimum hit targets)")
@MainActor
struct TouchTargetTests {

    private func measure<V: View>(_ view: V) -> CGSize {
        let controller = UIHostingController(rootView: view)
        return controller.sizeThatFits(in: CGSize(width: 390, height: 844))
    }

    @Test("minTouchTarget defaults to at least 44x44 pt for 14pt dismiss glyph")
    func defaultMinimumForDismissGlyph() {
        let size = measure(
            Image(systemName: "xmark")
                .font(.system(size: 14, weight: .semibold))
                .minTouchTarget()
        )
        #expect(size.width >= 44)
        #expect(size.height >= 44)
    }

    @Test("minTouchTarget(44) expands 20x20 pt selection ring to at least 44x44 pt")
    func expandsSelectionRingTo44pt() {
        let size = measure(
            Circle()
                .stroke(Color.primary, lineWidth: 1.5)
                .frame(width: 20, height: 20)
                .minTouchTarget(44)
        )
        #expect(size.width >= 44)
        #expect(size.height >= 44)
    }

    @Test("minTouchTarget(44) expands 18x18 pt search clear glyph to at least 44x44 pt")
    func expandsSearchClearGlyphTo44pt() {
        let size = measure(
            Image(systemName: "xmark")
                .font(.system(size: 18, weight: .semibold))
                .frame(width: 18, height: 18)
                .minTouchTarget(44)
        )
        #expect(size.width >= 44)
        #expect(size.height >= 44)
    }

    @Test("minTouchTarget respects custom minimum size and preserves larger views")
    func customSizeAndLargerViewPreserved() {
        let custom = measure(
            Image(systemName: "xmark")
                .font(.system(size: 14))
                .minTouchTarget(48)
        )
        #expect(custom.width >= 48)
        #expect(custom.height >= 48)

        let large = measure(
            Color.clear
                .frame(width: 120, height: 56)
                .minTouchTarget(44)
        )
        #expect(large.width >= 120)
        #expect(large.height >= 56)
    }

    @Test("adjacent Retry sync and Dismiss targets do not overlap in HStack")
    func adjacentBannerButtonsDoNotOverlap() {
        let size = measure(
            HStack(spacing: 8) {
                Button {} label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 16, weight: .semibold))
                        .minTouchTarget(44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Retry sync")

                Button {} label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .semibold))
                        .minTouchTarget(44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
            }
        )
        #expect(size.width >= 96) // 44 + 8 spacing + 44
        #expect(size.height >= 44)
    }
}
#endif
