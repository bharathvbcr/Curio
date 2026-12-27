import Foundation
import Testing
@testable import Curio

/// Cloud-pull reconciliation. The push payload omits several fields by design (body text,
/// author/alt-text, ...), so a pulled document is routinely blank where the local row is rich;
/// local content must never be erased by it. Port of Android `CloudPullMergeHardeningTest`.
@Suite("Cloud pull merge", .serialized)
struct CloudPullMergeTests {

    private func local(
        _ id: String = "b1", text: String = "local body", title: String? = nil, url: String? = nil,
        summary: String? = nil, sourceExtra: String? = nil, entities: String? = nil,
        deepSummary: String? = nil, isDeepAnalyzed: Bool = false, referenceCount: Int = 1,
        isFavorite: Bool = false, isSavedForLater: Bool = false, authorName: String? = nil,
        authorUsername: String? = nil, imageAltText: String? = nil, savedAt: Int64 = 0,
        spaceId: String? = nil, notes: String? = nil, tags: [String] = []
    ) -> Bookmark {
        Bookmark(
            id: id, text: text, createdAt: 100, userId: "u1", title: title, url: url, summary: summary,
            tags: tags, sourceExtra: sourceExtra, referenceCount: referenceCount, entities: entities,
            isDeepAnalyzed: isDeepAnalyzed, deepSummary: deepSummary, isFavorite: isFavorite,
            isSavedForLater: isSavedForLater, authorName: authorName, authorUsername: authorUsername,
            imageAltText: imageAltText, spaceId: spaceId, notes: notes, savedAt: savedAt
        )
    }

    private func merge(local: Bookmark, cloud: Bookmark) -> Bookmark {
        let out = BookmarkRepositoryImpl.mergeCloudPull(existingById: [local.id: local], fresh: [cloud], userId: "u1")
        #expect(out.count == 1)
        return out[0]
    }

    // MARK: blank cloud never erases local content

    @Test func blankCloudTextDoesNotEraseLocalBody() {
        let merged = merge(local: local(text: "precious manual note"), cloud: local(text: ""))
        #expect(merged.text == "precious manual note")
    }

    @Test func whitespaceOnlyCloudTextIsBlank() {
        let merged = merge(local: local(text: "keep me"), cloud: local(text: "  \n\t "))
        #expect(merged.text == "keep me")
    }

    @Test func blankCloudFieldsDoNotEraseLocalEnrichment() {
        let rich = local(
            summary: "sum", sourceExtra: "{\"stars\":9}", entities: "{\"models\":[]}",
            deepSummary: "deep", authorName: "Ada", authorUsername: "ada", imageAltText: "a cat"
        )
        let merged = merge(local: rich, cloud: local(text: "", sourceExtra: "", deepSummary: "  "))
        #expect(merged.sourceExtra == "{\"stars\":9}")
        #expect(merged.deepSummary == "deep")
        #expect(merged.entities == "{\"models\":[]}")
        #expect(merged.authorName == "Ada")
        #expect(merged.authorUsername == "ada")
        #expect(merged.imageAltText == "a cat")
        #expect(merged.summary == "sum")
    }

    @Test func nonBlankLocalContentWinsOverNonBlankCloud() {
        let merged = merge(
            local: local(text: "edited here", deepSummary: "mine"),
            cloud: local(text: "older cloud body", deepSummary: "theirs")
        )
        #expect(merged.text == "edited here")
        #expect(merged.deepSummary == "mine")
    }

    @Test func cloudFillsGapsLocalLacks() {
        let merged = merge(
            local: local(text: "", title: nil, url: nil, sourceExtra: nil, authorName: nil),
            cloud: local(text: "cloud body", title: "T", url: "https://x.ai", sourceExtra: "{}", authorName: "Bob")
        )
        #expect(merged.text == "cloud body")
        #expect(merged.title == "T")
        #expect(merged.url == "https://x.ai")
        #expect(merged.sourceExtra == "{}")
        #expect(merged.authorName == "Bob")
    }

    @Test func localTagsWinWhenPresentCloudFillsWhenEmpty() {
        #expect(merge(local: local(tags: ["a"]), cloud: local(tags: ["b", "c"])).tags == ["a"])
        #expect(merge(local: local(tags: []), cloud: local(tags: ["b", "c"])).tags == ["b", "c"])
    }

    // MARK: flags and counters

    @Test func isDeepAnalyzedIsMonotonic() {
        #expect(merge(local: local(isDeepAnalyzed: true), cloud: local(isDeepAnalyzed: false)).isDeepAnalyzed)
        #expect(merge(local: local(isDeepAnalyzed: false), cloud: local(isDeepAnalyzed: true)).isDeepAnalyzed)
    }

    @Test func referenceCountTakesTheMax() {
        #expect(merge(local: local(referenceCount: 5), cloud: local(referenceCount: 1)).referenceCount == 5)
        #expect(merge(local: local(referenceCount: 1), cloud: local(referenceCount: 4)).referenceCount == 4)
    }

    @Test func localUnfavouriteBeatsStaleCloudFavourite() {
        let merged = merge(local: local(isFavorite: false), cloud: local(isFavorite: true))
        #expect(merged.isFavorite == false)
    }

