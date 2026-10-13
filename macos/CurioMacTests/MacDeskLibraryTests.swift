import Foundation
import Testing
@testable import Curio

@Suite struct MacDeskLibraryTests {
    @Test func newestBookmarksComeFirstAndTiesBreakById() {
        let items = [
            mark(id: "b", createdAt: 20),
            mark(id: "c", createdAt: 10),
            mark(id: "a", createdAt: 20)
        ]
        let visible = MacDeskLibrary.visible(items, scope: .library, query: "  ")
        #expect(visible.map(\.id) == ["a", "b", "c"])
    }

    /// X returns most-recently-bookmarked first. `old` was posted years ago but is first on the
    /// page, so Date Added must list it ahead of `new`. Today's sort uses the posting time in
    /// `createdAt`, so this fails until `savedAt` drives the order.
    @Test func dateAddedFollowsXBookmarkOrderNotPostingTime() {
        let oldTweet = mark(id: "old", createdAt: 1_000, savedAt: 0)
        let newTweet = mark(id: "new", createdAt: 1_700_000_000_000, savedAt: 0)
        let assigned = SavedAtAssigner.assign(
            orderedIds: ["old", "new"],
            existingSavedAt: [:],
            now: 5_000_000_000_000,
            loadingOlder: false
        )
        let stamped = [oldTweet, newTweet].map { $0.withSavedAt(assigned[$0.id] ?? 0) }
        let visible = MacDeskLibrary.visible(
            stamped, scope: .library, query: "", sort: .added, direction: .descending
        )
        #expect(visible.map(\.id) == ["old", "new"])
        #expect(stamped.first { $0.id == "old" }!.savedAt > stamped.first { $0.id == "new" }!.savedAt)
    }

    /// `year` is the post date; the `Saved …` note is the date the user bookmarked it
    /// (`savedAt`, else `createdAt`), as Android's `addedAt`.
    @Test func bibtexNoteIsTheSaveDateAndYearIsThePostDate() throws {
        let posted: Int64 = 1_546_300_800_000   // 2019-01-01
        let saved: Int64 = 1_735_689_600_000    // 2025-01-01
        let stamped = mark(id: "s", createdAt: posted, savedAt: saved, url: "https://example.com/a")
        let entry = try #require(MacDeskLibrary.bibtexCitation(stamped))
        #expect(entry.contains("year         = {2019}"))
        #expect(entry.contains("note         = {Saved 2025-01-01}"))

        let unstamped = mark(id: "u", createdAt: posted, savedAt: 0, url: "https://example.com/b")
        let fallback = try #require(MacDeskLibrary.bibtexCitation(unstamped))
        #expect(fallback.contains("note         = {Saved 2019-01-01}"))
    }

    @Test func scopesComposeWithSearch() {
        let items = [
            mark(id: "star", text: "transformers", favorite: true, authorUsername: "ada"),
            mark(id: "later", text: "transformers", later: true),
            mark(id: "loose", text: "other", spaceId: nil),
            mark(id: "filed", text: "transformers", spaceId: "lab"),
            mark(id: "paper", text: "x", url: "https://example.com/papers", sourceTitle: "Attention")
        ]
        #expect(MacDeskLibrary.visible(items, scope: .favorites, query: "transformers").map(\.id) == ["star"])
        #expect(MacDeskLibrary.visible(items, scope: .later, query: "").map(\.id) == ["later"])
        #expect(MacDeskLibrary.visible(items, scope: .unfiled, query: "other").map(\.id) == ["loose"])
        #expect(MacDeskLibrary.visible(items, scope: .space("lab"), query: "nope").isEmpty)
        #expect(MacDeskLibrary.visible(items, scope: .library, query: "ada").map(\.id) == ["star"])
        #expect(MacDeskLibrary.visible(items, scope: .library, query: "example.com").map(\.id) == ["paper"])
        #expect(MacDeskLibrary.visible(items, scope: .library, query: "attention").map(\.id) == ["paper"])
        #expect(MacDeskLibrary.count(items, scope: .favorites) == 1)
        #expect(MacDeskLibrary.count(items, scope: .space("lab")) == 1)
    }

