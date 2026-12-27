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

    /// One `setQuery` parses once and considers each bookmark body once. The list and the
    /// subtitle both read that cached array; a second `visible` from the view would double the count.
    @Test @MainActor func setQueryFiltersTheLibraryOnce() {
        let rowCount = 2_000
        let fixture = (0..<rowCount).map { index in
            mark(
                id: String(format: "row-%04d", index),
                text: index.isMultiple(of: 2) ? "keep row \(index)" : "drop row \(index)",
                createdAt: Int64(index),
                title: "Paper \(index)",
                spaceId: index.isMultiple(of: 3) ? "lab" : nil
            )
        }
        let lab = space(id: "lab", name: "Lab")
        let defaults = UserDefaults(suiteName: "curio.desk.scan." + UUID().uuidString)!
        let model = MacDeskModel(repository: UndoSpaceRepository(), hooks: DeskHooks(defaults: defaults))
        model.bookmarks = fixture
        model.spaces = [lab]
        model.setSort(.title)
        model.toggleDirection()

        let pass = MacDeskLibrary.FilterPass()
        let keptIDs = MacDeskLibrary.$filterPass.withValue(pass) { () -> [String] in
            pass.reset()
            model.setQuery("keep")
            #expect(pass.parseCount == 1)
            #expect(pass.bodyCount == fixture.count)
            let shown = model.visibleBookmarks
            #expect(!shown.isEmpty)
            #expect(shown.count < fixture.count)
            #expect(model.deskSubtitle() == "\(shown.count) of \(fixture.count)")
            #expect(pass.parseCount == 1)
            #expect(pass.bodyCount == fixture.count)
            return shown.map(\.id)
        }
        let filtered = MacDeskLibrary.visible(
            fixture,
            scope: model.scope,
            query: "keep",
            spaces: model.spaces,
            sort: model.sort,
            direction: model.direction
        )
        #expect(keptIDs == filtered.map(\.id))

        let allIDs = MacDeskLibrary.$filterPass.withValue(pass) { () -> [String] in
            pass.reset()
            model.setQuery("")
            #expect(pass.parseCount == 1)
            #expect(pass.bodyCount == fixture.count)
            let shown = model.visibleBookmarks
            #expect(model.deskSubtitle() == MacDeskLibrary.counted(fixture.count, "bookmark"))
            #expect(pass.parseCount == 1)
            #expect(pass.bodyCount == fixture.count)
            return shown.map(\.id)
        }
        let unfiltered = MacDeskLibrary.visible(
            fixture,
            scope: model.scope,
            query: "",
            spaces: model.spaces,
            sort: model.sort,
            direction: model.direction
        )
        #expect(allIDs == unfiltered.map(\.id))
        #expect(allIDs.count == fixture.count)

        let resortedIDs = MacDeskLibrary.$filterPass.withValue(pass) { () -> [String] in
            pass.reset()
            model.setSort(.author)
            #expect(pass.parseCount == 1)
            #expect(pass.bodyCount == fixture.count)
            return model.visibleBookmarks.map(\.id)
        }
        let byAuthor = MacDeskLibrary.visible(
            fixture,
            scope: model.scope,
            query: model.query,
            spaces: model.spaces,
            sort: .author,
            direction: model.direction
        )
        #expect(resortedIDs == byAuthor.map(\.id))
    }

    /// Whitespace, emoji, an embedded NUL, and a huge space run are still one parse and one body
    /// step per bookmark. The cached ids are whatever `visible` returns for that same string.
    @Test @MainActor func setQueryWeirdStringsScanOnce() throws {
        let rows = [
            mark(id: "cafe", text: "Cafe"),
            mark(id: "accent", text: "café"),
            mark(id: "emoji", text: "a 🔥 note"),
            mark(id: "plain", text: "tea")
        ]
        let model = attackModel(rows)
        let pass = MacDeskLibrary.FilterPass()
        let queries: [(String, String)] = [
            ("whitespace", " \n\t "),
            ("emoji", "🔥"),
            ("null", "a\u{0000}b"),
            ("long-gap", String(repeating: " ", count: 100_000) + "q")
        ]
        for (label, query) in queries {
            let cached = try MacDeskLibrary.$filterPass.withValue(pass) { () throws -> [String] in
                pass.reset()
                model.setQuery(query)
                try #require(pass.parseCount == 1, Comment(rawValue: "\(label) parsed once"))
                try #require(pass.bodyCount == rows.count, Comment(rawValue: "\(label) read every body"))
                let shown = model.visibleBookmarks
                _ = model.deskSubtitle()
                _ = model.visibleBookmarks
                _ = model.deskSubtitle()
                try #require(pass.parseCount == 1, Comment(rawValue: "\(label) subtitle did not rescan"))
                try #require(pass.bodyCount == rows.count, Comment(rawValue: "\(label) subtitle did not reread bodies"))
                return shown.map(\.id)
            }
            let oracle = MacDeskLibrary.visible(
                rows,
                scope: model.scope,
                query: query,
                spaces: model.spaces,
                sort: model.sort,
                direction: model.direction
            )
            #expect(cached == oracle.map(\.id), Comment(rawValue: "\(label) cache"))
        }
    }

    /// `in:"A Name"` uses the model's spaces. The no-space overload stays equal to `spaces: []`.
    @Test @MainActor func quotedSpaceAndTagQueriesMatchVisible() throws {
        let named = space(id: "sp-a", name: "A Name")
        let extra = space(id: "sp-b", name: "A Name Extra")
        let rows = [
            mark(id: "in", text: "inside", spaceId: named.id),
            mark(id: "tagged", text: "outside", tags: ["zephyr"]),
            mark(id: "both", text: "both", spaceId: named.id, tags: ["Zephyr"]),
            mark(id: "extra", text: "nearby", spaceId: extra.id),
            mark(id: "plain", text: "plain")
        ]
        let spaces = [named, extra]
        let model = attackModel(rows, spaces: spaces)
        let pass = MacDeskLibrary.FilterPass()
        let queries = ["in:\"A Name\"", "tag:zephyr", "tag:\"Zephyr\""]
        for query in queries {
            let cached = try MacDeskLibrary.$filterPass.withValue(pass) { () throws -> [String] in
                pass.reset()
                model.setQuery(query)
                try #require(pass.parseCount == 1)
                try #require(pass.bodyCount == rows.count)
                let shown = model.visibleBookmarks.map(\.id)
                _ = model.deskSubtitle()
                try #require(pass.parseCount == 1)
                try #require(pass.bodyCount == rows.count)
                return shown
            }
            let withSpaces = MacDeskLibrary.visible(
                rows,
                scope: model.scope,
                query: query,
                spaces: spaces,
                sort: model.sort,
                direction: model.direction
            )
            #expect(cached == withSpaces.map(\.id))
            let bare = MacDeskLibrary.visible(
                rows, scope: model.scope, query: query, sort: model.sort, direction: model.direction
            )
            let emptySpaces = MacDeskLibrary.visible(
                rows,
                scope: model.scope,
                query: query,
                spaces: [],
                sort: model.sort,
                direction: model.direction
            )
            #expect(bare.map(\.id) == emptySpaces.map(\.id))
        }
    }

    /// A second keystroke is its own pass. Resetting between them must show one parse, not two.
    @Test @MainActor func repeatedSetQueryScansOnceEach() throws {
        let rows = (0..<8).map { index in
            mark(
                id: "r\(index)",
                text: index.isMultiple(of: 2) ? "keep \(index)" : "drop \(index)",
                createdAt: Int64(index)
            )
        }
        let model = attackModel(rows)
        let pass = MacDeskLibrary.FilterPass()
        let first = try oneQueryPass(model, pass, rows: rows, query: "keep")
        let second = try oneQueryPass(model, pass, rows: rows, query: "drop")
        #expect(first == oracleIDs(rows, model: model, query: "keep"))
        #expect(second == oracleIDs(rows, model: model, query: "drop"))
        #expect(first != second)
    }

    /// Scope and sort each rebuild once. The subtitle's filtered count is the cached list, and a
    /// second subtitle read does not scan. Sidebar `count` does not touch the pass.
    @Test @MainActor func setScopeAndSetSortScanOnce() throws {
        let rows = [
            mark(id: "fav-keep", text: "keep alpha", title: "Zebra", favorite: true),
            mark(id: "fav-drop", text: "other", title: "Middle", favorite: true),
            mark(id: "plain-keep", text: "keep beta", title: "Alpha")
        ]
        let model = attackModel(rows)
        model.setQuery("keep")
        let pass = MacDeskLibrary.FilterPass()
        let scoped = try MacDeskLibrary.$filterPass.withValue(pass) { () throws -> [String] in
            pass.reset()
            model.setScope(.favorites)
            try #require(pass.parseCount == 1)
            try #require(pass.bodyCount == rows.count)
            let shown = model.visibleBookmarks
            let total = MacDeskLibrary.count(rows, scope: model.scope)
            let subtitle = model.deskSubtitle()
            #expect(subtitle == "\(shown.count) of \(total)")
            #expect(model.deskSubtitle() == subtitle)
            _ = model.visibleBookmarks
            let parses = pass.parseCount
            let bodies = pass.bodyCount
            _ = MacDeskLibrary.count(rows, scope: .library)
            _ = MacDeskLibrary.count(rows, scope: .favorites)
            _ = MacDeskLibrary.count(rows, scope: .later)
            _ = MacDeskLibrary.count(rows, scope: .unfiled)
            _ = MacDeskLibrary.count(rows, scope: .annotated)
            _ = MacDeskLibrary.count(rows, scope: .duplicates)
            _ = MacDeskLibrary.count(rows, scope: .space("missing"))
            _ = model.count(.library)
            try #require(pass.parseCount == parses)
            try #require(pass.bodyCount == bodies)
            return shown.map(\.id)
        }
        #expect(scoped == oracleIDs(rows, model: model, query: model.query))

        let resorted = try MacDeskLibrary.$filterPass.withValue(pass) { () throws -> [String] in
            pass.reset()
            model.setSort(.title)
            try #require(pass.parseCount == 1)
            try #require(pass.bodyCount == rows.count)
            let shown = model.visibleBookmarks.map(\.id)
            _ = model.deskSubtitle()
            _ = model.visibleBookmarks
            try #require(pass.parseCount == 1)
            try #require(pass.bodyCount == rows.count)
            return shown
        }
        #expect(resorted == oracleIDs(rows, model: model, query: model.query))
    }

    @Test @MainActor func emptyLibraryScansNoBodies() throws {
        let model = attackModel([])
        let pass = MacDeskLibrary.FilterPass()
        let cached = try oneQueryPass(model, pass, rows: [], query: "keep")
        #expect(cached.isEmpty)
        #expect(cached == oracleIDs([], model: model, query: "keep"))
    }

    /// Case and accents follow `visible`. This does not lock a folding rule of its own.
    @Test @MainActor func accentAndCaseFollowVisible() throws {
        let rows = [
            mark(id: "cafe", text: "Cafe"),
            mark(id: "accent", text: "café"),
            mark(id: "upper", text: "CAFÉ"),
            mark(id: "prefix", text: "cafeteria"),
            mark(id: "other", text: "tea room")
        ]
        let model = attackModel(rows)
        let pass = MacDeskLibrary.FilterPass()
        for query in ["Cafe", "café", "CAFE", "caf"] {
            let cached = try oneQueryPass(model, pass, rows: rows, query: query)
            #expect(cached == oracleIDs(rows, model: model, query: query))
        }
    }

    /// A hit on the last row still considers every body once. The cache is that one row.
    @Test @MainActor func lastMatchingRowStillScansEveryBody() throws {
        let rowCount = 2_000
        let needle = "unique-needle"
        let rows = (0..<rowCount).map { index in
            mark(
                id: String(format: "row-%04d", index),
                text: index == rowCount - 1 ? needle : "filler \(index)",
                createdAt: Int64(index),
                title: "Paper \(index)"
            )
        }
        let model = attackModel(rows)
        let pass = MacDeskLibrary.FilterPass()
        let cached = try oneQueryPass(model, pass, rows: rows, query: needle)
        #expect(cached == ["row-1999"])
        #expect(cached == oracleIDs(rows, model: model, query: needle))
    }

    /// Production leaves the pass nil. `setQuery` still matches `visible` and does not crash.
    @Test @MainActor func nilFilterPassStillMatchesVisible() {
        let rows = [
            mark(id: "keep", text: "keep this"),
            mark(id: "drop", text: "other")
        ]
        let model = attackModel(rows)
        #expect(MacDeskLibrary.filterPass == nil)
        model.setQuery("keep")
        #expect(MacDeskLibrary.filterPass == nil)
        let cached = model.visibleBookmarks.map(\.id)
        _ = model.deskSubtitle()
        _ = model.visibleBookmarks
        #expect(cached == oracleIDs(rows, model: model, query: "keep"))
        #expect(model.visibleBookmarks.map(\.id) == cached)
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

        #expect(state.visible.map(\.id) == MacDeskLibrary.visible(items, scope: .library, query: "", sort: .added).map(\.id))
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
        state.updateSort(.added)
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

        state.update(direction: .ascending)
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
    spaceId: String? = nil,
    tags: [String] = []
) -> Bookmark {
    Bookmark(
        id: id,
        text: text,
        createdAt: createdAt,
        userId: "u",
        title: title,
        url: url,
        summary: summary,
        tags: tags,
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

@MainActor
private func attackModel(_ bookmarks: [Bookmark], spaces: [Space] = []) -> MacDeskModel {
    let defaults = UserDefaults(suiteName: "curio.desk.attack." + UUID().uuidString)!
    let model = MacDeskModel(repository: UndoSpaceRepository(), hooks: DeskHooks(defaults: defaults))
    model.bookmarks = bookmarks
    model.spaces = spaces
    return model
}

@MainActor
private func oneQueryPass(
    _ model: MacDeskModel,
    _ pass: MacDeskLibrary.FilterPass,
    rows: [Bookmark],
    query: String
) throws -> [String] {
    try MacDeskLibrary.$filterPass.withValue(pass) { () throws -> [String] in
        pass.reset()
        model.setQuery(query)
        try #require(pass.parseCount == 1)
        try #require(pass.bodyCount == rows.count)
        let shown = model.visibleBookmarks.map(\.id)
        _ = model.deskSubtitle()
        _ = model.visibleBookmarks
        _ = model.deskSubtitle()
        try #require(pass.parseCount == 1)
        try #require(pass.bodyCount == rows.count)
        return shown
    }
}

@MainActor
private func oracleIDs(_ rows: [Bookmark], model: MacDeskModel, query: String) -> [String] {
    MacDeskLibrary.visible(
        rows,
        scope: model.scope,
        query: query,
        spaces: model.spaces,
        sort: model.sort,
        direction: model.direction
    ).map(\.id)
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
