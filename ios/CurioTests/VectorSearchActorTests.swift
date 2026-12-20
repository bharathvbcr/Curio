import Foundation
import Testing
@testable import Curio

/// Verifies that `VectorSearchActor` and `VectorSearch.topKScoredCancellable` produce exact
/// parity with synchronous `VectorSearch` and `RagCompressor`, execute off the main thread when
/// called from `@MainActor`, preserve fallback paths, and honor cooperative `Task` cancellation.
@Suite("VectorSearchActor (off-main-actor compute)")
struct VectorSearchActorTests {

    @Test("searchBookmarks matches synchronous VectorSearch.dataToFloatArray + topK")
    func searchBookmarksMatchesSynchronousVectorSearch() async throws {
        let query: [Float] = [1, 0, 0]
        let bookmarks = [
            bookmark("a"),
            bookmark("b"),
            bookmark("c"),
            bookmark("d")
        ]
        let rawVectors: [(String, [Float])] = [
            ("a", [1, 0, 0]),          // cosine 1.0
            ("b", [0.8, 0.6, 0]),      // cosine 0.8
            ("c", [0.5, 0.866, 0]),    // cosine 0.5
            ("d", [0, 1, 0])           // cosine 0.0 (below default 0.30 floor)
        ]
        let stored: [(String, Data)] = rawVectors.map { ($0.0, VectorSearch.floatArrayToData($0.1)) }

        // Baseline synchronous path
        let syncDecoded = stored.map { ($0.0, VectorSearch.dataToFloatArray($0.1)) }
        let syncTopIds = VectorSearch.topK(query: query, candidates: syncDecoded, k: 2)
        let bookmarkMap = Dictionary(bookmarks.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let expected = syncTopIds.compactMap { bookmarkMap[$0] }

        let actor = VectorSearchActor()
        let actual = try await actor.searchBookmarks(
            query: query,
            storedEmbeddings: stored,
            bookmarks: bookmarks,
            k: 2
        )

        #expect(actual.map(\.id) == expected.map(\.id))
        #expect(actual.map(\.id) == ["a", "b"])
    }

    @Test("retrieveRagContextScored matches synchronous VectorSearch.topKScored and preserves embeddings")
    func retrieveRagContextScoredMatchesSynchronous() async throws {
        let query: [Float] = [1, 0]
        let bookmarks = [bookmark("a"), bookmark("b"), bookmark("c")]
        let rawVectors: [(String, [Float])] = [
            ("a", [0.6, 0.8]),
            ("b", [1, 0]),
            ("c", [0, 1]) // below 0.30 floor
        ]
        let stored: [(String, Data)] = rawVectors.map { ($0.0, VectorSearch.floatArrayToData($0.1)) }

        let syncDecoded = stored.map { ($0.0, VectorSearch.dataToFloatArray($0.1)) }
        let syncEmbById = Dictionary(syncDecoded, uniquingKeysWith: { _, last in last })
        let syncTop = VectorSearch.topKScored(query: query, candidates: syncDecoded, k: 15)
        let bookmarkMap = Dictionary(bookmarks.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let expected = syncTop.compactMap { pair in
            bookmarkMap[pair.0].map { ($0, syncEmbById[pair.0] ?? []) }
        }

        let actor = VectorSearchActor()
        let actual = try await actor.retrieveRagContextScored(
            queryEmbedding: query,
            storedEmbeddings: stored,
            bookmarks: bookmarks,
            k: 15
        )

        try #require(actual.count == expected.count)
        #expect(actual.map { $0.bookmark.id } == ["b", "a"])
        for i in actual.indices {
            #expect(actual[i].bookmark.id == expected[i].0.id)
            #expect(actual[i].embedding == expected[i].1)
        }
    }

    @Test("retrieveRagContextScored falls back to first k bookmarks when no stored embeddings exist")
    func retrieveRagContextScoredEmptyEmbeddingsFallback() async throws {
        let bookmarks = (0..<20).map { bookmark("item-\($0)") }
        let actor = VectorSearchActor()
        let actual = try await actor.retrieveRagContextScored(
            queryEmbedding: [1, 0],
            storedEmbeddings: [],
            bookmarks: bookmarks,
            k: 15
        )

        #expect(actual.count == 15)
        #expect(actual.map { $0.bookmark.id } == (0..<15).map { "item-\($0)" })
        #expect(actual.allSatisfy { $0.embedding.isEmpty })
    }

    @Test("VectorSearchActor.compress matches synchronous RagCompressor.compress")
    func compressMatchesSynchronousRagCompressor() async throws {
        let query: [Float] = [1, 0]
        let scored: [(bookmark: Bookmark, embedding: [Float])] = [
            (bookmark("a"), [1, 0]),
            (bookmark("b"), [0.99, 0.14]),
            (bookmark("c"), [0.7, 0.7]),
            (bookmark("d"), [0, 1]),       // below 0.25 relevance threshold
            (bookmark("e"), [])            // unscorable, appended at end
        ]
        let compressor = RagCompressor()
        let expected = compressor.compress(queryEmbedding: query, scored: scored)

        let actor = VectorSearchActor()
        let actual = try await actor.compress(
            compressor: compressor,
            queryEmbedding: query,
            scored: scored
        )

        #expect(actual.map(\.id) == expected.map(\.id))
    }

    @Test("topKScoredCancellable matches synchronous topKScored exactly")
    func topKScoredCancellableMatchesSync() throws {
        let query: [Float] = [1, 0, 0]
        let candidates: [(String, [Float])] = [
            ("x", [0.6, 0.8, 0]),
            ("y", [1, 0, 0]),
            ("z", [0, 1, 0]),
            ("w", [0.8, 0.6, 0])
        ]
        let expected = VectorSearch.topKScored(query: query, candidates: candidates, k: 3)
        let actual = try VectorSearch.topKScoredCancellable(query: query, candidates: candidates, k: 3)

        try #require(actual.count == expected.count)
        for i in actual.indices {
            #expect(actual[i].0 == expected[i].0)
            #expect(actual[i].1 == expected[i].1)
        }
    }

    @Test("VectorSearchActor runs off the main thread when called from MainActor")
    @MainActor
    func executesOffMainThread() async throws {
        #expect(isCurrentThreadMain())
        let actor = VectorSearchActor()
        let actorRanOnMain = await actor.isExecutingOnMainThread()
        #expect(!actorRanOnMain)
        #expect(isCurrentThreadMain())
    }

    @Test("VectorSearchActor honors cooperative Task cancellation")
    func honorsCancellation() async {
        let actor = VectorSearchActor()
        let query: [Float] = [1, 0]
        let bookmarks = [bookmark("a")]
        let stored: [(String, Data)] = [("a", VectorSearch.floatArrayToData([1, 0]))]

        let gate = AsyncStream<Void>.makeStream()
        let task = Task {
            for await _ in gate.stream { break }
            return try await actor.searchBookmarks(
                query: query,
                storedEmbeddings: stored,
                bookmarks: bookmarks,
                k: 20
            )
        }
        task.cancel()
        gate.continuation.finish()

        do {
            _ = try await task.value
            Issue.record("Expected CancellationError when searching in a cancelled Task")
        } catch is CancellationError {
            // Expected cooperative cancellation.
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    private func bookmark(_ id: String) -> Bookmark {
        Bookmark(id: id, text: "text for \(id)", createdAt: 0, userId: "user-a", title: "Title \(id)")
    }
}

private func isCurrentThreadMain() -> Bool {
    Thread.isMainThread
}