    @Test func titlesFallThroughAndTruncateTheFirstLine() {
        #expect(MacDeskLibrary.title(mark(id: "1", title: "  ")) == "body")
        #expect(MacDeskLibrary.title(mark(id: "1", text: "   ", title: "  ", sourceTitle: " Paper ")) == "Paper")
        #expect(MacDeskLibrary.title(mark(id: "1", text: "  \n")) == "Untitled")
        let long = String(repeating: "a", count: 90)
        #expect(MacDeskLibrary.title(mark(id: "1", text: long)) == String(repeating: "a", count: 80) + "…")
        #expect(MacDeskLibrary.excerpt(mark(id: "1", text: "Headline\n\nThe rest of it.", title: nil)) == "The rest of it.")
        #expect(MacDeskLibrary.excerpt(mark(id: "1", text: "Full body", title: "Named", summary: " Short ")) == "Short")
    }

    @Test func linksHostsAndBylines() {
        let web = mark(id: "99", url: "https://www.Example.com/a", authorName: "Ada Lovelace", authorUsername: "ada")
        #expect(MacDeskLibrary.host(web) == "example.com")
        #expect(MacDeskLibrary.link(web) == "https://www.Example.com/a")
        #expect(MacDeskLibrary.byline(web) == "Ada Lovelace · @ada")
        #expect(MacDeskLibrary.byline(mark(id: "same", authorName: "Ada", authorUsername: "ada")) == "Ada")
        let post = mark(id: "99", text: "hi", authorUsername: "@Ada")
        #expect(MacDeskLibrary.link(post) == "https://x.com/Ada/status/99")
        #expect(MacDeskLibrary.host(post) == "x.com")
        #expect(MacDeskLibrary.symbol(for: mark(id: "g", sourceType: .GITHUB)) == "chevron.left.forwardslash.chevron.right")
        #expect(MacDeskLibrary.symbol(for: mark(id: "plain", text: "note")) == "bookmark")
        #expect(MacDeskLibrary.shareText(web).contains("https://www.Example.com/a"))
    }

    @Test func spacesPinThenSortThenName() {
        let spaces = [
            space(id: "c", name: "zeta"),
            space(id: "b", name: "alpha", sort: 2),
            space(id: "a", name: "Alpha", pinned: true, sort: 9),
            space(id: "d", name: "alpha", sort: 2)
        ]
        #expect(MacDeskLibrary.orderedSpaces(spaces).map(\.id) == ["a", "c", "b", "d"])
        #expect(MacDeskLibrary.scopeTitle(.space("missing"), spaces: spaces) == "Space")
        #expect(MacDeskLibrary.scopePhrase(.library, spaces: spaces) == "the library")
        #expect(MacDeskLibrary.librarySummary(bookmarks: [mark(id: "1")], spaces: spaces) == "1 bookmark · 0 starred · 0 to read · 4 spaces")
    }

    @Test func researchPresentationReadsTheBriefAndHidesIdPayloads() {
        let brief = ResearchBrief(
            answer: " Yes ",
            claimBookmarkIds: ["a"],
            caveats: "Small sample",
            readingList: [" Read a "],
            citationURLs: ["https://example.com"],
            tier: "local"
        )
        let shown = DeskResearchPresentation.from(ok: true, code: nil, payload: brief.jsonText())
        #expect(shown.answer == "Yes")
        #expect(shown.caveats == "Small sample")
        #expect(shown.readingList == ["Read a"])
        #expect(shown.failure == nil)
        #expect(shown.hasBody)

        let missing = DeskResearchPresentation.from(ok: false, code: AgentFailure.keyMissing.rawValue, payload: "")
        #expect(missing.failure == "Add an xAI key to research on the web.")
        let blob = DeskResearchPresentation.from(ok: false, code: "nope", payload: "[\"a\"]")
        #expect(blob.failure == "Research could not finish.")
        let prose = DeskResearchPresentation.from(ok: false, code: nil, payload: " model down ")
        #expect(prose.failure == "model down")
    }

