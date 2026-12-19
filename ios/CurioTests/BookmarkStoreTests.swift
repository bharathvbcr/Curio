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
                // Unfile bookmarks that were previously in space_old.
                assignments["sp_\(i)"] = nil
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
