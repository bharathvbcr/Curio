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

    /// Port of Android's `looksLikeJsonArray` gate: `encode` only ever writes `["…` or `[]`, so a
    /// value that opens that way is JSON; if it then fails to parse it is a truncated or corrupt
    /// write and decodes to empty rather than turning JSON debris into CSV tags. (Swift parses
    /// strictly, so the two near-miss shapes with a non-string element or a trailing comma are
    /// corrupt here too; Android's lenient `org.json` would salvage them.)
    @Test(arguments: [
        #"["a""#,
        #"["a"]x"#,
        #"["a",1]"#,
        #"["a","#,
        #"["a",]"#,
        #"["a","b"#,
        #"["a"] trailing"#,
        #"["broken"#,
        "[  \"a",
    ])
    func jsonShapedButUnparseableValuesDecodeToEmptyNotCsvDebris(raw: String) {
        #expect(TagCodec.decode(raw).isEmpty, "\(raw) is a corrupt JSON write, not CSV tags")
    }

    @Test(arguments: [
        ("[WIP],x", ["[WIP]", "x"]),
        ("[a],[b]", ["[a]", "[b]"]),
        ("[draft,x", ["[draft", "x"]),
        ("[]", []),
        (#"[""]"#, []),
        (#"["a\",b"]"#, [#"a",b"#]),
        ("[1,2]", ["[1", "2]"]),
        ("[null]", ["[null]"]),
        ("[2024] review,paper", ["[2024] review", "paper"]),
        (#"  ["a, b","c"]  "#, ["a, b", "c"]),
        (#"[ "a" ]"#, ["a"]),
        (#"["a,]","b"]"#, ["a,]", "b"]),
    ] as [(String, [String])])
    func jsonGateTable(raw: String, expected: [String]) {
        #expect(TagCodec.decode(raw) == expected)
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
