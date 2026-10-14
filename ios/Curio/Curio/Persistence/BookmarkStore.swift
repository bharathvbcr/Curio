import Foundation
import SwiftData

/// Projection row for `getIdsAndEmbeddings` — the `(id, embedding)` pair fetched for vector search.
/// Direct port of `data class IdEmbeddingRow` (`data/local/BookmarkDao.kt`). `Sendable` so it can
/// cross the store actor boundary.
struct IdEmbeddingRow: Sendable {
    let id: String
    let embedding: Data?

    init(id: String, embedding: Data?) {
        self.id = id
        self.embedding = embedding
    }
}

/// Background-serialized SwiftData store for the `bookmarks` table. Direct port of `BookmarkDao`
/// (`data/local/BookmarkDao.kt`).
///
/// `@ModelActor` gives an actor with its own `ModelContext` running off the main actor — the iOS
/// analogue of Room's IO-dispatcher DAO (CONVENTIONS §5). Every method returns/accepts domain value
/// types or scalars (never a `@Model`, which is not `Sendable`); the `ModelMappers` convert at the
/// boundary.
///
/// Fidelity invariants preserved (CONVENTIONS §6, DESIGN §Persistence):
/// - **Upsert** = fetch-by-unique-`id` then overwrite, else insert (`OnConflictStrategy.REPLACE`).
/// - **ASCII case-insensitive search** across `text/title/summary/ocrText` OR'd — `range(of:options:
///   .caseInsensitive)`, NOT `localizedStandardContains` (Room `LIKE … COLLATE NOCASE` is ASCII).
/// - **`'' vs nil` sentinels** kept distinct (`summary == nil || summary == ""`,
///   `spaceId == nil || spaceId == ""`).
/// - **Ordering**: every list read is newest-`addedAt` first (`savedAt`, else `createdAt`).
/// - **Atomic batches**: `swapAddedAt` and bulk embedding writes do all mutations then exactly
///   **one** `save()` (TOCTOU + O(1) WAL flush).
/// - **Write failures are loud**: every writer `throws`; a failed `save()` rolls the context back
///   (no half-applied edit survives to ride along with a later save) and rethrows. Reads that feed
///   a merge (`getBookmarksByIds`, `fetchBookmark`) throw too, so "could not read" is never "empty".
/// - **userId scoping** vs the remaining device-wide reads (`getAllBookmarksDirect`,
///   `clearAllEmbeddings`). The link sweeper is not one of them: it reads one signed-in user.
@ModelActor
actor BookmarkStore {

    // MARK: - Reads (ordered, userId-scoped)

    /// Library "date added" order, newest first: a persisted `savedAt`, else `createdAt` (the
    /// in-memory twin of Android's `ADDED_AT_DESC` = `CASE WHEN savedAt != 0 THEN savedAt ELSE
    /// createdAt END DESC`, `BookmarkDao.kt:22`, and of `Bookmark.addedAt`). SwiftData cannot sort by
    /// a computed key, so every list read fetches and sorts here. Ties break on `createdAt` then
    /// `id` so the order is deterministic (SQL leaves ties unspecified).
    nonisolated static func addedAtDescending(_ rows: [Bookmark]) -> [Bookmark] {
        rows.sorted { lhs, rhs in
            if lhs.addedAt != rhs.addedAt { return lhs.addedAt > rhs.addedAt }
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
            return lhs.id < rhs.id
        }
    }

    /// `SELECT * FROM bookmarks WHERE userId = ? ORDER BY <ADDED_AT_DESC>`.
    func getBookmarks(userId: String) -> [Bookmark] {
        var descriptor = FetchDescriptor<BookmarkModel>(
            predicate: #Predicate { $0.userId == userId }
        )
        descriptor.includePendingChanges = true
        return fetchDomainByAddedAt(descriptor)
    }

    /// Case-insensitive (ASCII) full-text-ish search across `text/ocrText/summary/title`, OR'd,
    /// newest-added first. Mirrors the Room `LIKE '%'||:query||'%' COLLATE NOCASE` query.
    ///
    /// SwiftData's `#Predicate` `localizedStandardContains`/`contains` cannot express Room's exact
    /// ASCII `COLLATE NOCASE` semantics, so we fetch userId-scoped + ordered, then filter in-memory
    /// with `range(of:options:.caseInsensitive)` (non-localized). A blank query returns every
    /// bookmark for the user (Room would `LIKE '%%'`, which matches all non-null and the impl treats
    /// blank as "all").
    func search(userId: String, query: String) -> [Bookmark] {
        var descriptor = FetchDescriptor<BookmarkModel>(
            predicate: #Predicate { $0.userId == userId }
        )
        descriptor.includePendingChanges = true
        let rows = (try? modelContext.fetch(descriptor)) ?? []
        if query.isEmpty {
            return Self.addedAtDescending(rows.map { $0.toDomain() })
        }
        let matched = rows.filter { row in
            matchesCaseInsensitive(row.text, query)
                || matchesCaseInsensitive(row.ocrText, query)
                || matchesCaseInsensitive(row.summary, query)
                || matchesCaseInsensitive(row.title, query)
        }
        return Self.addedAtDescending(matched.map { $0.toDomain() })
    }

    /// `SELECT * FROM bookmarks WHERE userId = ? AND category = ? ORDER BY <ADDED_AT_DESC>`.
    func byCategory(userId: String, category: String) -> [Bookmark] {
        var descriptor = FetchDescriptor<BookmarkModel>(
            predicate: #Predicate { $0.userId == userId && $0.category == category }
        )
        descriptor.includePendingChanges = true
        return fetchDomainByAddedAt(descriptor)
    }

    /// Distinct non-null categories for a user, sorted ascending. Mirrors
    /// `SELECT DISTINCT category … WHERE category IS NOT NULL ORDER BY category`.
    func categories(userId: String) -> [String] {
        var descriptor = FetchDescriptor<BookmarkModel>(
            predicate: #Predicate { $0.userId == userId && $0.category != nil }
        )
        descriptor.includePendingChanges = true
        let rows = (try? modelContext.fetch(descriptor)) ?? []
        let set = Set(rows.compactMap { $0.category })
        return set.sorted()
    }

    /// Bookmarks not yet enriched (no AI analysis OR no summary). Mirrors
    /// `WHERE userId = ? AND (isAnalyzed = 0 OR summary IS NULL OR summary = '')`.
    /// Preserves the `'' vs nil` distinction exactly.
    func unenriched(userId: String) -> [Bookmark] {
        let descriptor = FetchDescriptor<BookmarkModel>(
            predicate: #Predicate {
                $0.userId == userId && (!$0.isAnalyzed || $0.summary == nil || $0.summary == "")
            }
        )
        return fetchDomain(descriptor)
    }

    /// `SELECT * FROM bookmarks WHERE id = ?` (single, any user).
    func getBookmarkById(id: String) -> Bookmark? {
        (try? firstModel(id: id))?.toDomain()
    }

    /// `SELECT * … WHERE sourceId = ? AND userId = ? LIMIT 1`.
    func getBookmarkBySourceId(sourceId: String, userId: String) -> Bookmark? {
        var descriptor = FetchDescriptor<BookmarkModel>(
            predicate: #Predicate { $0.sourceId == sourceId && $0.userId == userId }
        )
        descriptor.fetchLimit = 1
        return (try? modelContext.fetch(descriptor))?.first?.toDomain()
    }

    /// `SELECT * … WHERE userId = ? AND sourceId IS NOT NULL`.
    func getBookmarksWithSourceId(userId: String) -> [Bookmark] {
        let descriptor = FetchDescriptor<BookmarkModel>(
            predicate: #Predicate { $0.userId == userId && $0.sourceId != nil }
        )
        return fetchDomain(descriptor)
    }

    /// All bookmarks on the device, across users. The link sweeper does not call this; it reads
    /// one signed-in user via `getBookmarksByUserDirect`.
    func getAllBookmarksDirect() -> [Bookmark] {
        let descriptor = FetchDescriptor<BookmarkModel>()
        return fetchDomain(descriptor)
    }

    /// One user's bookmarks, newest-added first (filter pushed into the fetch).
    func getBookmarksByUserDirect(userId: String) -> [Bookmark] {
        let descriptor = FetchDescriptor<BookmarkModel>(
            predicate: #Predicate { $0.userId == userId }
        )
        return fetchDomainByAddedAt(descriptor)
    }

    /// `SELECT * FROM bookmarks WHERE id IN (:ids)`. Throws on a fetch error: the sync merge reads
    /// local rows through this, and "could not read" must never look like "no local rows" (the
    /// cloud copy would then overwrite everything it could not see).
    func getBookmarksByIds(ids: [String]) throws -> [Bookmark] {
        guard !ids.isEmpty else { return [] }
        let idSet = Set(ids)
        let descriptor = FetchDescriptor<BookmarkModel>(
            predicate: #Predicate { idSet.contains($0.id) }
        )
        return try fetchRows(descriptor).map { $0.toDomain() }
    }

    /// Unfiled bookmarks plus those in AI category Spaces — eligible for Smart-Space rule filing.
    func getRuleFilingCandidates(userId: String) -> [Bookmark] {
        getBookmarksByUserDirect(userId: userId)
            .filter { CategorySpaces.bookmarkEligibleForRuleFiling($0.spaceId) }
    }

    // MARK: - Writes (upsert / clear)

    /// `@Insert(onConflict = REPLACE)` of a batch. Upsert per id (whole-row REPLACE), one `save()`.
    func insertBookmarks(_ bookmarks: [Bookmark]) throws {
        try atomically {
            for b in bookmarks {
                if let existing = try firstModel(id: b.id) {
                    existing.apply(b)
                } else {
                    modelContext.insert(BookmarkModel.from(b))
                }
            }
            try commit()
        }
    }

    /// Read → merge → write in ONE actor turn. Fetches the current rows for `ids`, hands them to
    /// `merge` (synchronous, so the actor is never released in between), upserts what it returns
    /// and saves once. Callers that read with one store call and write with another let a local
    /// edit land in the gap and then overwrite it with a row built from the pre-edit copy.
    /// Throws (after rolling back) on a read or save failure; `merge` is not called if the read
    /// failed. Returns the rows written.
    @discardableResult
    func mergeUpsert(
        ids: [String],
        merge: @Sendable ([String: Bookmark]) -> [Bookmark]
    ) async throws -> [Bookmark] {
        try await mergeUpsert(ids: ids, savedAtExtremesFor: nil, dropEmbeddingOnTextChange: false) { current, _ in
            merge(current)
        }
    }

    /// The stored non-zero `savedAt` extremes of one user's whole library.
    struct SavedAtExtremes: Sendable, Equatable {
        let oldest: Int64?
        let newest: Int64?
    }

    /// `mergeUpsert` that also hands `merge` the library's oldest / newest stored `savedAt` for
    /// `userId`, read in the SAME actor turn (Android reads `oldestSavedAt` / `newestSavedAt` inside
    /// `upsertMerged`, `BookmarkRepositoryImpl.kt:398`). A page's own ids are mostly new, so without
    /// the library's extremes `SavedAtAssigner` would anchor page 2 / "Load Older" to "now" and land
    /// it above page 1.
    ///
    /// `dropEmbeddingOnTextChange` is the X-fetch path. Cloud pull uses this same writer and must
    /// keep a vector when it rewrites a row, so the flag defaults off. The compare is Unicode
    /// scalars, not `String.==`. `apply` still does not touch `embedding`.
    @discardableResult
    func mergeUpsert(
        ids: [String],
        savedAtExtremesFor userId: String?,
        dropEmbeddingOnTextChange: Bool = false,
        merge: @Sendable ([String: Bookmark], SavedAtExtremes) -> [Bookmark]
    ) async throws -> [Bookmark] {
        #if DEBUG
        // Test seam only (compiled out of Release): the one place this method may suspend, strictly
        // BEFORE the read, so everything from the read to the save below stays one actor turn.
        if let hook = interleaveHook { await hook() }
        #endif
        return try atomically {
            var current: [String: Bookmark] = [:]
            if !ids.isEmpty {
                let idSet = Set(ids)
                let descriptor = FetchDescriptor<BookmarkModel>(
                    predicate: #Predicate { idSet.contains($0.id) }
                )
                for model in try fetchRows(descriptor) { current[model.id] = model.toDomain() }
            }
            var extremes = SavedAtExtremes(oldest: nil, newest: nil)
            if let userId {
                var stamped = FetchDescriptor<BookmarkModel>(
                    predicate: #Predicate { $0.userId == userId && $0.savedAt != 0 }
                )
                stamped.propertiesToFetch = [\.savedAt]
                let values = try fetchRows(stamped).map(\.savedAt)
                extremes = SavedAtExtremes(oldest: values.min(), newest: values.max())
            }
            let merged = merge(current, extremes)
            guard !merged.isEmpty else { return merged }
            for b in merged {
                if let existing = try firstModel(id: b.id) {
                    let textChanged = !existing.text.unicodeScalars.elementsEqual(b.text.unicodeScalars)
                    existing.apply(b)
                    if dropEmbeddingOnTextChange, textChanged {
                        existing.embedding = nil
                    }
                } else {
                    modelContext.insert(BookmarkModel.from(b))
                }
            }
            try commit()
            return merged
        }
    }

    /// Read the user's source-bearing rows, plan the fold, write the keepers and delete the absorbed
    /// rows in ONE actor turn and ONE `save()` (Android `BookmarkDao.foldBySource`). A read that
    /// happens in an earlier turn would fold a stale copy over an edit that landed in the gap and
    /// delete the rows that edit belonged to. `plan` is synchronous so the actor is never released
    /// between the read and the write; a failure rolls everything back. Returns the plan applied.
    @discardableResult
    func foldBySource(
        userId: String,
        plan: @Sendable ([Bookmark]) -> BookmarkFoldPlan
    ) async throws -> BookmarkFoldPlan {
        #if DEBUG
        if let hook = interleaveHook { await hook() }
        #endif
        return try atomically {
            let descriptor = FetchDescriptor<BookmarkModel>(
                predicate: #Predicate { $0.userId == userId && $0.sourceId != nil }
            )
            let rows = try fetchRows(descriptor).map { $0.toDomain() }
            return try applyFold(plan(rows))
        }
    }

    /// Single-keeper `foldBySource`: reads `keeperId` and `duplicateIds` (rows in that order, the
    /// keeper first) and plans over them in one actor turn (Android `BookmarkDao.foldByIds`).
    @discardableResult
    func foldByIds(
        keeperId: String,
        duplicateIds: [String],
        plan: @Sendable ([Bookmark]) -> BookmarkFoldPlan
    ) async throws -> BookmarkFoldPlan {
        #if DEBUG
        if let hook = interleaveHook { await hook() }
        #endif
        return try atomically {
            var ordered = [keeperId]
            for id in duplicateIds where !ordered.contains(id) { ordered.append(id) }
            let idSet = Set(ordered)
            let descriptor = FetchDescriptor<BookmarkModel>(
                predicate: #Predicate { idSet.contains($0.id) }
            )
            let byId = Dictionary(
                try fetchRows(descriptor).map { ($0.id, $0.toDomain()) }, uniquingKeysWith: { first, _ in first }
            )
            return try applyFold(plan(ordered.compactMap { byId[$0] }))
        }
    }

    /// Writes a fold plan's keepers and deletes its dropped rows under one commit. Does nothing (no
    /// save) for an empty plan.
    private func applyFold(_ plan: BookmarkFoldPlan) throws -> BookmarkFoldPlan {
        guard !plan.keepers.isEmpty || !plan.dropIds.isEmpty else { return plan }
        for keeper in plan.keepers {
            if let existing = try firstModel(id: keeper.id) {
                existing.apply(keeper)
            } else {
                modelContext.insert(BookmarkModel.from(keeper))
            }
        }
        if !plan.dropIds.isEmpty {
            let idSet = Set(plan.dropIds)
            let descriptor = FetchDescriptor<BookmarkModel>(
                predicate: #Predicate { idSet.contains($0.id) }
            )
            for row in try fetchRows(descriptor) { modelContext.delete(row) }
        }
        try commit()
        return plan
    }

    /// `DELETE FROM bookmarks WHERE userId = ?`.
    func clearBookmarks(userId: String) throws {
        let descriptor = FetchDescriptor<BookmarkModel>(
            predicate: #Predicate { $0.userId == userId }
        )
        let rows = try fetchRows(descriptor)
        for row in rows { modelContext.delete(row) }
        try commit()
    }

    /// `DELETE FROM bookmarks WHERE id IN (:ids)`.
    func deleteBookmarks(ids: [String]) throws {
        guard !ids.isEmpty else { return }
        let idSet = Set(ids)
        let descriptor = FetchDescriptor<BookmarkModel>(
            predicate: #Predicate { idSet.contains($0.id) }
        )
        let rows = try fetchRows(descriptor)
        for row in rows { modelContext.delete(row) }
        try commit()
    }

    /// The stale-link sweeper's delete: removes the row ONLY if it is still the one that was probed
    /// (same `url`, exact bytes), still satisfies `SweepableRow.isSweepable`, and its stored userId
    /// equals the trimmed `userId`, read and deleted in ONE actor turn. A blank `userId` removes
    /// nothing, even when the stored userId is blank. The stored userId is not trimmed. The
    /// selection happens minutes before the delete, so a row the user starred, noted, filed,
    /// re-pointed, or that belongs to someone else, must survive. Port of
    /// `BookmarkDao.deleteIfStillSweepable` (`BookmarkDao.kt:127`) plus the signed-in owner.
    /// Returns the removed row (nil when nothing was removed).
    func deleteIfStillSweepable(id: String, url: String, userId: String) throws -> Bookmark? {
        let owner = userId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !owner.isEmpty else { return nil }
        return try atomically {
            guard let row = try firstModel(id: id), SweepableRow.urlMatches(row.url, url) else { return nil }
            let current = row.toDomain()
            guard current.userId == owner, SweepableRow.isSweepable(current) else { return nil }
            modelContext.delete(row)
            try commit()
            return current
        }
    }

    // MARK: - Targeted column updates

    /// `UPDATE … SET summary, tags, category, isAnalyzed, entities WHERE id = ?`.
    /// `tags` here is the encoded column value (`TagCodec.encode`), passed through verbatim.
    func updateAnalysis(
        id: String,
        summary: String?,
        tags: String?,
        category: String?,
        isAnalyzed: Bool,
        entities: String?
    ) throws {
        guard let row = try firstModel(id: id) else { return }
        row.summary = summary
        row.tags = tags
        row.category = category
        row.isAnalyzed = isAnalyzed
        row.entities = entities
        try commit()
    }

    /// `UPDATE … SET ocrText, isOcrScheduled WHERE id = ?`.
    func updateOcr(id: String, ocrText: String?, isOcrScheduled: Bool) throws {
        guard let row = try firstModel(id: id) else { return }
        row.ocrText = ocrText
        row.isOcrScheduled = isOcrScheduled
        try commit()
    }

    /// `UPDATE … SET category WHERE id IN (:ids)`.
    func updateCategoryForIds(ids: [String], category: String) throws {
        guard !ids.isEmpty else { return }
        let idSet = Set(ids)
        let descriptor = FetchDescriptor<BookmarkModel>(
            predicate: #Predicate { idSet.contains($0.id) }
        )
        let rows = try fetchRows(descriptor)
        for row in rows { row.category = category }
        try commit()
    }

    /// `UPDATE … SET spaceId WHERE id IN (:ids)` — files (or unfiles, when `spaceId == nil`).
    func updateSpaceForIds(ids: [String], spaceId: String?) throws {
        guard !ids.isEmpty else { return }
        let idSet = Set(ids)
        let descriptor = FetchDescriptor<BookmarkModel>(
            predicate: #Predicate { idSet.contains($0.id) }
        )
        let rows = try fetchRows(descriptor)
        for row in rows { row.spaceId = spaceId }
        try commit()
    }

    /// `UPDATE … SET spaceId = NULL WHERE spaceId = ?` — clears membership when a Space is deleted
    /// (manual cascade; there is no FK cascade — CONVENTIONS §6).
    func clearSpace(spaceId: String) throws {
        let descriptor = FetchDescriptor<BookmarkModel>(
            predicate: #Predicate { $0.spaceId == spaceId }
        )
        let rows = try fetchRows(descriptor)
        for row in rows { row.spaceId = nil }
        try commit()
    }

    /// `UPDATE … SET createdAt WHERE id = ?`.
    func updateCreatedAt(id: String, createdAt: Int64) throws {
        guard let row = try firstModel(id: id) else { return }
        row.createdAt = createdAt
        try commit()
    }

    /// Atomically swaps the date-added position of two bookmarks inside one transaction (both
    /// mutations then exactly **one** `save()`) so a concurrent reader never observes the
    /// intermediate state where both share a timestamp — the Room `@Transaction` TOCTOU guarantee
    /// (CONVENTIONS §5). Port of `BookmarkDao.swapAddedAt` (`BookmarkDao.kt:163`): `ts1`/`ts2` are
    /// the callers' current `addedAt` values and are written into `savedAt`, never `createdAt`
    /// (the post time exported to citations, and the field an X sync re-asserts).
    func swapAddedAt(id1: String, ts1: Int64, id2: String, ts2: Int64) throws {
        try atomically {
            let row1 = try firstModel(id: id1)
            let row2 = try firstModel(id: id2)
            row1?.savedAt = ts2
            row2?.savedAt = ts1
            try commit()
        }
    }

    /// `UPDATE … SET sourceType, sourceId, sourceTitle, sourceAuthors, sourceAbstract, sourceExtra,
    /// referenceCount WHERE id = ?`.
    func updateSourceInfo(
        id: String,
        sourceType: String?,
        sourceId: String?,
        sourceTitle: String?,
        sourceAuthors: String?,
        sourceAbstract: String?,
        sourceExtra: String?,
        referenceCount: Int
    ) throws {
        guard let row = try firstModel(id: id) else { return }
        row.sourceType = sourceType
        row.sourceId = sourceId
        row.sourceTitle = sourceTitle
        row.sourceAuthors = sourceAuthors
        row.sourceAbstract = sourceAbstract
        row.sourceExtra = sourceExtra
        row.referenceCount = referenceCount
        try commit()
    }

    /// `UPDATE … SET referenceCount = referenceCount + 1 WHERE sourceId = ? AND userId = ?`.
    /// Fetch-and-increment then save (atomic-increment analogue). Affects every row with that
    /// `sourceId` for the user (Room updates all matching rows).
    func incrementReferenceCount(sourceId: String, userId: String) throws {
        let descriptor = FetchDescriptor<BookmarkModel>(
            predicate: #Predicate { $0.sourceId == sourceId && $0.userId == userId }
        )
        let rows = try fetchRows(descriptor)
        for row in rows { row.referenceCount += 1 }
        try commit()
    }

    // MARK: - Embeddings

    /// `UPDATE … SET embedding WHERE id = ?`.
    func updateEmbedding(id: String, embedding: Data?) throws {
        guard let row = try firstModel(id: id) else { return }
        row.embedding = embedding
        try commit()
    }

    /// Bulk-write embeddings inside a single transaction (perf-14): all mutations then exactly **one**
    /// `save()`. Mirrors `updateEmbeddings(updates: List<Pair<String, ByteArray>>)`.
    func updateEmbeddings(updates: [(String, Data)]) throws {
        guard !updates.isEmpty else { return }
        try atomically {
            for (id, vec) in updates {
                try firstModel(id: id)?.embedding = vec
            }
            try commit()
        }
    }

    /// `SELECT id, embedding … WHERE userId = ? AND embedding IS NOT NULL`. Projection fetch to avoid
    /// loading whole rows — `propertiesToFetch: [\.id, \.embedding]`.
    func getIdsAndEmbeddings(userId: String) -> [IdEmbeddingRow] {
        var descriptor = FetchDescriptor<BookmarkModel>(
            predicate: #Predicate { $0.userId == userId && $0.embedding != nil }
        )
        descriptor.propertiesToFetch = [\.id, \.embedding]
        let rows = (try? modelContext.fetch(descriptor)) ?? []
        return rows.map { IdEmbeddingRow(id: $0.id, embedding: $0.embedding) }
    }

    /// id + Space membership + embedding for every embedded bookmark — input to `SemanticOrganizer`.
    func getSpaceEmbeddings(userId: String) -> [(id: String, spaceId: String?, embedding: Data)] {
        var descriptor = FetchDescriptor<BookmarkModel>(
            predicate: #Predicate { $0.userId == userId && $0.embedding != nil }
        )
        descriptor.propertiesToFetch = [\.id, \.spaceId, \.embedding]
        let rows = (try? modelContext.fetch(descriptor)) ?? []
        return rows.compactMap { row in
            guard let emb = row.embedding, emb.count >= 4 else { return nil }
            let sid = row.spaceId?.isEmpty == true ? nil : row.spaceId
            return (id: row.id, spaceId: sid, embedding: emb)
        }
    }

    /// Every bookmark lacking an embedding — work list for "Embed All" (uncapped, newest-added first).
    func getAllUnembedded(userId: String) -> [Bookmark] {
        let descriptor = FetchDescriptor<BookmarkModel>(
            predicate: #Predicate { $0.embedding == nil && $0.userId == userId }
        )
        return fetchDomainByAddedAt(descriptor)
    }

    /// Analyzed bookmarks still lacking an embedding — the charging-time backfill work list,
    /// capped at 200. Mirrors `WHERE isAnalyzed = 1 AND embedding IS NULL AND userId = ? LIMIT 200`.
    func getUnembedded(userId: String) -> [Bookmark] {
        var descriptor = FetchDescriptor<BookmarkModel>(
            predicate: #Predicate {
                $0.isAnalyzed && $0.embedding == nil && $0.userId == userId
            }
        )
        descriptor.fetchLimit = 200
        return fetchDomain(descriptor)
    }

    /// `UPDATE bookmarks SET embedding = NULL` — **device-wide** (all users), used when switching
    /// embedding model / vector dimensions.
    func clearAllEmbeddings() throws {
        let descriptor = FetchDescriptor<BookmarkModel>(
            predicate: #Predicate { $0.embedding != nil }
        )
        let rows = try fetchRows(descriptor)
        for row in rows { row.embedding = nil }
        try commit()
    }

    // MARK: - Deep analysis / curation

    /// `UPDATE … SET isDeepAnalyzed, deepSummary WHERE id = ?`.
    func updateDeepSummary(id: String, deepSummary: String?, isDeepAnalyzed: Bool) throws {
        guard let row = try firstModel(id: id) else { return }
        row.deepSummary = deepSummary
        row.isDeepAnalyzed = isDeepAnalyzed
        try commit()
    }

    /// `UPDATE … SET isFavorite WHERE id = ?`.
    func updateFavorite(id: String, isFavorite: Bool) throws {
        try updateFavorite(ids: [id], isFavorite: isFavorite)
    }

    /// One save for a bulk star or unstar.
    func updateFavorite(ids: [String], isFavorite: Bool) throws {
        try atomically {
            var changed = false
            for id in ids {
                guard let row = try firstModel(id: id), row.isFavorite != isFavorite else { continue }
                row.isFavorite = isFavorite
                changed = true
            }
            if changed { try commit() }
        }
    }

    /// `UPDATE … SET isSavedForLater WHERE id = ?`.
    func updateSavedForLater(id: String, isSavedForLater: Bool) throws {
        try updateSavedForLater(ids: [id], isSavedForLater: isSavedForLater)
    }

    /// One save for a bulk read-later change.
    func updateSavedForLater(ids: [String], isSavedForLater: Bool) throws {
        try atomically {
            var changed = false
            for id in ids {
                guard let row = try firstModel(id: id), row.isSavedForLater != isSavedForLater else { continue }
                row.isSavedForLater = isSavedForLater
                changed = true
            }
            if changed { try commit() }
        }
    }

    func embedding(id: String) -> Data? {
        (try? firstModel(id: id))?.embedding
    }

    /// `UPDATE … SET notes WHERE id = ?` (local-only; nil/blank clears at the repository boundary).
    func updateNotes(id: String, notes: String?) throws {
        guard let row = try firstModel(id: id) else { return }
        row.notes = notes
        try commit()
    }

    // MARK: - Private helpers

    #if DEBUG
    // Test seams. Compiled out of Release (the test action builds Debug in both schemes), so a
    // shipped binary has no injectable failure path.

    /// When set, `commit()` fails with this error instead of saving, so write-failure handling can
    /// be exercised deterministically (an in-memory SwiftData store never fails a save on its own).
    private var injectedSaveFailure: Error?

    func injectSaveFailure(_ error: Error?) { injectedSaveFailure = error }

    /// When set, `fetchRows` fails with this error (see `injectSaveFailure`). With `once` the fault
    /// is consumed by the first fetch it hits, so a test can fail exactly one read (the merge read)
    /// and let every later fetch in the same operation succeed.
    private var injectedFetchFailure: Error?
    private var injectedFetchFailureIsOneShot = false

    func injectFetchFailure(_ error: Error?, once: Bool = false) {
        injectedFetchFailure = error
        injectedFetchFailureIsOneShot = once
    }

    /// Awaited (actor released) by `mergeUpsert` before it reads, so a test can land a write at the
    /// one point a sync merge can be interleaved with another writer.
    private var interleaveHook: (@Sendable () async -> Void)?

    func injectInterleaveHook(_ hook: (@Sendable () async -> Void)?) { interleaveHook = hook }
    #endif

    func fetchBookmark(id: String) throws -> Bookmark? { try firstModel(id: id)?.toDomain() }

    /// Saves the pending changes. On failure the context is rolled back FIRST and the error is
    /// rethrown: leaving the failed edits pending would let the next successful `save()` persist a
    /// write the caller was told failed, and would let reads observe state that never reached disk.
    private func commit() throws {
        do {
            #if DEBUG
            if let injected = injectedSaveFailure { throw injected }
            #endif
            try modelContext.save()
        } catch {
            modelContext.rollback()
            throw error
        }
    }

    /// Runs a multi-step write; any error (a fetch failing mid-loop included, not only a failed
    /// save) rolls back everything the body already applied before it propagates.
    private func atomically<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch {
            modelContext.rollback()
            throw error
        }
    }

    /// Fetch used by every write path. A fetch error is thrown, never folded into "no rows": a
    /// writer that mistook "could not read" for "not there" would insert duplicates or skip edits.
    private func fetchRows(_ descriptor: FetchDescriptor<BookmarkModel>) throws -> [BookmarkModel] {
        #if DEBUG
        if let injected = injectedFetchFailure {
            if injectedFetchFailureIsOneShot { injectedFetchFailure = nil }
            throw injected
        }
        #endif
        return try modelContext.fetch(descriptor)
    }

    /// Fetches the single model with the given unique `id` (nil when absent). Throws on a fetch
    /// error so absence and failure stay distinguishable.
    private func firstModel(id: String) throws -> BookmarkModel? {
        var descriptor = FetchDescriptor<BookmarkModel>(
            predicate: #Predicate { $0.id == id }
        )
        descriptor.fetchLimit = 1
        return try fetchRows(descriptor).first
    }

    /// Runs a fetch and maps every row to a domain `Bookmark` (the `Sendable` value crossing the
    /// actor boundary).
    private func fetchDomain(_ descriptor: FetchDescriptor<BookmarkModel>) -> [Bookmark] {
        let rows = (try? modelContext.fetch(descriptor)) ?? []
        return rows.map { $0.toDomain() }
    }

    /// `fetchDomain` ordered by `addedAt` descending (see `addedAtDescending`).
    private func fetchDomainByAddedAt(_ descriptor: FetchDescriptor<BookmarkModel>) -> [Bookmark] {
        Self.addedAtDescending(fetchDomain(descriptor))
    }

    /// ASCII-style, non-localized case-insensitive substring test (Room `LIKE … COLLATE NOCASE`).
    /// Uses `range(of:options:.caseInsensitive)`, NOT `localizedStandardContains`.
    private func matchesCaseInsensitive(_ haystack: String?, _ needle: String) -> Bool {
        guard let haystack else { return false }
        return haystack.range(of: needle, options: .caseInsensitive) != nil
    }
}
