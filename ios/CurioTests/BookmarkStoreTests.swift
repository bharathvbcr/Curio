import Foundation
import SwiftData
import Testing
@testable import Curio

/// In-memory persistence-layer test covering the query surface added for the checklist
/// (search / byCategory / categories / unenriched) plus upsert + round-trip.
///
/// Port of `app/src/test/java/com/example/BookmarkDaoTest.kt` (JUnit + Robolectric + in-memory
/// Room). The mapping:
/// - `Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java)` becomes a `ModelContainer`
///   over the SAME schema the app uses (`Schema([BookmarkModel.self, SpaceModel.self])`, the exact
///   pair `CurioDatabase` builds) with `ModelConfiguration(isStoredInMemoryOnly: true)`.
/// - `db.bookmarkDao()` becomes the `BookmarkStore` `@ModelActor`, instantiated with the in-memory
///   container via its generated `init(modelContainer:)`.
/// - Kotlin `dao.getBookmarks(uid).first()` (first Flow emission) becomes a direct `await` actor
///   read — the store returns the current rows; the hot re-emission lives in the repository layer.
/// - `BookmarkEntity` becomes the domain `Bookmark` (the store converts at the actor boundary);
///   the `entity(...)` factory mirrors the Kotlin one field-for-field, including the
///   `createdAt = id.hashCode().toLong()` default (`CurioFormat.javaStringHashCode`, so the
///   ordering inputs stay byte-identical to Kotlin).
@Suite("BookmarkStore (mirrors BookmarkDaoTest.kt)")
struct BookmarkStoreTests {

    private let store: BookmarkStore

    private let uid = "u1"

    /// Kotlin `@Before setup()`: fresh in-memory database per test (Swift Testing instantiates the
    /// suite struct — and therefore a fresh container — for every `@Test`). No `@After teardown` is
    /// needed: the in-memory container dies with the suite value.
    init() throws {
        let schema = Schema([BookmarkModel.self, SpaceModel.self])
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        store = BookmarkStore(modelContainer: container)
    }

    /// The container schema is built from these values, not from a second list of model types.
    @Test("schema enums name the SwiftData models")
    func schemaEnumsNameModels() {
        #expect(ObjectIdentifier(BookmarkModelSchema.persistentModel) == ObjectIdentifier(BookmarkModel.self))
        #expect(ObjectIdentifier(SpaceModelSchema.persistentModel) == ObjectIdentifier(SpaceModel.self))
        #expect(ObjectIdentifier(SemanticCacheEntrySchema.persistentModel) == ObjectIdentifier(SemanticCacheEntry.self))
    }

    /// Mirrors the Kotlin `entity(...)` factory (defaults included). `text` uses a nil sentinel
    /// because a Swift default argument cannot reference another parameter (`"text $id"`).
    private func entity(
        _ id: String,
        text: String? = nil,
        userId: String? = nil,
        category: String? = nil,
        summary: String? = nil,
        ocrText: String? = nil,
        isAnalyzed: Bool = false,
        createdAt: Int64? = nil,
        spaceId: String? = nil
    ) -> Bookmark {
        Bookmark(
            id: id,
            text: text ?? "text \(id)",
            createdAt: createdAt ?? Int64(CurioFormat.javaStringHashCode(id)),
            userId: userId ?? uid,
            summary: summary,
            category: category,
            ocrText: ocrText,
            isAnalyzed: isAnalyzed,
            spaceId: spaceId
        )
    }

    /// Kotlin: `upsert and observe round-trip`. Upsert (REPLACE) updates the existing row rather
    /// than duplicating — the store's fetch-by-unique-`id`-then-overwrite path.
    @Test("upsert and observe round-trip")
    func upsertAndObserveRoundTrip() async {
        await store.insertBookmarks([entity("1"), entity("2")])
        // Upsert (REPLACE) updates the existing row rather than duplicating.
        await store.insertBookmarks([entity("1", text: "updated")])
        let all = await store.getBookmarks(userId: uid)
        #expect(all.count == 2)
        #expect(all.first(where: { $0.id == "1" })?.text == "updated")
    }