    /// `source:post` is tweets only. A bookmark with no source type stays out of that chip
    /// and still counts as unresolved when it has a link.
    @Test func sourcePostMatchesTweetsOnly() {
        let tweet = mark(id: "tweet", text: "a post", sourceType: .TWEET, authorUsername: "ada")
        let paper = mark(id: "paper", text: "a paper", url: "https://arxiv.org/abs/2401.00001", sourceType: .ARXIV)
        let clip = mark(id: "clip", text: "a clip", url: "https://example.com/clip")
        let rows = [tweet, paper, clip]

        #expect(clip.sourceType == nil)
        #expect(MacDeskLibrary.link(clip)?.hasPrefix("https://") == true)

        let post = DeskQuery.parse("source:post")
        #expect(rows.filter { post.matches($0, spaces: []) }.map(\.id) == ["tweet"])

        let empty = DeskQuery.parse("")
        #expect(rows.allSatisfy { empty.matches($0, spaces: []) })

        let arxiv = DeskQuery.parse("source:arxiv")
        #expect(rows.filter { arxiv.matches($0, spaces: []) }.map(\.id) == ["paper"])

        let all = MacDeskLibrary.healthCounts(bookmarks: rows, duplicateGroups: 0, embeddedIds: [])
        let withoutClip = MacDeskLibrary.healthCounts(bookmarks: [tweet, paper], duplicateGroups: 0, embeddedIds: [])
        #expect(all.unresolved == 1)
        #expect(withoutClip.unresolved == 0)
    }

    /// `source:` values are lowercased. Uppercase still means tweets, not every row whose text says post.
    @Test func sourcePostCaseStillSelectsTweetsOnly() {
        let tweet = mark(id: "tweet", text: "snow", sourceType: .TWEET)
        let clip = mark(id: "clip", text: "POST", url: "https://example.com/clip")
        let rows = [clip, tweet]
        for raw in ["source:POST", "source:Post"] {
            let parsed = DeskQuery.parse(raw)
            #expect(parsed.sources == Set(["post"]))
            #expect(parsed.freeText.isEmpty)
            #expect(queryIds(rows, raw) == ["tweet"])
        }
    }

    /// Leftover words stay free text. Starred composes with the source token; a starred clip is still out.
    @Test func sourcePostKeepsLeftoverWordsAndStarredFlag() {
        let hit = mark(id: "hit", text: "雪 leftover words", sourceType: .TWEET, favorite: true)
        let miss = mark(id: "miss", text: "unrelated tweet", sourceType: .TWEET, favorite: true)
        let decoy = mark(id: "decoy", text: "leftover words", url: "https://example.com/decoy", favorite: true)
        let plain = mark(id: "plain", text: "leftover words", sourceType: .TWEET)

        let words = DeskQuery.parse("source:post leftover words")
        #expect(words.sources == Set(["post"]))
        #expect(words.freeText == "leftover words")
        #expect(queryIds([hit, miss, decoy, plain], "source:post leftover words") == ["hit", "plain"])

        let starred = DeskQuery.parse("is:starred source:post")
        #expect(starred.starred)
        #expect(starred.sources == Set(["post"]))
        #expect(starred.freeText.isEmpty)
        #expect(queryIds([hit, miss, decoy, plain], "is:starred source:post") == ["hit", "miss"])
    }

