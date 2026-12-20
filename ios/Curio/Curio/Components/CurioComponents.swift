//
//  CurioComponents.swift
//  Curio
//
//  Ports: app/src/main/java/com/example/ui/CurioComponents.kt
//         (TagChip, DetailPanel, MarkdownDetailPanel, StatTile,
//          CurioFallbackCover, FeedIconAction, QuickFilterPill, TypingDots).
//
//  Reusable feed/detail widgets: chips, pills, panels, tiles, the no-image fallback cover,
//  the spinning circular feed-icon action, the quick-filter pill with count badge, and the
//  3-dot typing indicator.
//
//  CONVENTIONS §8/§9 (Components):
//   - uniform press feedback via the shared `.curioPressBounce` ButtonStyle (replaces ripple);
//   - non-hit-testing `.bounceScale(active:)` for selection/active states;
//   - centralized source-type → color/glyph (here via `sourceGlyph(_:)`, mirroring the Android
//     `when (sourceType)` blocks that recur across the card + cover);
//   - per-mode alphas/hex carried verbatim from the Compose modifiers;
//   - heavy typography (`.black`/`.heavy`) + explicit `.textCase(.uppercase)` + tracking;
//   - `category` (the AI taxonomy bucket) is shown ONLY on the fallback cover as a `#hashtag`,
//     exactly as Android did — it never surfaces as a first-class label elsewhere.
//
//  Format/lookup helpers consumed here (`CurioFormat.getCategoryColor`, `.sourceDisplayName`)
//  live in the Screens module per DESIGN §10; this widget layer treats them as the documented
//  static API surface (DESIGN "Notes for implementers").
//

import SwiftUI

// MARK: - TagChip

/// A tappable `#tag` chip with press bounce. Tapping selects the tag as a search filter.
struct TagChip: View {
    let tag: String
    let onTap: () -> Void

    @Environment(\.curioColors) private var colors

    var body: some View {
        Button(action: onTap) {
            Text("#\(tag)")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(colors.primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(colors.primary.opacity(0.10), in: Capsule())
        }
        .buttonStyle(.curioPressBounce)
    }
}

// MARK: - DetailPanel

/// A tinted, bordered labelled text block used in the expanded card / reader for OCR,
/// summary, abstract, and note sections.
struct DetailPanel: View {
    let label: String
    let bodyText: String
    let accent: Color
    var bold: Bool = false

    init(label: String, body: String, accent: Color, bold: Bool = false) {
        self.label = label
        self.bodyText = body
        self.accent = accent
        self.bold = bold
    }

    @Environment(\.curioColors) private var colors

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(size: 11, weight: .black))
                .tracking(0.8)
                .foregroundStyle(accent)
            Text(self.bodyText)
                .font(.system(size: 12, weight: bold ? .bold : .regular))
                .lineSpacing(19 - 12)
                .foregroundStyle(colors.onSurface.opacity(0.9))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(accent.opacity(0.20), lineWidth: 1) }
    }
}

// MARK: - MarkdownDetailPanel

/// Detail panel whose body is rendered as markdown (headings, bullets, **bold**). Used for
/// the deep-analysis section; an optional leading icon precedes the label.
struct MarkdownDetailPanel: View {
    let label: String
    let bodyText: String
    let accent: Color
    var systemImage: String? = nil

    init(label: String, body: String, accent: Color, systemImage: String? = nil) {
        self.label = label
        self.bodyText = body
        self.accent = accent
        self.systemImage = systemImage
    }

    @Environment(\.curioColors) private var colors

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 13, height: 13)
                        .foregroundStyle(accent)
                }
                Text(label)
                    .font(.system(size: 11, weight: .black))
                    .tracking(0.8)
                    .foregroundStyle(accent)
            }
            MarkdownText(
                markdown: self.bodyText,
                style: CurioFont.bodySmallLineHeight19,
                color: colors.onSurface.opacity(0.92),
                accent: accent
            )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(accent.opacity(0.20), lineWidth: 1) }
    }
}

// MARK: - StatTile

/// A glass stat card: a tinted icon chip over a big value over an ALL-CAPS label.
/// Used in the feed header strip and insights dashboard.
struct StatTile: View {
    let label: String
    let value: String
    let systemImage: String
    let color: Color
    let tier: GlassTier
    var onClick: (() -> Void)? = nil

    @Environment(\.curioColors) private var colors

    var body: some View {
        Group {
            if let onClick {
                Button(action: onClick) { tileContent }
                    .buttonStyle(.curioPressBounce)
            } else {
                tileContent
            }
        }
    }

