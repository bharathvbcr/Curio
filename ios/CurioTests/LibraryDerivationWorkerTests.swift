import Foundation
import Testing
@testable import Curio

@Suite("LibraryDerivationWorkerTests")
struct LibraryDerivationWorkerTests {

    private func makeBookmark(
        id: String,
        text: String = "Default body",
        createdAt: Int64 = 1_000,
        title: String? = nil,
        url: String? = nil,
        summary: String? = nil,
        tags: [String] = [],
        category: String? = nil,
        ocrText: String? = nil,
        isAnalyzed: Bool = false,
        sourceType: SourceType? = nil,
        sourceTitle: String? = nil,
        sourceAbstract: String? = nil,
        isDeepAnalyzed: Bool = false,
        isFavorite: Bool = false,
        isSavedForLater: Bool = false,
        spaceId: String? = nil
    ) -> Bookmark {
        Bookmark(
            id: id,
            text: text,
            createdAt: createdAt,
            userId: "u1",
            title: title,
            url: url,
            summary: summary,
            tags: tags,
            category: category,
            ocrText: ocrText,
            isAnalyzed: isAnalyzed,
            sourceType: sourceType,
            sourceTitle: sourceTitle,
            sourceAbstract: sourceAbstract,
            isDeepAnalyzed: isDeepAnalyzed,
            isFavorite: isFavorite,
            isSavedForLater: isSavedForLater,
            spaceId: spaceId
        )
    }

    private func makeSpace(id: String, name: String) -> Space {
        Space(
            id: id,
            userId: "u1",
            name: name,
            color: 0xFF1E88E5,
            icon: "folder",
            createdAt: 100
        )
    }

    @Test("computeBookmarks matches all 8 keyword fields, semantic mode, and filter facets")
    func filterBookmarksMatchesAllPredicates() async {
        let worker = LibraryDerivationWorker()
        let items = [
            makeBookmark(id: "b1", text: "Swift concurrency guide", tags: ["Swift", "Actors"], category: "Engineering", isAnalyzed: true, isFavorite: true, spaceId: "s1"),
            makeBookmark(id: "b2", text: "plain", title: "Attention Is All You Need", sourceType: .ARXIV, isSavedForLater: true, spaceId: "s2"),
            makeBookmark(id: "b3", text: "plain", url: "https://github.com/apple/swift", ocrText: "diagram text", sourceType: .GITHUB, isDeepAnalyzed: true),
            makeBookmark(id: "b4", text: "plain", summary: "Quantum summary", tags: ["Physics"], sourceTitle: "Qubit Paper", sourceAbstract: "Entanglement notes")
        ]

        // Keyword search across fields
        for (query, expectedId) in [
            ("CONCURRENCY", "b1"),
            ("attention", "b2"),
            ("github.com", "b3"),
            ("diagram", "b3"),
            ("quantum", "b4"),
            ("qubit", "b4"),
            ("entanglement", "b4"),
            ("actors", "b1")
        ] {
            let input = LibraryFeedFilterInput(
                rawBookmarks: items,
                searchQuery: query,
                selectedCategory: nil,
                selectedTag: nil,
                searchMode: .keyword,
                semanticResults: [],
                quickFilter: .all,
                libraryFilter: .all,
                selectedSpaceId: nil
            )
            let result = await worker.computeBookmarks(input: input)
            #expect(result?.map(\Bookmark.id) == [expectedId], "Query '\(query)' should match \(expectedId)")
        }

        // Semantic mode uses semanticResults when query is non-blank
        let semanticInput = LibraryFeedFilterInput(
            rawBookmarks: items,
            searchQuery: "non matching literal",
            selectedCategory: nil,
            selectedTag: nil,
            searchMode: .semantic,
            semanticResults: [items[3], items[0]],
            quickFilter: .all,
            libraryFilter: .all,
            selectedSpaceId: nil
        )
        let semanticOut = await worker.computeBookmarks(input: semanticInput)
        #expect(semanticOut?.map(\Bookmark.id) == ["b4", "b1"])

        // Category + tag (case-insensitive) + quickFilter + space + libraryFilter
        let papersOut = await worker.computeBookmarks(input: LibraryFeedFilterInput(
            rawBookmarks: items, searchQuery: "", selectedCategory: nil, selectedTag: nil,
            searchMode: .keyword, semanticResults: [], quickFilter: .papers, libraryFilter: .all, selectedSpaceId: nil
        ))
        #expect(papersOut?.map(\Bookmark.id) == ["b2"])

        let codeOcrOut = await worker.computeBookmarks(input: LibraryFeedFilterInput(
            rawBookmarks: items, searchQuery: "", selectedCategory: nil, selectedTag: nil,
            searchMode: .keyword, semanticResults: [], quickFilter: .code, libraryFilter: .hasOCR, selectedSpaceId: nil
        ))
        #expect(codeOcrOut?.map(\Bookmark.id) == ["b3"])

        let unreadOut = await worker.computeBookmarks(input: LibraryFeedFilterInput(
            rawBookmarks: items, searchQuery: "", selectedCategory: nil, selectedTag: nil,
            searchMode: .keyword, semanticResults: [], quickFilter: .unread, libraryFilter: .all, selectedSpaceId: nil
        ))
        #expect(unreadOut?.map(\Bookmark.id) == ["b2", "b3", "b4"])

        let deepOut = await worker.computeBookmarks(input: LibraryFeedFilterInput(
            rawBookmarks: items, searchQuery: "", selectedCategory: nil, selectedTag: nil,
            searchMode: .keyword, semanticResults: [], quickFilter: .all, libraryFilter: .deepAnalyzed, selectedSpaceId: nil
        ))
        #expect(deepOut?.map(\Bookmark.id) == ["b3"])

        let categoryTagSpaceOut = await worker.computeBookmarks(input: LibraryFeedFilterInput(
            rawBookmarks: items, searchQuery: "", selectedCategory: "engineering", selectedTag: "swift",
            searchMode: .keyword, semanticResults: [], quickFilter: .favorites, libraryFilter: .all, selectedSpaceId: "s1"
        ))
        #expect(categoryTagSpaceOut?.map(\Bookmark.id) == ["b1"])
    }