    /// Kotlin: `search matches text, ocr and summary`.
    @Test("search matches text, ocr and summary")
    func searchMatchesTextOcrAndSummary() async {
        await store.insertBookmarks([
            entity("1", text: "Mamba selective state spaces"),
            entity("2", text: "unrelated", ocrText: "FlashAttention kernel"),
            entity("3", text: "unrelated", summary: "About PagedAttention serving")
        ])
        #expect(await store.search(userId: uid, query: "Mamba").map(\.id) == ["1"])
        #expect(await store.search(userId: uid, query: "FlashAttention").map(\.id) == ["2"])
        #expect(await store.search(userId: uid, query: "PagedAttention").map(\.id) == ["3"])
    }

    /// Kotlin: `byCategory and categories`.
    @Test("byCategory and categories")
    func byCategoryAndCategories() async {
        await store.insertBookmarks([
            entity("1", category: "training"),
            entity("2", category: "training"),
            entity("3", category: "inference-opt"),
            entity("4", category: nil)
        ])
        #expect(await store.byCategory(userId: uid, category: "training").count == 2)
        #expect(await store.categories(userId: uid) == ["inference-opt", "training"])
    }

    /// Kotlin: `unenriched returns only un-analyzed or un-summarized`.
    @Test("unenriched returns only un-analyzed or un-summarized")
    func unenrichedReturnsOnlyUnAnalyzedOrUnSummarized() async {
        await store.insertBookmarks([
            entity("1", summary: "done", isAnalyzed: true),
            entity("2", isAnalyzed: false),
            entity("3", summary: nil, isAnalyzed: true)
        ])
        let ids = Set(await store.unenriched(userId: uid).map(\.id))
        #expect(ids == Set(["2", "3"]))
        #expect(!ids.contains("1"))
    }

    @Test("batch upsert handles >500 items and duplicate IDs with last-write-wins")
    func batchUpsertHandlesLargeBatchesAndDuplicates() async {
        // Seed an existing bookmark with an embedding to verify upsert updates fields without
        // clobbering the stored vector.
        let initialEmbedding = Data([1, 2, 3, 4])
        await store.insertBookmarks([entity("item-0", text: "original-0")])
        await store.updateEmbedding(id: "item-0", embedding: initialEmbedding)

        var batch: [Bookmark] = (0..<1_050).map { i in
            entity("item-\(i)", text: "first-\(i)", createdAt: Int64(i))
        }
        // Duplicate an existing DB row and a newly inserted row within the same batch.
        batch.append(entity("item-0", text: "final-0", createdAt: 10_000))
        batch.append(entity("item-750", text: "final-750", createdAt: 10_750))

        await store.insertBookmarks(batch)

        let all = await store.getBookmarks(userId: uid)
        #expect(all.count == 1_050)
        let byId = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
        #expect(byId["item-0"]?.text == "final-0")
        #expect(byId["item-750"]?.text == "final-750")
        #expect(byId["item-1049"]?.text == "first-1049")

        // Stored embedding on pre-existing row must survive batch upsert.
        let embeddings = await store.getIdsAndEmbeddings(userId: uid)
        #expect(embeddings.count == 1)
        #expect(embeddings.first?.id == "item-0")
        #expect(embeddings.first?.embedding == initialEmbedding)
    }