    private var tileContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: systemImage)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(color)
                .frame(width: 30, height: 30)
                .background(color.opacity(0.16), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            Text(value)
                .font(.system(size: 24, weight: .black))
                .foregroundStyle(colors.onSurface)
            Text(label.uppercased())
                .font(.system(size: 11, weight: .bold))
                .tracking(0.6)
                .foregroundStyle(colors.onSurface.opacity(0.55))
        }
        .padding(14)
        .glassSurface(tier: tier, shape: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

/// Elegant gradient cover shown when a bookmark has no real or generated image. Keeps the feed
/// visually consistent — every card has a media anchor instead of collapsing into a bare text
/// block. Carries an oversized translucent source glyph watermark + source label + (optional)
/// category hashtag.
struct CurioFallbackCover: View {
    let bookmark: Bookmark
    let srcColor: Color
    let accent: Color
    let isExpanded: Bool

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [srcColor.opacity(0.9), accent.opacity(0.45)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            // Oversized translucent watermark glyph, center-end.
            HStack {
                Spacer()
                Image(systemName: sourceGlyph(bookmark.sourceType))
                    .font(.system(size: isExpanded ? 92 : 64, weight: .regular))
                    .foregroundStyle(Color.white.opacity(0.22))
                    .padding(.trailing, 6)
            }

            // Source name + category hashtag, bottom-start.
            VStack(alignment: .leading, spacing: 2) {
                Spacer()
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(CurioFormat.sourceDisplayName(bookmark).uppercased())
                            .font(.system(size: 12, weight: .black))
                            .tracking(1.0)
                            .foregroundStyle(.white)
                        if let category = bookmark.category, !category.isBlank {
                            Text("#\(category.lowercased().replacingOccurrences(of: " ", with: "_"))")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(Color.white.opacity(0.85))
                        }
                    }
                    Spacer()
                }
                .padding(14)
            }
        }
        .frame(height: isExpanded ? 104 : 70)
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.12), lineWidth: 1) }
    }
}

// MARK: - FeedIconAction

/// Compact circular glass icon button used in the feed control strip. `active` tints it
/// primary; `spinning` rotates the glyph continuously (sync in progress).
struct FeedIconAction: View {
    let systemImage: String
    let accessibilityLabel: String
    var active: Bool = false
    var spinning: Bool = false
    let onTap: () -> Void

    @Environment(\.curioColors) private var colors
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var angle: Double = 0

    private var tint: Color {
        active ? colors.primary : colors.onSurface.opacity(0.7)
    }

    var body: some View {
        Button(action: onTap) {
            Image(systemName: systemImage)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(tint)
                .rotationEffect(.degrees(spinning ? angle : 0))
                .frame(width: 38, height: 38)
                .background(
                    (active ? colors.primary.opacity(0.16) : colors.onSurface.opacity(0.06)),
                    in: Circle()
                )
        }
        .buttonStyle(.curioPressBounce(pressedScale: 0.85))
        .accessibilityLabel(accessibilityLabel)
        .onChange(of: spinning) { _, isSpinning in
            if isSpinning && !reduceMotion {
                angle = 0
                withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) {
                    angle = 360
                }
            } else {
                withAnimation(.linear(duration: 0)) { angle = 0 }
            }
        }
        .onAppear {
            if spinning && !reduceMotion {
                withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) {
                    angle = 360
                }
            }
        }
    }
}

// MARK: - QuickFilterPill

/// Quick-filter pill (All / Favorites / Read later) with an optional count badge. Active
/// state tints + outlines the pill and bounces it via the non-hit-testing `.bounceScale`.
struct QuickFilterPill: View {
    let label: String
    let systemImage: String
    let count: Int?
    let active: Bool
    let color: Color
    let onTap: () -> Void

    @Environment(\.curioColors) private var colors

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(active ? color : colors.onSurface.opacity(0.6))
                Text(label)
                    .font(.system(size: 11, weight: .bold))
                    .tracking(0.5)
                    .foregroundStyle(active ? color : colors.onSurface.opacity(0.75))
                if let count, count > 0 {
                    Text("\(count)")
                        .font(.system(size: 10, weight: .black))
                        .foregroundStyle(active ? Color.white : colors.onSurface.opacity(0.7))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(active ? color : colors.onSurface.opacity(0.12), in: Capsule())
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(
                (active ? color.opacity(0.18) : colors.onSurface.opacity(0.05)),
                in: Capsule()
            )
            .overlay { Capsule().stroke(active ? color.opacity(0.55) : Color.clear, lineWidth: 1) }
        }
        .buttonStyle(.curioPressBounce(pressedScale: 0.93))
        .bounceScale(active: active)
    }
}