    @Test("computeSpaces returns empty when userId is nil and counts memberships otherwise")
    func deriveSpacesCountsMembershipsAndRespectsNilUser() async {
        let worker = LibraryDerivationWorker()
        let bookmarks = [
            makeBookmark(id: "1", spaceId: "s1"),
            makeBookmark(id: "2", spaceId: "s1"),
            makeBookmark(id: "3", spaceId: nil),
            makeBookmark(id: "4", spaceId: "s2")
        ]
        let rawSpaces = [makeSpace(id: "s1", name: "AI"), makeSpace(id: "s2", name: "Systems"), makeSpace(id: "s3", name: "Empty")]

        let signedOut = await worker.computeSpaces(userId: nil, rawBookmarks: bookmarks, rawSpaces: rawSpaces)
        #expect(signedOut == [])

        let signedIn = await worker.computeSpaces(userId: "u1", rawBookmarks: bookmarks, rawSpaces: rawSpaces)
        #expect(signedIn?.map(\Space.id) == ["s1", "s2", "s3"])
        #expect(signedIn?.map(\Space.count) == [2, 1, 0])
    }

    @Test("single-pass computeStats preserves all counters and insertion-ordered topTags tie-breaking")
    func aggregateStatsSinglePassPreservesCountsAndStableTopTagOrder() async {
        let worker = LibraryDerivationWorker()
        let bookmarks = [
            makeBookmark(id: "1", tags: ["Beta", "Alpha", "  "], category: " AI ", ocrText: "text", isAnalyzed: true, sourceType: .ARXIV, isDeepAnalyzed: true, isFavorite: true, isSavedForLater: true),
            makeBookmark(id: "2", tags: ["alpha", "Gamma"], category: "AI", ocrText: "   ", isAnalyzed: false, sourceType: .GITHUB, isDeepAnalyzed: false, isFavorite: false, isSavedForLater: true),
            makeBookmark(id: "3", tags: ["beta", "Delta", "Epsilon", "Zeta", "Eta", "Theta", "Iota", "Kappa"], category: "Systems")
        ]

        let stats = await worker.computeStats(rawBookmarks: bookmarks)
        #expect(stats?.totalCount == 3)
        #expect(stats?.curatedCount == 1)
        #expect(stats?.ocrCount == 1)
        #expect(stats?.sourceCount == 2)
        #expect(stats?.deepAnalyzedCount == 1)
        #expect(stats?.favoriteCount == 1)
        #expect(stats?.readLaterCount == 2)
        #expect(stats?.categoryCounts == ["AI": 2, "Systems": 1])
        // "beta" and "alpha" both have count 2; "beta" was seen first so it must precede "alpha".
        // Remaining 1-count tags keep first-seen order and are capped at 8 total.
        #expect(stats?.topTags.count == 8)
        #expect(stats?.topTags.map { $0.0 } == ["beta", "alpha", "gamma", "delta", "epsilon", "zeta", "eta", "theta"])
        #expect(stats?.topTags.map { $0.1 } == [2, 2, 1, 1, 1, 1, 1, 1])
    }

