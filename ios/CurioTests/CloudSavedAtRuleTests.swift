import Foundation
import Testing
@testable import Curio

/// The cross-platform `savedAt` missing-field rule: a Firestore document without `savedAt` reads
/// as `0` ("unset") — never back-filled from `createdAt` — and readers use `Bookmark.addedAt`.
/// Android's `FirebaseSyncManager.mapDocument` implements the same rule.
@Suite("Cloud savedAt rule")
struct CloudSavedAtRuleTests {
    private func document(_ extra: [String: Any] = [:]) -> [String: Any] {
        var data: [String: Any] = ["id": "b1", "createdAt": Int64(1_700_000_000_000)]
        for (key, value) in extra { data[key] = value }
        return data
    }

    @Test("A document without savedAt reads as unset, not createdAt")
    func missingFieldStaysZero() throws {
        let bookmark = try #require(CloudBookmarkMapping.bookmark(fromFields: document(), userId: "u"))
        #expect(bookmark.savedAt == 0)
        #expect(bookmark.createdAt == 1_700_000_000_000)
        // Display still falls back to createdAt through addedAt.
        #expect(bookmark.addedAt == 1_700_000_000_000)
    }

    @Test("An explicit zero stays zero")
    func explicitZeroStaysZero() throws {
        let bookmark = try #require(CloudBookmarkMapping.bookmark(fromFields: document(["savedAt": Int64(0)]), userId: "u"))
        #expect(bookmark.savedAt == 0)
    }

    @Test("A stored savedAt is read back, whatever numeric type Firestore hands over")
    func storedValueRoundTrips() throws {
        for value in [Int64(1_650_000_000_000), Int(1_650_000_000_000), Double(1_650_000_000_000), NSNumber(value: 1_650_000_000_000)] as [Any] {
            let bookmark = try #require(CloudBookmarkMapping.bookmark(fromFields: document(["savedAt": value]), userId: "u"))
            #expect(bookmark.savedAt == 1_650_000_000_000)
            #expect(bookmark.addedAt == 1_650_000_000_000)
        }
    }

    @Test("A non-numeric savedAt is treated as missing")
    func garbageIsMissing() throws {
        let bookmark = try #require(CloudBookmarkMapping.bookmark(fromFields: document(["savedAt": "yesterday"]), userId: "u"))
        #expect(bookmark.savedAt == 0)
    }

    @Test("A document without an id is dropped")
    func missingIdIsDropped() {
        #expect(CloudBookmarkMapping.bookmark(fromFields: ["createdAt": Int64(1)], userId: "u") == nil)
    }
}