// MARK: - TypingDots

/// Three staggered, pulsing dots — the chat "assistant is typing" indicator. Each dot scales
/// 0.5→1.0 on a 600ms reversing cycle, staggered by 150ms, with alpha tracking the scale.
struct TypingDots: View {
    let color: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var animate = false

    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<3, id: \.self) { i in
                Dot(color: color, index: i, animate: animate, reduceMotion: reduceMotion)
            }
        }
        .onAppear { animate = true }
    }

    private struct Dot: View {
        let color: Color
        let index: Int
        let animate: Bool
        let reduceMotion: Bool

        var body: some View {
            // Static endpoint scale when Reduce Motion is on (no infinite animation).
            let scale: CGFloat = reduceMotion ? 0.75 : (animate ? 1.0 : 0.5)
            Circle()
                .fill(color.opacity(0.4 + Double(scale) * 0.5))
                .frame(width: 7, height: 7)
                .scaleEffect(scale)
                .animation(
                    reduceMotion
                        ? nil
                        : .easeInOut(duration: 0.6)
                            .repeatForever(autoreverses: true)
                            .delay(Double(index) * 0.15),
                    value: animate
                )
        }
    }
}

// MARK: - Source glyph centralizer
//
// Centralizes the source-type → SF Symbol mapping that recurs across the card avatar/cover
// (CONVENTIONS §8: centralize source-type→glyph to avoid drift). Substitutions vs the Android
// Material icons:
//   GITHUB        : Icons.Filled.Hub                 → "point.3.connected.trianglepath.dotted"
//   ARXIV         : Icons.AutoMirrored.Filled.MenuBook → "book"
//   HUGGING_FACE  : Icons.Filled.AutoAwesome         → "sparkles"
//   else / nil    : Icons.Filled.Bookmarks           → "bookmark.fill"

/// Maps a `SourceType` (or nil) to the SF Symbol glyph used for its avatar/cover watermark.
func sourceGlyph(_ sourceType: SourceType?) -> String {
    switch sourceType {
    case .GITHUB: return "point.3.connected.trianglepath.dotted"
    case .ARXIV: return "book"
    case .HUGGING_FACE: return "sparkles"
    default: return "bookmark.fill"
    }
}

// MARK: - bodySmall (lineHeight 19) helper role

extension CurioFont {
    /// `MaterialTheme.typography.bodySmall.copy(lineHeight = 19.sp)` — the markdown panel body
    /// role (bodySmall is 12pt; line height bumped to 19 to match the Compose copy).
    static let bodySmallLineHeight19 = CurioTextStyle(size: 12, weight: .regular, tracking: 0.4, lineHeight: 19)
}

// MARK: - String.isBlank parity (Kotlin)

extension String {
    /// Kotlin `String.isBlank()`: empty or whitespace-only. (Mirrors `isNullOrBlank` checks
    /// once the optional has been unwrapped at the call site.)
    var isBlank: Bool { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

// MARK: - CurioAccessibilityAnnouncer

/// `@MainActor` VoiceOver announcement helper (WCAG 2.2 SC 4.1.3).
///
/// Uses `AccessibilityNotification.Announcement(_:).post()` natively on iOS 26 / macOS 26 under
/// Swift 6 strict concurrency, with deduplication and key-based throttling so rapid countdown
/// updates (such as `SyncUiState.rateLimited`) do not flood the speech queue every second.
@MainActor
enum CurioAccessibilityAnnouncer {
    private static var lastMessage: String?
    private static var lastAnnouncementDate: Date = .distantPast
    private static var lastThrottleDates: [String: Date] = [:]

    static func announce(
        _ message: String,
        minInterval: TimeInterval = 0,
        throttleKey: String? = nil
    ) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let now = Date()
        if let throttleKey, minInterval > 0 {
            if let previous = lastThrottleDates[throttleKey],
               now.timeIntervalSince(previous) < minInterval {
                return
            }
            lastThrottleDates[throttleKey] = now
        } else if trimmed == lastMessage, now.timeIntervalSince(lastAnnouncementDate) < 1.5 {
            return
        }

        lastMessage = trimmed
        lastAnnouncementDate = now
        AccessibilityNotification.Announcement(trimmed).post()
    }
}

// MARK: - CurioToggleRow

/// Shared accessible switch row (WCAG 2.2 SC 4.1.2).
///
/// Renders title, optional subtitle, optional decorative leading icon, and a natively labeled
/// `Toggle(isOn:)` with `.accessibilityLabel(title)` and `.accessibilityHint(subtitle ?? "")`
/// so VoiceOver reads one merged switch control without empty `.labelsHidden()` traps.
struct CurioToggleRow: View {
    let title: String
    var subtitle: String? = nil
    var systemImage: String? = nil
    var iconTint: Color? = nil
    @Binding var isOn: Bool
    var tint: Color? = nil
    var titleFont: Font = .system(size: 14, weight: .bold)
    var subtitleFont: Font = .system(size: 11, weight: .heavy)
    var subtitleTracking: CGFloat = 1.0
    var subtitleColor: Color? = nil
    var subtitleSpacing: CGFloat = 4
    var accessibilityIdentifier: String? = nil