    @Test func localUnsaveForLaterBeatsStaleCloudFlag() {
        let merged = merge(local: local(isSavedForLater: false), cloud: local(isSavedForLater: true))
        #expect(merged.isSavedForLater == false)
    }

    @Test func localFlagsSurviveAnUnflaggedCloudCopy() {
        let merged = merge(local: local(isFavorite: true, isSavedForLater: true), cloud: local())
        #expect(merged.isFavorite)
        #expect(merged.isSavedForLater)
    }

    @Test func localOnlyFieldsAreAlwaysPreserved() {
        let merged = merge(local: local(spaceId: "space_9", notes: "mine"), cloud: local())
        #expect(merged.spaceId == "space_9")
        #expect(merged.notes == "mine")
    }

    /// Intentional deviation from Android, which copies the cloud `createdAt`: `createdAt` is also
    /// the manual-reorder key, a pulled document without the field defaults it to "now", and a
    /// failed mirror leaves the cloud value stale. Local wins, like every other local-curation field.
    @Test func localCreatedAtWinsOverTheCloudValue() {
        let localRow = Bookmark(id: "b1", text: "body", createdAt: 500, userId: "u1")
        let cloudRow = Bookmark(id: "b1", text: "body", createdAt: 9_999_999_999_999, userId: "u1")
        #expect(merge(local: localRow, cloud: cloudRow).createdAt == 500)
    }

    @Test func savedAtNeverOverwritesNonZeroLocalWithCloudValue() {
        #expect(merge(local: local(savedAt: 500), cloud: local(savedAt: 0)).savedAt == 500)
        #expect(merge(local: local(savedAt: 500), cloud: local(savedAt: 900)).savedAt == 500)
        #expect(merge(local: local(savedAt: 0), cloud: local(savedAt: 900)).savedAt == 900)
    }

    // MARK: cloud-only rows

    @Test func contentLessCloudOnlyRowIsDropped() {
        let out = BookmarkRepositoryImpl.mergeCloudPull(
            existingById: [:], fresh: [local("zombie", text: "")], userId: "u1"
        )
        #expect(out.isEmpty)
    }

    @Test func whitespaceOnlyCloudOnlyRowIsDropped() {
        let out = BookmarkRepositoryImpl.mergeCloudPull(
            existingById: [:], fresh: [local("ws", text: "  ", title: " ", url: "\n")], userId: "u1"
        )
        #expect(out.isEmpty)
    }

    @Test func cloudOnlyRowWithTextTitleOrUrlSurvives() {
        let out = BookmarkRepositoryImpl.mergeCloudPull(
            existingById: [:],
            fresh: [local("t", text: "body"), local("ti", text: "", title: "A"), local("u", text: "", url: "https://x.ai")],
            userId: "u1"
        )
        #expect(out.map(\.id).sorted() == ["t", "ti", "u"])
    }

    @Test func emptyPullIsEmpty() {
        #expect(BookmarkRepositoryImpl.mergeCloudPull(existingById: [:], fresh: [], userId: "u1").isEmpty)
    }

    // MARK: createdAt rule: a non-zero local post time wins, the cloud only fills a zero one

    private func withCreatedAt(_ createdAt: Int64, id: String = "b1") -> Bookmark {
        Bookmark(id: id, text: "t", createdAt: createdAt, userId: "u1")
    }

    @Test func aNonZeroLocalCreatedAtIsKeptOverTheCloudsDifferentOne() {
        let merged = merge(local: withCreatedAt(1_000), cloud: withCreatedAt(9_000))
        #expect(merged.createdAt == 1_000)
    }

    @Test func aZeroLocalCreatedAtIsFilledFromTheCloud() {
        let merged = merge(local: withCreatedAt(0), cloud: withCreatedAt(9_000))
        #expect(merged.createdAt == 9_000)
    }

    @Test func aZeroCloudCreatedAtNeverErasesALocalOne() {
        #expect(merge(local: withCreatedAt(1_000), cloud: withCreatedAt(0)).createdAt == 1_000)
        #expect(merge(local: withCreatedAt(0), cloud: withCreatedAt(0)).createdAt == 0)
    }

    // MARK: end to end through syncBookmarks

    @Test func syncDoesNotBlankLocalBodyOrDropFlagsAndSkipsZombieRows() async throws {
        let cloudRow = local("m1", text: "", sourceExtra: nil, savedAt: 0)
        let zombie = local("zombie", text: "")
        let fixture = try RepoFixture(mirror: SpyCloudMirror(pull: [cloudRow, zombie]), signedInAs: "u1")
        try await fixture.store.insertBookmarks([
            local("m1", text: "my manual note", deepSummary: "deep", isFavorite: true, savedAt: 777)
        ])

        try await fixture.repo.syncBookmarks(userId: "u1", fetchNextPage: false)

        let rows = await fixture.store.getBookmarksByUserDirect(userId: "u1")
        #expect(rows.map(\.id) == ["m1"])
        let row = try #require(rows.first)
        #expect(row.text == "my manual note")
        #expect(row.deepSummary == "deep")
        #expect(row.isFavorite)
        #expect(row.savedAt == 777)
    }
}
