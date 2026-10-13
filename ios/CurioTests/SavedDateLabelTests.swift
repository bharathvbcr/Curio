import Foundation
import Testing
@testable import Curio

/// "Saved / added" is `Bookmark.addedAt` (`savedAt`, else `createdAt`), never the post's
/// `createdAt`. Ports of Android `DigestController.recentSaves` (`DigestController.kt:70`),
/// `CurioPostCard.kt:438` and `CurioInsightsScreen.kt:520`.
@Suite("Saved-date labels use addedAt")
struct SavedDateLabelTests {
    private let now: Int64 = 1_800_000_000_000
    private let day: Int64 = 86_400_000

    private func row(_ id: String, createdAt: Int64, savedAt: Int64 = 0) -> Bookmark {
        Bookmark(id: id, text: "t \(id)", createdAt: createdAt, userId: "u", savedAt: savedAt)
    }

    @MainActor
    @Test func digestWindowFollowsSaveTimeNotPostTime() {
        // Posted a year ago, bookmarked yesterday: belongs in this week's digest.
        let oldPostSavedYesterday = row("a", createdAt: now - 365 * day, savedAt: now - day)
        // Posted yesterday, bookmarked a month ago: does not.
        let newPostSavedLongAgo = row("b", createdAt: now - day, savedAt: now - 30 * day)
        // Never stamped: addedAt falls back to createdAt.
        let unstampedRecent = row("c", createdAt: now - 2 * day)
        let unstampedOld = row("d", createdAt: now - 20 * day)
        let recent = DigestController.recentSaves(
            [oldPostSavedYesterday, newPostSavedLongAgo, unstampedRecent, unstampedOld], now: now
        )
        #expect(recent.map(\.id) == ["a", "c"])
    }

    @Test func handleFallbackShowsTheSaveDate() {
        let b = row("a", createdAt: now - 400 * day, savedAt: now - day)
        #expect(CurioFormat.savedHandleFallback(b) == "saved · \(CurioFormat.formatEpoch(now - day))")
    }

    @Test func sourceLinesShowTheSaveAge() {
        let b = row("a", createdAt: now - 400 * day, savedAt: Int64(Date().timeIntervalSince1970 * 1000) - 2 * 3_600_000)
        let name = CurioFormat.sourceDisplayName(b)
        #expect(CurioFormat.sourceSavedLine(b, savedLabel: true) == "\(name) · saved 2h")
        #expect(CurioFormat.sourceSavedLine(b, savedLabel: false) == "\(name) · 2h")
    }
}