    /// A tweet with no stored URL still matches. A nil-source row with no link is not unresolved:
    /// the id is not all digits, so `link` does not synthesize an x.com status URL.
    @Test func sourcePostIncludesTweetWithoutUrlAndSkipsBareNote() {
        let tweet = mark(id: "tweet-nil", text: "no stored url", sourceType: .TWEET)
        let numeric = mark(id: "1001", text: "numeric id", sourceType: .TWEET)
        let note = mark(id: "bare-note", text: "just a note")
        #expect(tweet.url == nil)
        #expect(numeric.url == nil)
        #expect(note.url == nil)
        #expect(note.sourceType == nil)
        #expect(MacDeskLibrary.link(tweet) == nil)
        #expect(MacDeskLibrary.link(note) == nil)
        #expect(MacDeskLibrary.link(numeric) == "https://x.com/i/web/status/1001")
        #expect(queryIds([note, tweet, numeric], "source:post") == ["1001", "tweet-nil"])
        let health = MacDeskLibrary.healthCounts(bookmarks: [tweet, numeric, note], duplicateGroups: 0, embeddedIds: [])
        #expect(health.unresolved == 0)
        #expect(DeskQuery.parse("").matches(note, spaces: []))
    }

    /// `link` returns a stored http URL unchanged. `source:post` still excludes that nil-source row.
    @Test func sourcePostExcludesNilSourceHttpUrl() {
        let http = mark(id: "http-clip", text: "plain http", url: "http://example.com/clip")
        let https = mark(id: "https-clip", text: "plain https", url: "https://example.com/clip")
        let tweet = mark(id: "tweet", text: "snow", sourceType: .TWEET)
        #expect(MacDeskLibrary.link(http) == "http://example.com/clip")
        #expect(MacDeskLibrary.link(https) == "https://example.com/clip")
        #expect(queryIds([https, http, tweet], "source:post") == ["tweet"])
        let httpHealth = MacDeskLibrary.healthCounts(bookmarks: [http], duplicateGroups: 0, embeddedIds: [])
        #expect(httpHealth.unresolved == 1)
    }

    @Test func sourcePostOmitsGithubDoiAndHuggingFace() {
        let tweet = mark(id: "tweet", text: "snow", sourceType: .TWEET)
        let github = mark(id: "gh", text: "post", url: "https://github.com/org/repo", sourceType: .GITHUB)
        let doi = mark(id: "doi", text: "post", url: "https://doi.org/10.1000/xyz", sourceType: .DOI)
        let hugging = mark(id: "hf", text: "post", url: "https://huggingface.co/org/model", sourceType: .HUGGING_FACE)
        #expect(queryIds([github, doi, hugging, tweet], "source:post") == ["tweet"])
    }

    /// Two `source:` tokens both parse. The nil-source clip is in neither filter.
    @Test func sourcePostCombinedWithArxivExcludesTheClip() {
        let clip = mark(id: "clip", text: "a clip", url: "https://example.com/clip")
        let tweet = mark(id: "tweet", text: "a tweet", sourceType: .TWEET)
        let paper = mark(id: "paper", text: "a paper", url: "https://arxiv.org/abs/2401.00001", sourceType: .ARXIV)
        let rows = [clip, tweet, paper]
        for raw in ["source:post source:arxiv", "source:ARXIV source:POST"] {
            let parsed = DeskQuery.parse(raw)
            #expect(parsed.sources == Set(["arxiv", "post"]))
            #expect(parsed.freeText.isEmpty)
            let hit = rows.filter { parsed.matches($0, spaces: []) }.map(\.id)
            #expect(!hit.contains("clip"))
        }
        #expect(queryIds(rows, "source:post") == ["tweet"])
        #expect(queryIds(rows, "source:arxiv") == ["paper"])
        #expect(!queryIds(rows, "source:post").contains("clip"))
        #expect(!queryIds(rows, "source:arxiv").contains("clip"))
    }

