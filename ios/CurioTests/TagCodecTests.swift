import Foundation
import Testing
@testable import Curio

/// `tags` column encoding. CSV silently corrupts any tag that contains a comma (LLM analyzers emit
/// such tags regularly); the canonical encoding is a JSON array, and legacy CSV rows still decode.
/// Port of Android `TagCodecTest`, minus its bug of reading a legacy CSV that starts with `[` as empty.
@Suite("TagCodec")
struct TagCodecTests {

    @Test func tagsContainingCommasRoundTrip() throws {
        let tags = ["ml, transformers", "ai"]
        let encoded = try #require(TagCodec.encode(tags))
        #expect(TagCodec.decode(encoded) == ["ml, transformers", "ai"])
        #expect(TagCodec.decode(encoded).count == 2)
    }

    @Test func encodesAsAJsonArrayOfTrimmedNonBlankTags() {
        #expect(TagCodec.encode(["", " a ", "  ", "b"]) == #"["a","b"]"#)
    }

    @Test func effectivelyEmptyListEncodesToNilSoTheColumnStaysUnset() {
        #expect(TagCodec.encode([]) == nil)
        #expect(TagCodec.encode(["   ", ""]) == nil)
    }

    @Test func nilAndBlankDecodeToEmpty() {
        #expect(TagCodec.decode(nil).isEmpty)
        #expect(TagCodec.decode("").isEmpty)
        #expect(TagCodec.decode("   \n").isEmpty)
    }

    @Test func legacyCsvStillDecodes() {
        #expect(TagCodec.decode("a,b") == ["a", "b"])
        #expect(TagCodec.decode("ml,ai") == ["ml", "ai"])
        #expect(TagCodec.decode(" a , b c ,, d ") == ["a", "b c", "d"])
    }

    @Test func legacyCsvStartingWithABracketIsNotLostAsEmpty() {
        #expect(TagCodec.decode("[WIP],x") == ["[WIP]", "x"])
        #expect(TagCodec.decode("[WIP]") == ["[WIP]"])
        #expect(TagCodec.decode("[1]") == ["[1]"], "a bracketed number is a tag, not a JSON number array")
        #expect(TagCodec.decode("[broken") == ["[broken"])
    }

    @Test func jsonWithBlankAndWhitespaceElementsIsCleaned() {
        #expect(TagCodec.decode(#"["a"," ","b ",""]"#) == ["a", "b"])
    }

    @Test func tagsWithQuotesBackslashesAndUnicodeRoundTrip() throws {
        let tags = [#"say "hi""#, #"back\slash"#, "émoji 🚀", "a/b"]
        let encoded = try #require(TagCodec.encode(tags))
        #expect(TagCodec.decode(encoded) == tags)
    }

    @Test func aTagThatLooksLikeJsonSurvivesInsideAnArray() throws {
        let tags = ["[x]", #"["nested"]"#]
        let encoded = try #require(TagCodec.encode(tags))
        #expect(TagCodec.decode(encoded) == tags)
    }

    @Test func largeListsRoundTrip() throws {
        let tags = (0..<5_000).map { "tag, \($0)" }
        let encoded = try #require(TagCodec.encode(tags))
        #expect(TagCodec.decode(encoded) == tags)
    }

    @Test func analysisTagsWithCommasSurviveTheRepositoryWrite() async throws {
        let fx = try RepoFixture()
        try await fx.store.insertBookmarks([Bookmark(id: "1", text: "t", createdAt: 1, userId: "u")])

        await fx.repo.updateAnalysisAndTags(
            id: "1", summary: "s", category: nil, tags: ["ml, transformers", " ai "], entities: nil
        )

        #expect(await fx.store.getBookmarkById(id: "1")?.tags == ["ml, transformers", "ai"])
    }

    @Test func rowsRoundTripThroughTheSwiftDataModelMapper() throws {
        let b = Bookmark(id: "1", text: "t", createdAt: 1, userId: "u", tags: ["ml, transformers", "ai"])
        let model = BookmarkModel.from(b)
        #expect(model.toDomain().tags == ["ml, transformers", "ai"])
        model.tags = "legacy,csv"
        #expect(model.toDomain().tags == ["legacy", "csv"])
    }
}
