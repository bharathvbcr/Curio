import Foundation
import Testing
@testable import Curio

/// Cloud-pull document mapping. Port of Android `FirebaseSyncManager.bookmarkFromFields`
/// (`FirebaseSyncManager.kt:34-91`): the owner filter (D6) and `TagCodec` tag decoding (D14).
@Suite("Cloud bookmark mapping")
struct CloudBookmarkMappingTests {
    private func document(_ extra: [String: Any] = [:]) -> [String: Any] {
        var data: [String: Any] = ["id": "b1", "createdAt": Int64(1_700_000_000_000)]
        for (key, value) in extra { data[key] = value }
        return data
    }

    private func map(_ extra: [String: Any] = [:], as user: String = "me") -> Bookmark? {
        CloudBookmarkMapping.bookmark(fromFields: document(extra), userId: user)
    }

    // MARK: D6 owner filter

    @Test func aDocumentOwnedByAnotherXAccountIsDropped() {
        #expect(map(["userId": "someone-else"]) == nil)
        #expect(map(["userId": "ME"]) == nil, "ids are compared exactly")
    }

    @Test func aDocumentOwnedByTheSignedInUserIsKeptAndStampedWithThem() {
        let bookmark = map(["userId": "me"])
        #expect(bookmark?.id == "b1")
        #expect(bookmark?.userId == "me")
    }

    @Test func aMissingNullOrBlankOwnerIsAccepted() {
        #expect(map() != nil)
        #expect(map(["userId": NSNull()]) != nil)
        #expect(map(["userId": ""]) != nil)
        #expect(map(["userId": " \t\n"]) != nil)
    }

    @Test func aNonStringOwnerFailsClosed() {
        #expect(map(["userId": 42]) == nil)
        #expect(map(["userId": true]) == nil)
        #expect(map(["userId": ["me"]]) == nil)
    }

    @Test func theOwnerFilterRunsBeforeAnythingElseIsRead() {
        #expect(CloudBookmarkMapping.bookmark(fromFields: ["userId": "other"], userId: "me") == nil)
        #expect(CloudBookmarkMapping.bookmark(fromFields: ["id": "b1", "userId": "other", "text": "x"], userId: "me") == nil)
    }

    // MARK: D14 tags

    @Test func jsonArrayTagsKeepTheirCommas() {
        let bookmark = map(["tags": #"["ml, transformers","ai"]"#])
        #expect(bookmark?.tags == ["ml, transformers", "ai"])
    }

    @Test func legacyCsvTagsStillDecode() {
        #expect(map(["tags": " a , b c ,, d "])?.tags == ["a", "b c", "d"])
        #expect(map(["tags": "[WIP],x"])?.tags == ["[WIP]", "x"])
    }

    @Test func missingOrNonStringTagsAreEmpty() {
        #expect(map()?.tags == [])
        #expect(map(["tags": NSNull()])?.tags == [])
        #expect(map(["tags": 7])?.tags == [])
    }

    // MARK: fields that travel, and ones that do not

    @Test func pushedFieldsAreReadBackAndUnpushedAuthorFieldsAreNot() {
        let bookmark = map([
            "isFavorite": true, "isSavedForLater": true, "spaceId": "space_1", "sourceType": "ARXIV",
            "sourceId": "2401.00001", "title": "T", "url": "https://x.test", "savedAt": Int64(5),
            "authorName": "Ada", "authorUsername": "ada", "imageAltText": "cat",
        ])
        #expect(bookmark?.isFavorite == true)
        #expect(bookmark?.isSavedForLater == true)
        #expect(bookmark?.spaceId == "space_1")
        #expect(bookmark?.sourceType == .ARXIV)
        #expect(bookmark?.sourceId == "2401.00001")
        #expect(bookmark?.savedAt == 5)
        // Neither platform pushes author fields (buildMinimalMap), so neither reads them back.
        #expect(bookmark?.authorName == nil)
        #expect(bookmark?.authorUsername == nil)
        #expect(bookmark?.imageAltText == nil)
    }

    @Test func anUnknownSourceTypeIsDroppedNotCrashed() {
        #expect(map(["sourceType": "NOT_A_TYPE"])?.sourceType == nil)
    }
}