    /// The bare word `post` is text, not a source chip. A clip that says post stays; a tweet that does not, goes.
    @Test func plainPostDoesNotFilterToTweets() {
        let clip = mark(id: "word-clip", text: "post", url: "https://example.com/word")
        let github = mark(id: "gh", text: "post", url: "https://github.com/org/repo", sourceType: .GITHUB)
        let quiet = mark(id: "quiet-tweet", text: "snow", sourceType: .TWEET)
        let parsed = DeskQuery.parse("post")
        #expect(parsed.sources.isEmpty)
        #expect(parsed.freeText == "post")
        #expect(queryIds([quiet, github, clip], "post") == ["gh", "word-clip"])
    }

    @Test func sourcePostKeepsUnicodeTweetAndDropsUnicodeHost() {
        let tweet = mark(id: "uni-tweet", text: "雪 café — naïve", sourceType: .TWEET)
        let url = "https://bücher.example/雪"
        let clip = mark(id: "uni-clip", text: "ユニコード", url: url)
        #expect(MacDeskLibrary.link(clip) == url)
        #expect(queryIds([clip, tweet], "source:post") == ["uni-tweet"])
        let health = MacDeskLibrary.healthCounts(bookmarks: [clip], duplicateGroups: 0, embeddedIds: [])
        #expect(health.unresolved == 1)
    }

    /// `source:` with an empty value stays text. A trailing space after `source:post` does not change the token.
    @Test func emptySourceTokenIsTextAndTrailingSpaceStillMatchesTweets() {
        let clip = mark(id: "clip", text: "source:", url: "https://example.com/s")
        let tweet = mark(id: "tweet", text: "other", sourceType: .TWEET)
        let other = mark(id: "other-tweet", text: "second", sourceType: .TWEET)
        let empty = DeskQuery.parse("source:")
        #expect(empty.sources.isEmpty)
        #expect(empty.freeText == "source:")
        #expect(empty.matches(tweet, spaces: []))
        #expect(empty.matches(clip, spaces: []))
        #expect(queryIds([tweet, clip], "source:") == ["clip"])

        let spaced = DeskQuery.parse("source:post ")
        #expect(spaced.sources == Set(["post"]))
        #expect(spaced.freeText.isEmpty)
        #expect(queryIds([other, clip, tweet], "source:post ") == ["other-tweet", "tweet"])
    }

    @Test func sourcePostReturnsBothTweetsBesideOneClip() {
        let first = mark(id: "tweet-b", text: "later", sourceType: .TWEET)
        let second = mark(id: "tweet-a", text: "earlier", sourceType: .TWEET)
        let clip = mark(id: "clip", text: "not a tweet", url: "https://example.com/clip")
        #expect(queryIds([first, clip, second], "source:post") == ["tweet-a", "tweet-b"])
    }
}

private func queryIds(_ rows: [Bookmark], _ query: String) -> [String] {
    rows.filter { MacDeskLibrary.matchesQuery($0, query: query) }.map(\.id).sorted()
}

private func mark(
    id: String,
    text: String = "body",
    createdAt: Int64 = 0,
    savedAt: Int64 = 0,
    title: String? = nil,
    url: String? = nil,
    summary: String? = nil,
    sourceTitle: String? = nil,
    sourceType: SourceType? = nil,
    favorite: Bool = false,
    later: Bool = false,
    authorName: String? = nil,
    authorUsername: String? = nil,
    spaceId: String? = nil
) -> Bookmark {
    Bookmark(
        id: id,
        text: text,
        createdAt: createdAt,
        userId: "u",
        title: title,
        url: url,
        summary: summary,
        sourceType: sourceType,
        sourceTitle: sourceTitle,
        isFavorite: favorite,
        isSavedForLater: later,
        authorName: authorName,
        authorUsername: authorUsername,
        spaceId: spaceId,
        savedAt: savedAt
    )
}

private func space(id: String, name: String, pinned: Bool = false, sort: Int = 0) -> Space {
    Space(
        id: id,
        userId: "u",
        name: name,
        color: 0,
        icon: "folder",
        createdAt: 0,
        isPinned: pinned,
        sortIndex: sort
    )
}