    @Test("computeRediscoverPicks filters by age/favorite/url, sorts oldest-first, and rotates window")
    func deriveRediscoverPicksFiltersSortsAndRotates() async {
        let worker = LibraryDerivationWorker()
        let minAge: Int64 = 14 * 24 * 60 * 60 * 1000
        let now: Int64 = 100 * 24 * 60 * 60 * 1000
        let old = now - minAge - 1_000
        let recent = now - 1_000

        let items = [
            makeBookmark(id: "old3", createdAt: old - 10, url: "https://example.com/3"),
            makeBookmark(id: "old1", createdAt: old - 30, url: "https://example.com/1"),
            makeBookmark(id: "old2", createdAt: old - 20, url: "https://example.com/2"),
            makeBookmark(id: "old4", createdAt: old - 5, url: "https://example.com/4"),
            makeBookmark(id: "fav", createdAt: old - 50, url: "https://example.com/fav", isFavorite: true),
            makeBookmark(id: "nourl", createdAt: old - 60, url: "   "),
            makeBookmark(id: "fresh", createdAt: recent, url: "https://example.com/fresh")
        ]

        let batch0 = await worker.computeRediscoverPicks(rawBookmarks: items, offset: 0, nowMillis: now, minAgeMs: minAge, batchSize: 3)
        #expect(batch0?.map(\Bookmark.id) == ["old1", "old2", "old3"])

        let batch1 = await worker.computeRediscoverPicks(rawBookmarks: items, offset: 3, nowMillis: now, minAgeMs: minAge, batchSize: 3)
        #expect(batch1?.map(\Bookmark.id) == ["old4", "old1", "old2"])
    }

    @Test("cancelled LibraryDerivationWorker tasks return nil cleanly")
    func cancelledTaskExitsEarlyAndReturnsNil() async {
        let gate = WorkerTestGate()
        let worker = LibraryDerivationWorker(beforeCompute: {
            await gate.wait()
        })
        let items = [makeBookmark(id: "1", text: "hello", tags: ["t1"], isAnalyzed: true)]
        let input = LibraryFeedFilterInput(
            rawBookmarks: items, searchQuery: "hello", selectedCategory: nil, selectedTag: nil,
            searchMode: .keyword, semanticResults: [], quickFilter: .all, libraryFilter: .all, selectedSpaceId: nil
        )

        let task = Task {
            await worker.computeBookmarks(input: input)
        }
        await gate.waitUntilEntered()
        task.cancel()
        await gate.releaseAll()
        let result = await task.value
        #expect(result == nil)
    }

    @Test("single-pass computeStats scales cleanly over 5,000 bookmarks")
    func singlePassStatsOver5000Bookmarks() async {
        let worker = LibraryDerivationWorker()
        var items: [Bookmark] = []
        items.reserveCapacity(5_000)
        for i in 0..<5_000 {
            items.append(makeBookmark(
                id: "bm_\(i)",
                text: "Bookmark \(i)",
                createdAt: Int64(i),
                tags: ["tag_\(i % 25)", "shared"],
                category: "Cat_\(i % 10)",
                ocrText: (i % 5 == 0) ? "ocr \(i)" : nil,
                isAnalyzed: i % 2 == 0,
                sourceType: (i % 3 == 0) ? .ARXIV : nil,
                isDeepAnalyzed: i % 4 == 0,
                isFavorite: i % 7 == 0,
                isSavedForLater: i % 11 == 0,
                spaceId: (i % 4 == 0) ? nil : "space_\(i % 20)"
            ))
        }

        let stats = await worker.computeStats(rawBookmarks: items)
        #expect(stats?.totalCount == 5_000)
        #expect(stats?.curatedCount == 2_500)
        #expect(stats?.ocrCount == 1_000)
        #expect(stats?.deepAnalyzedCount == 1_250)
        #expect(stats?.topTags.first?.0 == "shared")
        #expect(stats?.topTags.first?.1 == 5_000)
    }
}

private actor WorkerTestGate {
    private var entered = false
    private var released = false
    private var enterWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        entered = true
        for waiter in enterWaiters { waiter.resume() }
        enterWaiters.removeAll()
        if released { return }
        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { continuation in
            enterWaiters.append(continuation)
        }
    }

    func releaseAll() {
        released = true
        for waiter in releaseWaiters { waiter.resume() }
        releaseWaiters.removeAll()
    }
}
