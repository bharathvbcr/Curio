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
        #expect(shown.failureCode == nil)
        #expect(shown.recoveryAction == nil)
        #expect(shown.hasBody)

        let missing = DeskResearchPresentation.from(ok: false, code: AgentFailure.keyMissing.rawValue, payload: "")
        #expect(missing.failure == "Add an xAI key to research on the web.")
        #expect(missing.failureCode == .keyMissing)
        #expect(missing.recoveryAction == .configureXaiKey)
        let blob = DeskResearchPresentation.from(ok: false, code: "nope", payload: "[\"a\"]")
        #expect(blob.failure == "Research could not finish.")
        #expect(blob.failureCode == nil)
        #expect(blob.recoveryAction == nil)
        let prose = DeskResearchPresentation.from(ok: false, code: nil, payload: " model down ")
        #expect(prose.failure == "model down")
        #expect(prose.failureCode == nil)
        #expect(prose.recoveryAction == nil)
    }

    @Test func researchFailureCodePreservationAndRecoveryActionMappingCoverAllCases() {
        let expectedRecoveries: [AgentFailure: DeskResearchRecoveryAction] = [
            .keyMissing: .configureXaiKey,
            .embeddingModelMissing: .installEmbeddingModel,
            .indexEmpty: .indexLibrary,
            .privateMode: .enableLiveWebResearch
        ]

        for failure in AgentFailure.allCases {
            let presentation = DeskResearchPresentation.from(ok: false, code: failure.rawValue, payload: "")
            #expect(presentation.failure != nil, "Expected failure message for \(failure.rawValue)")
            #expect(presentation.failureCode == failure, "Expected failureCode to preserve \(failure.rawValue)")

            let expectedAction = expectedRecoveries[failure]
            #expect(presentation.recoveryAction == expectedAction, "Unexpected recovery action for \(failure.rawValue)")
            #expect(DeskResearchRecoveryAction.forFailure(failure) == expectedAction)

            if let action = expectedAction {
                #expect(!action.buttonTitle.isEmpty)
                #expect(!action.systemImage.isEmpty)
                #expect(!action.accessibilitySuffix.isEmpty)
                #expect(action.settingsTab == .research)
            }
        }

        #expect(DeskResearchRecoveryAction.forFailure(nil) == nil)
    }

    @Test func singlePassScopeCountsMatchesIndividualCountForEveryScopeAndSpace() {
        let items = [
            mark(id: "1", favorite: true, later: false, spaceId: "s1"),
            mark(id: "2", favorite: false, later: true, spaceId: "s1"),
            mark(id: "3", favorite: true, later: true, spaceId: "s2"),
            mark(id: "4", favorite: false, later: false, spaceId: nil),
            Bookmark(id: "5", text: "annotated", createdAt: 0, userId: "u", spaceId: nil, notes: "important note"),
            Bookmark(id: "6", text: "blank note", createdAt: 0, userId: "u", spaceId: "s2", notes: "   \n ")
        ]
        let counts = MacDeskLibrary.scopeCounts(items)
        for scope in DeskScope.sidebar {
            #expect(counts.count(for: scope) == MacDeskLibrary.count(items, scope: scope))
        }
        for sid in ["s1", "s2", "missing"] {
            #expect(counts.count(for: .space(sid)) == MacDeskLibrary.count(items, scope: .space(sid)))
        }
    }

    @Test func spacesByIdIndexMatchesLinearLookups() {
        let spaces = [
            space(id: "a", name: "First"),
            space(id: "b", name: "Second"),
            space(id: "a", name: "Duplicate")
        ]
        let index = MacDeskLibrary.spacesById(spaces)
        #expect(index["a"]?.name == "First")
        #expect(index["b"]?.name == "Second")
        #expect(index["missing"] == nil)
        #expect(MacDeskLibrary.scopeTitle(.space("a"), spacesById: index) == MacDeskLibrary.scopeTitle(.space("a"), spaces: spaces))
        #expect(MacDeskLibrary.scopeTitle(.space("missing"), spacesById: index) == MacDeskLibrary.scopeTitle(.space("missing"), spaces: spaces))
        #expect(MacDeskLibrary.scopePhrase(.library, spacesById: index) == MacDeskLibrary.scopePhrase(.library, spaces: spaces))
        #expect(MacDeskLibrary.scopeSymbol(.space("b"), spacesById: index) == MacDeskLibrary.scopeSymbol(.space("b"), spaces: spaces))
    }

    @Test @MainActor func deskStoreCachesAcrossRepeatedReadsAndInvalidatesGranularly() async {
        let items = [
            mark(id: "b1", text: "alpha systems", createdAt: 10, favorite: true, spaceId: "s1"),
            mark(id: "b2", text: "beta notes", createdAt: 20, later: true, spaceId: "s2"),
            mark(id: "b3", text: "gamma", createdAt: 30, spaceId: nil)
        ]
        let spaces = [
            space(id: "s2", name: "Zeta"),
            space(id: "s1", name: "Alpha", pinned: true)
        ]

        let state = MacDeskStore()
        state.update(bookmarks: items, spaces: spaces)
        await state.waitForPendingDerivations()

        #expect(state.visible.map(\.id) == MacDeskLibrary.visible(items, scope: .library, query: "", sort: .newest).map(\.id))
        #expect(state.visibleIds == state.visible.map(\.id))
        #expect(state.orderedSpaces.map(\.id) == ["s1", "s2"])
        #expect(state.spacesById["s1"]?.name == "Alpha")
        #expect(state.scopeCounts == MacDeskLibrary.scopeCounts(items))
        #expect(state.visibleRecomputeCount == 1)
        #expect(state.spacesRecomputeCount == 1)
        #expect(state.scopeCountsRecomputeCount == 1)

        // Repeated reads and no-op updates must trigger zero recomputations.
        for _ in 0..<10 {
            _ = state.visible
            _ = state.visibleIds
            _ = state.orderedSpaces
            _ = state.spacesById
            _ = state.scopeCounts
        }
        state.updateBookmarks(items)
        state.updateSpaces(spaces)
        state.updateScope(.library)
        state.updateQuery("")
        state.updateSort(.newest)
        #expect(state.visibleRecomputeCount == 1)
        #expect(state.spacesRecomputeCount == 1)
        #expect(state.scopeCountsRecomputeCount == 1)

        // Scope, query, and sort changes recompute ONLY `visible` / `visibleIds`.
        state.updateScope(.favorites)
        await state.waitForPendingDerivations()
        #expect(state.visibleIds == ["b1"])
        #expect(state.visibleRecomputeCount == 2)
        #expect(state.spacesRecomputeCount == 1)
        #expect(state.scopeCountsRecomputeCount == 1)

        state.updateQuery("alpha")
        await state.waitForPendingDerivations()
        #expect(state.visibleIds == ["b1"])
        #expect(state.visibleRecomputeCount == 3)
        #expect(state.spacesRecomputeCount == 1)
        #expect(state.scopeCountsRecomputeCount == 1)

        state.updateSort(.oldest)
        await state.waitForPendingDerivations()
        #expect(state.visibleRecomputeCount == 4)
        #expect(state.spacesRecomputeCount == 1)
        #expect(state.scopeCountsRecomputeCount == 1)

        // Space change recomputes ONLY `orderedSpaces` / `spacesById`.
        state.updateSpaces(spaces + [space(id: "s3", name: "Beta")])
        await state.waitForPendingDerivations()
        #expect(state.spacesRecomputeCount == 2)
        #expect(state.visibleRecomputeCount == 4)
        #expect(state.scopeCountsRecomputeCount == 1)

        // Bookmark change recomputes `scopeCounts` and `visible`, NOT `orderedSpaces`.
        state.updateBookmarks(items + [mark(id: "b4", text: "alpha new", createdAt: 40, favorite: true)])
        await state.waitForPendingDerivations()
        #expect(state.scopeCountsRecomputeCount == 2)
        #expect(state.visibleRecomputeCount == 5)
        #expect(state.spacesRecomputeCount == 2)
    }
}

private func mark(
    id: String,
    text: String = "body",
    createdAt: Int64 = 0,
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
        spaceId: spaceId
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