    @Test("updateEmbeddings applies >500 updates, last-write-wins duplicates, and ignores unknown IDs")
    func updateEmbeddingsLargeBatchAndEdgeCases() async {
        let count = 1_000
        let bookmarks = (0..<count).map { i in
            entity("emb-\(i)", createdAt: Int64(i))
        }
        await store.insertBookmarks(bookmarks)

        var updates: [(String, Data)] = (0..<count).map { i in
            let byte = UInt8(i % 251)
            return ("emb-\(i)", Data([byte, byte, byte, byte]))
        }
        let overwritten = Data([9, 9, 9, 9])
        updates.append(("emb-600", overwritten))
        updates.append(("unknown-id", Data([7, 7, 7, 7])))

        await store.updateEmbeddings(updates: updates)

        let rows = await store.getIdsAndEmbeddings(userId: uid)
        #expect(rows.count == count)
        let byId = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.embedding) })
        #expect(byId["emb-0"] == Data([0, 0, 0, 0]))
        #expect(byId["emb-600"] == overwritten)
        #expect(byId["emb-999"] == Data([UInt8(999 % 251), UInt8(999 % 251), UInt8(999 % 251), UInt8(999 % 251)]))
        #expect(byId["unknown-id"] == nil)
    }

    @Test("batchUpdateEmbeddings truncates to shorter list, chunks >500 IDs, and ignores unknown IDs")
    func batchUpdateEmbeddingsTruncationAndChunking() async {
        let count = 600
        let bookmarks = (0..<count).map { i in
            entity("bemb-\(i)", createdAt: Int64(i))
        }
        await store.insertBookmarks(bookmarks)

        // Include an extra trailing ID beyond embeddings count, plus an unknown ID in range.
        var ids = (0..<550).map { "bemb-\($0)" }
        ids.append("unknown-id")
        ids.append("bemb-599") // beyond embeddings.count -> must NOT be updated
        let embeddings: [Data] = (0..<551).map { i in
            let b = UInt8((i + 1) % 251)
            return Data([b, b, b, b])
        }

        await store.batchUpdateEmbeddings(ids: ids, embeddings: embeddings)

        let rows = await store.getIdsAndEmbeddings(userId: uid)
        #expect(rows.count == 550)
        let byId = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.embedding) })
        #expect(byId["bemb-0"] == Data([1, 1, 1, 1]))
        #expect(byId["bemb-549"] == Data([UInt8(550 % 251), UInt8(550 % 251), UInt8(550 % 251), UInt8(550 % 251)]))
        #expect(byId["bemb-599"] == nil)
        #expect(byId["unknown-id"] == nil)
    }

    @Test("chunked getBookmarksByIds, updateCategoryForIds, updateSpaceForIds, and deleteBookmarks handle >500 IDs")
    func chunkedBatchOperationsOver500Ids() async {
        let count = 1_050
        let ids = (0..<count).map { "bulk-\($0)" }
        await store.insertBookmarks(ids.enumerated().map { i, id in
            entity(id, createdAt: Int64(i))
        })

        let fetched = await store.getBookmarksByIds(ids: ids + ["missing-id"])
        #expect(fetched.count == count)

        await store.updateCategoryForIds(ids: ids, category: "research")
        #expect(await store.byCategory(userId: uid, category: "research").count == count)

        await store.updateSpaceForIds(ids: ids, spaceId: "space-bulk")
        let afterSpace = await store.getBookmarksByIds(ids: ids)
        #expect(afterSpace.count == count)
        #expect(afterSpace.allSatisfy { $0.spaceId == "space-bulk" })

        await store.deleteBookmarks(ids: ids)
        #expect(await store.getBookmarks(userId: uid).isEmpty)
    }

    @Test("updateSpaces assigns multiple spaces, unfiles with nil, and chunks >500 items")
    func updateSpacesBatchAssignments() async {
        let count = 620
        let initial = (0..<count).map { i in
            entity("sp_\(i)", spaceId: i < 20 ? "space_old" : nil)
        }
        await store.insertBookmarks(initial)

        // Empty assignments should be a no-op.
        await store.updateSpaces(assignments: [:])

        var assignments: [String: String?] = ["missing_id": "space_a"]
        for i in 0..<count {
            if i < 10 {
                // Unfile bookmarks that were previously in space_old. NOTE: on a
                // `[String: String?]`, `assignments[key] = nil` REMOVES the key (the subscript
                // setter takes `String??`), so the explicit `nil` value must be stored via
                // `updateValue(_:forKey:)`.
                assignments.updateValue(nil, forKey: "sp_\(i)")
            } else if i < 20 {
                // Leave untouched to verify non-targeted rows remain unchanged.
                continue
            } else {
                assignments["sp_\(i)"] = (i % 2 == 0) ? "space_a" : "space_b"
            }
        }

        await store.updateSpaces(assignments: assignments)

        let byId = Dictionary(
            uniqueKeysWithValues: await store.getBookmarks(userId: uid).map { ($0.id, $0) }
        )
        #expect(byId.count == count)
        for i in 0..<10 {
            #expect(byId["sp_\(i)"]?.spaceId == nil)
        }
        for i in 10..<20 {
            #expect(byId["sp_\(i)"]?.spaceId == "space_old")
        }
        for i in 20..<count {
            let expected = (i % 2 == 0) ? "space_a" : "space_b"
            #expect(byId["sp_\(i)"]?.spaceId == expected)
        }
    }

    @Test("getUserIdsByBookmarkIds resolves owners across users and chunks >500 items")
    func getUserIdsByBookmarkIdsProjection() async {
        #expect(await store.getUserIdsByBookmarkIds(ids: []).isEmpty)

        let users = ["u1", "u2", "u3"]
        let count = 600
        let bookmarks = (0..<count).map { i in
            entity(
                "proj_\(i)",
                text: String(repeating: "body ", count: 40),
                userId: users[i % users.count],
                ocrText: String(repeating: "ocr ", count: 40)
            )
        }
        await store.insertBookmarks(bookmarks)

        var queryIds = (0..<count).map { "proj_\($0)" }
        queryIds.append(contentsOf: ["proj_0", "proj_1", "missing_1", "missing_2"])

        let resolved = await store.getUserIdsByBookmarkIds(ids: queryIds)
        #expect(resolved.count == count)
        #expect(resolved["missing_1"] == nil)
        #expect(resolved["missing_2"] == nil)
        for i in 0..<count {
            #expect(resolved["proj_\(i)"] == users[i % users.count])
        }
    }

    @Test("insertBookmarks chunks >500 items and preserves last-write-wins for duplicate IDs")
    func insertBookmarksChunkedWithDuplicates() async {
        let baseCount = 1_050
        var firstBatch = (0..<baseCount).map { i in
            entity("ins_\(i)", text: "v1_\(i)")
        }
        // Duplicate new ID within the same batch — last write must win without creating two rows.
        firstBatch.append(entity("dup_new", text: "first_new"))
        firstBatch.append(entity("dup_new", text: "second_new"))

        await store.insertBookmarks(firstBatch)

        let afterFirst = await store.getBookmarks(userId: uid)
        #expect(afterFirst.count == baseCount + 1)
        #expect(afterFirst.first(where: { $0.id == "dup_new" })?.text == "second_new")

        // Second batch >500 items updating existing rows, including duplicate IDs for an existing row.
        var secondBatch = (0..<600).map { i in
            entity("ins_\(i)", text: "v2_\(i)")
        }
        secondBatch.append(entity("ins_0", text: "v3_0"))
        await store.insertBookmarks(secondBatch)

        let byId = Dictionary(
            uniqueKeysWithValues: await store.getBookmarks(userId: uid).map { ($0.id, $0) }
        )
        #expect(byId.count == baseCount + 1)
        #expect(byId["ins_0"]?.text == "v3_0")
        #expect(byId["ins_599"]?.text == "v2_599")
        #expect(byId["ins_600"]?.text == "v1_600")
        #expect(byId["dup_new"]?.text == "second_new")
    }

    @Test("updateEmbeddings and batchUpdateEmbeddings chunk >500 items and preserve last-write-wins")
    func chunkedEmbeddingUpdates() async {
        let count = 600
        let bookmarks = (0..<count).map { i in entity("emb_\(i)") }
        await store.insertBookmarks(bookmarks)

        var updates: [(String, Data)] = (0..<count).map { i in
            ("emb_\(i)", Data([UInt8(i % 251), 1, 2, 3]))
        }
        let overrideVec = Data([9, 9, 9, 9])
        updates.append(("emb_0", overrideVec))
        updates.append(("missing_emb", Data([7, 7, 7, 7])))

        await store.updateEmbeddings(updates: updates)

        let rowsAfterFirst = Dictionary(
            uniqueKeysWithValues: await store.getIdsAndEmbeddings(userId: uid).compactMap { row in
                row.embedding.map { (row.id, $0) }
            }
        )
        #expect(rowsAfterFirst.count == count)
        #expect(rowsAfterFirst["emb_0"] == overrideVec)
        #expect(rowsAfterFirst["emb_599"] == Data([UInt8(599 % 251), 1, 2, 3]))

        // Parallel-list batch variant with extra trailing IDs (must truncate to shorter list).
        let ids = (0..<count).map { "emb_\($0)" } + ["extra_1", "extra_2"]
        let newEmbeddings = (0..<count).map { i in Data([4, 5, 6, UInt8(i % 251)]) }
        await store.batchUpdateEmbeddings(ids: ids, embeddings: newEmbeddings)

        let rowsAfterSecond = Dictionary(
            uniqueKeysWithValues: await store.getIdsAndEmbeddings(userId: uid).compactMap { row in
                row.embedding.map { (row.id, $0) }
            }
        )
        #expect(rowsAfterSecond.count == count)
        #expect(rowsAfterSecond["emb_0"] == Data([4, 5, 6, 0]))
        #expect(rowsAfterSecond["emb_599"] == Data([4, 5, 6, UInt8(599 % 251)]))
    }
}
