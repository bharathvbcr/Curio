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
        category: String? = nil,
        summary: String? = nil,
        ocrText: String? = nil,
        isAnalyzed: Bool = false,
        createdAt: Int64? = nil
    ) -> Bookmark {
        Bookmark(
            id: id,
            text: text ?? "text \(id)",
            createdAt: createdAt ?? Int64(CurioFormat.javaStringHashCode(id)),
            userId: uid,
            summary: summary,
            category: category,
            ocrText: ocrText,
            isAnalyzed: isAnalyzed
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
}