    @Environment(\.curioColors) private var colors

    @ViewBuilder
    var body: some View {
        let toggle = Toggle(isOn: $isOn) {
            HStack(spacing: 10) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 18))
                        .foregroundStyle(iconTint ?? colors.onSurface.opacity(0.5))
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: subtitleSpacing) {
                    Text(title)
                        .font(titleFont)
                        .foregroundStyle(colors.onSurface)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(subtitleFont)
                            .tracking(subtitleTracking)
                            .foregroundStyle(subtitleColor ?? colors.onSurface.opacity(0.6))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .tint(tint ?? colors.primary)
        .accessibilityLabel(title)
        .accessibilityHint(subtitle ?? "")
        .frame(maxWidth: .infinity)

        if let accessibilityIdentifier {
            toggle.accessibilityIdentifier(accessibilityIdentifier)
        } else {
            toggle
        }
    }
}

// MARK: - CurioSectionHeader

/// Shared accessible section heading (WCAG 2.2 SC 1.3.1).
///
/// Applies `.accessibilityAddTraits(.isHeader)` so VoiceOver rotor heading navigation jumps
/// cleanly across settings cards and editor sections.
struct CurioSectionHeader: View {
    let title: String
    var font: Font = .system(size: 18, weight: .bold)
    var color: Color? = nil
    var systemImage: String? = nil
    var iconSize: CGFloat = 20
    var iconColor: Color? = nil
    var iconSpacing: CGFloat = 8
    var fillWidth: Bool = false

    @Environment(\.curioColors) private var colors

    var body: some View {
        Group {
            if let systemImage {
                HStack(spacing: iconSpacing) {
                    Image(systemName: systemImage)
                        .font(.system(size: iconSize))
                        .foregroundStyle(iconColor ?? colors.primary)
                        .accessibilityHidden(true)
                    Text(title)
                        .font(font)
                        .foregroundStyle(color ?? colors.onSurface)
                }
                .frame(maxWidth: fillWidth ? .infinity : nil, alignment: .leading)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
            } else {
                Text(title)
                    .font(font)
                    .foregroundStyle(color ?? colors.onSurface)
                    .frame(maxWidth: fillWidth ? .infinity : nil, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
            }
        }
    }
}

// MARK: - CurioStatusBanner

/// Shared accessible glass status/error banner (WCAG 2.2 SC 4.1.3).
///
/// Announces status changes via `CurioAccessibilityAnnouncer` on appearance and message update
/// without moving VoiceOver focus, while keeping action buttons (such as Retry or Dismiss)
/// independently focusable.
struct CurioStatusBanner<S: Shape, Content: View>: View {
    let tier: GlassTier
    let announcement: String
    let shape: S
    var tint: Color? = nil
    var borderColor: Color? = nil
    var spacing: CGFloat = 8
    var announcementThrottleKey: String? = nil
    var announcementMinInterval: TimeInterval = 0
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(spacing: spacing) {
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassSurface(tier: tier, shape: shape, tint: tint, borderColor: borderColor)
        .onAppear {
            CurioAccessibilityAnnouncer.announce(
                announcement,
                minInterval: announcementMinInterval,
                throttleKey: announcementThrottleKey
            )
        }
        .onChange(of: announcement) { _, newValue in
            CurioAccessibilityAnnouncer.announce(
                newValue,
                minInterval: announcementMinInterval,
                throttleKey: announcementThrottleKey
            )
        }
    }
}

extension CurioStatusBanner where S == RoundedRectangle {
    init(
        tier: GlassTier,
        announcement: String,
        tint: Color? = nil,
        borderColor: Color? = nil,
        spacing: CGFloat = 8,
        announcementThrottleKey: String? = nil,
        announcementMinInterval: TimeInterval = 0,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.tier = tier
        self.announcement = announcement
        self.shape = GlassTokens.containerShape
        self.tint = tint
        self.borderColor = borderColor
        self.spacing = spacing
        self.announcementThrottleKey = announcementThrottleKey
        self.announcementMinInterval = announcementMinInterval
        self.content = content
    }
}
