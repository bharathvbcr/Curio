package com.example.data.local

import androidx.room.Dao
import androidx.room.Insert
import androidx.room.OnConflictStrategy
import androidx.room.Query
import androidx.room.Transaction
import kotlinx.coroutines.flow.Flow

/**
 * Bind-variable ceiling for `IN (...)` collections. Room expands each list item into a
 * separate SQL parameter; legacy SQLite builds fail at 999 ("too many SQL variables").
 * 500 keeps every statement safe on all supported devices with ample headroom.
 */
internal const val SQLITE_IN_CHUNK = 500

/**
 * Library "date added" ordering, newest first: a persisted `savedAt`, else `createdAt` — the SQL
 * twin of [com.example.domain.model.Bookmark.addedAt] (iOS `Bookmark.addedAt`). Used by every list
 * query below so the feed, search and category views agree on one order.
 */
internal const val ADDED_AT_DESC = "CASE WHEN savedAt != 0 THEN savedAt ELSE createdAt END DESC"

/** Id prefix of bookmarks the user added by hand (not imported from X). The one owner of this literal. */
internal const val MANUAL_BOOKMARK_ID_PREFIX = "manual_"

/**
 * The characters `TRIM` strips when deciding a note / Space id is "blank": space, tab, LF, VT, FF,
 * CR. This is the ONE blank rule for the sweeper. Any other Unicode whitespace (NBSP, EM SPACE,
 * U+0085, the U+001C..U+001F separators) is content, so a row holding only those counts as curated
 * and is kept — the fail-safe direction for an irreversible delete.
 */
private const val BLANK_CHARS = "' ' || char(9, 10, 11, 12, 13)"

/**
 * The single definition of "the stale-link sweeper may probe and delete this row": not a favourite,
 * not saved for later, no note, no Space, and not a `manual_` row. [BookmarkDao.getSweepableBookmarks]
 * (selection) and [BookmarkDao.deleteIfStillSweepable] (the re-check at delete time) both embed it,
 * so the two can never disagree about a row. `SUBSTR` + `<>` rather than `LIKE` because `_` is a
 * LIKE wildcard.
 */
internal const val SWEEPABLE_ROW_SQL =
    "isFavorite = 0 AND isSavedForLater = 0 " +
        "AND (notes IS NULL OR TRIM(notes, $BLANK_CHARS) = '') " +
        "AND (spaceId IS NULL OR TRIM(spaceId, $BLANK_CHARS) = '') " +
        "AND SUBSTR(id, 1, LENGTH('$MANUAL_BOOKMARK_ID_PREFIX')) <> '$MANUAL_BOOKMARK_ID_PREFIX'"

@Dao
interface BookmarkDao {
    @Query("SELECT * FROM bookmarks WHERE userId = :userId ORDER BY $ADDED_AT_DESC")
    fun getBookmarks(userId: String): Flow<List<BookmarkEntity>>

    /**
     * Full-text-ish search across raw text, OCR text, summary and title.
     * `COLLATE NOCASE` makes matching case-insensitive (ASCII), so "attention" also finds
     * "Attention" — SQLite's LIKE is otherwise case-sensitive for these columns. The repository
     * escapes `%`, `_` and `\` in the query and the `ESCAPE '\'` clause here makes those
     * escapes literal — otherwise user input like "100%" silently matches everything.
     */
    @Query(
        """
        SELECT * FROM bookmarks
        WHERE userId = :userId AND (
            text LIKE '%' || :query || '%' COLLATE NOCASE ESCAPE '\' OR
            ocrText LIKE '%' || :query || '%' COLLATE NOCASE ESCAPE '\' OR
            summary LIKE '%' || :query || '%' COLLATE NOCASE ESCAPE '\' OR
            title LIKE '%' || :query || '%' COLLATE NOCASE ESCAPE '\'
        )
        ORDER BY $ADDED_AT_DESC
        """
    )
    fun search(userId: String, query: String): Flow<List<BookmarkEntity>>

    @Insert(onConflict = OnConflictStrategy.REPLACE)
    suspend fun insertBookmarks(bookmarks: List<BookmarkEntity>)

    @Query("DELETE FROM bookmarks WHERE userId = :userId")
    suspend fun deleteBookmarkRowsByUser(userId: String)

    @Query("DELETE FROM bookmark_embeddings WHERE userId = :userId")
    suspend fun deleteEmbeddingsByUser(userId: String)

    @Transaction
    suspend fun clearBookmarks(userId: String) {
        deleteBookmarkRowsByUser(userId)
        deleteEmbeddingsByUser(userId)
    }

    @Query("SELECT * FROM bookmarks WHERE id = :id")
    suspend fun getBookmarkById(id: String): BookmarkEntity?

    @Query("SELECT * FROM bookmarks WHERE id = :id AND userId = :userId")
    suspend fun getBookmarkByIdForUser(id: String, userId: String): BookmarkEntity?

    @Query("SELECT * FROM bookmarks WHERE userId = :userId AND sourceId IS NOT NULL")
    suspend fun getBookmarksWithSourceId(userId: String): List<BookmarkEntity>

    @Query("UPDATE bookmarks SET summary = :summary, tags = :tags, category = :category, isAnalyzed = :isAnalyzed, entities = :entities WHERE id = :id")
    suspend fun updateAnalysis(id: String, summary: String?, tags: String?, category: String?, isAnalyzed: Boolean, entities: String?)

    @Query("UPDATE bookmarks SET ocrText = :ocrText, isOcrScheduled = :isOcrScheduled WHERE id = :id")
    suspend fun updateOcr(id: String, ocrText: String?, isOcrScheduled: Boolean)

    @Query("DELETE FROM bookmarks WHERE id IN (:ids)")
    suspend fun deleteBookmarkRows(ids: List<String>)

    @Query("DELETE FROM bookmark_embeddings WHERE bookmarkId IN (:ids)")
    suspend fun deleteEmbeddingsByIds(ids: List<String>)

    @Transaction
    suspend fun deleteBookmarks(ids: List<String>) {
        if (ids.isEmpty()) return
        deleteBookmarkRows(ids)
        deleteEmbeddingsByIds(ids)
    }

    /**
     * One page of the stale-link sweeper's candidates for one signed-in user, in id order after
     * [afterId]: that user's rows with a non-blank URL that [SWEEPABLE_ROW_SQL] allows it to probe
     * (the sweeper still filters by URL scheme / public host). Another user's rows are never
     * selected. An `(id, url)` projection, so a sweep never loads whole rows; a negative [limit]
     * means no cap.
     */
    @Query(
        "SELECT id, url FROM bookmarks WHERE userId = :userId AND id > :afterId AND url IS NOT NULL " +
            "AND TRIM(url, $BLANK_CHARS) <> '' AND $SWEEPABLE_ROW_SQL ORDER BY id LIMIT :limit"
    )
    suspend fun getSweepableBookmarks(userId: String, afterId: String = "", limit: Int = -1): List<BookmarkUrlRow>

    /** The row half of [deleteIfStillSweepable]; never call it alone, it leaves the vector behind. */
    @Query("DELETE FROM bookmarks WHERE userId = :userId AND id = :id AND url = :url AND $SWEEPABLE_ROW_SQL")
    suspend fun deleteRowIfStillSweepable(id: String, url: String, userId: String): Int

    /**
     * The stale-link sweeper's delete: removes the row (and its stored embedding) ONLY if it belongs
     * to [userId], is still the one that was probed (same [url]) and still satisfies
     * [SWEEPABLE_ROW_SQL] — the very predicate that selected it. The selection happens minutes before
     * the delete, so this re-checks atomically. A different user matches nothing. Returns the number
     * of rows removed (0 or 1).
     */
    @Transaction
    suspend fun deleteIfStillSweepable(id: String, url: String, userId: String): Int {
        val removed = deleteRowIfStillSweepable(id, url, userId)
        if (removed > 0) deleteEmbedding(id)
        return removed
    }

    @Query("UPDATE bookmarks SET category = :category WHERE id IN (:ids)")
    suspend fun updateCategoryForIds(ids: List<String>, category: String)

    /** Files (or unfiles, when [spaceId] is null) a set of bookmarks into a Space. */
    @Query("UPDATE bookmarks SET spaceId = :spaceId WHERE id IN (:ids)")
    suspend fun updateSpaceForIds(ids: List<String>, spaceId: String?)

    /** Clears membership for every bookmark in a Space — used when a Space is deleted. */
    @Query("UPDATE bookmarks SET spaceId = NULL WHERE spaceId = :spaceId")
    suspend fun clearSpace(spaceId: String)

    @Query("UPDATE bookmarks SET createdAt = :createdAt WHERE id = :id")
    suspend fun updateCreatedAt(id: String, createdAt: Long)

    /** Smallest persisted (non-zero) `savedAt` for a user, or null when none is stamped yet. */
    @Query("SELECT MIN(savedAt) FROM bookmarks WHERE userId = :userId AND savedAt != 0")
    suspend fun oldestSavedAt(userId: String): Long?

    /** Largest persisted (non-zero) `savedAt` for a user, or null when none is stamped yet. */
    @Query("SELECT MAX(savedAt) FROM bookmarks WHERE userId = :userId AND savedAt != 0")
    suspend fun newestSavedAt(userId: String): Long?

    @Query("UPDATE bookmarks SET savedAt = :savedAt WHERE id = :id")
    suspend fun updateSavedAt(id: String, savedAt: Long)

    /**
     * Atomically swaps the date-added position ([ADDED_AT_DESC]) of two bookmarks so that
     * ordering changes are never visible as a partial state. Without [@Transaction] the two
     * UPDATEs run in separate SQLite statements and a concurrent reader could observe the
     * intermediate state where both items temporarily share the same timestamp (TOCTOU).
     * [ts1]/[ts2] are the callers' current `addedAt` values; the swap writes them into `savedAt`
     * (never `createdAt`, which is the post time exported to citations).
     */
    @Transaction
    suspend fun swapAddedAt(id1: String, ts1: Long, id2: String, ts2: Long) {
        updateSavedAt(id1, ts2)
        updateSavedAt(id2, ts1)
    }

    /**
     * Every bookmark on the device, across users, unfiltered. The stale-link sweeper no longer
     * uses this (it reads [getSweepableBookmarks]); it remains for tests that need the raw table.
     */
    @Query("SELECT * FROM bookmarks")
    suspend fun getAllBookmarksDirect(): List<BookmarkEntity>

    /** One user's bookmarks (filter pushed into SQL instead of loading every row into memory). */
    @Query("SELECT * FROM bookmarks WHERE userId = :userId ORDER BY $ADDED_AT_DESC")
    suspend fun getBookmarksByUserDirect(userId: String): List<BookmarkEntity>

    @Query("""
        UPDATE bookmarks SET
            sourceType = :sourceType,
            sourceId = :sourceId,
            sourceTitle = :sourceTitle,
            sourceAuthors = :sourceAuthors,
            sourceAbstract = :sourceAbstract,
            sourceExtra = :sourceExtra,
            referenceCount = :referenceCount
        WHERE id = :id
    """)
    suspend fun updateSourceInfo(
        id: String,
        sourceType: String?,
        sourceId: String?,
        sourceTitle: String?,
        sourceAuthors: String?,
        sourceAbstract: String?,
        sourceExtra: String?,
        referenceCount: Int
    )

    /**
     * Reads a user's source-bearing rows, lets [plan] fold the duplicates, and applies the result
     * — all in ONE transaction. Atomic by construction: a crash or constraint failure between
     * the keeper upsert and the duplicate delete rolls both back, so a merge can never lose rows
     * (the old flow updated the keeper, then deleted, as separate statements). Reading inside the
     * transaction also means a concurrent edit cannot be overwritten by a stale snapshot.
     * [plan] runs while the transaction is open: keep it pure and quick.
     */
    @Transaction
    suspend fun foldBySource(userId: String, plan: (List<BookmarkEntity>) -> SourceFoldPlan): SourceFoldPlan {
        val result = plan(getBookmarksWithSourceId(userId))
        applyFold(result)
        return result
    }

    /**
     * Writes a fold inside the caller's transaction: keepers upserted, a keeper without a stored
     * embedding adopts the first one among the rows folded into it, then the duplicates (and their
     * embeddings) are deleted.
     */
    private suspend fun applyFold(plan: SourceFoldPlan) {
        if (plan.keepers.isNotEmpty()) insertBookmarks(plan.keepers)
        plan.foldedInto.forEach { (keeperId, donorIds) ->
            donorIds.forEach { adoptEmbeddingIfMissing(keeperId, it) }
        }
        plan.dropIds.chunked(SQLITE_IN_CHUNK).forEach { deleteBookmarks(it) }
    }

    /** Copies [donorId]'s embedding to [keeperId] unless the keeper already has one. */
    @Query(
        """
        INSERT OR IGNORE INTO bookmark_embeddings (bookmarkId, userId, embedding)
        SELECT :keeperId, userId, embedding FROM bookmark_embeddings WHERE bookmarkId = :donorId
        """
    )
    suspend fun adoptEmbeddingIfMissing(keeperId: String, donorId: String)

    /**
     * Read-merge-write in ONE transaction: loads the stored rows among [ids], hands them to [merge]
     * and upserts what it returns. The write lock is taken before the read, so an edit made while
     * the merge runs waits for the commit and lands on top of the merged row instead of being
     * overwritten by the stale copy the merge started from (the sync paths used to read, merge and
     * write as three separate statements). [merge] runs inside the transaction: keep it quick and
     * touch only the database (the stored embeddings of the rows are not part of them; a merge that
     * invalidates one deletes it itself, in this transaction). A throw rolls back and writes nothing. Returns the rows written.
     */
    @Transaction
    suspend fun upsertMerged(
        ids: List<String>,
        merge: suspend (existing: List<BookmarkEntity>) -> List<BookmarkEntity>
    ): List<BookmarkEntity> {
        val merged = merge(ids.chunked(SQLITE_IN_CHUNK).flatMap { getBookmarksByIds(it) })
        if (merged.isNotEmpty()) insertBookmarks(merged)
        return merged
    }

    /**
     * [foldBySource] for an explicit set of rows: reads [ids], lets [plan] fold them, and applies the
     * result in ONE transaction — the keeper upsert and the duplicate deletes commit together or
     * not at all. Backs the single-pair merge (`resolveSource` collapsing a freshly resolved row
     * into the one that already holds its source).
     */
    @Transaction
    suspend fun foldByIds(ids: List<String>, plan: (List<BookmarkEntity>) -> SourceFoldPlan): SourceFoldPlan {
        val result = plan(ids.chunked(SQLITE_IN_CHUNK).flatMap { getBookmarksByIds(it) })
        applyFold(result)
        return result
    }

    @Query(
        """
        INSERT OR REPLACE INTO bookmark_embeddings (bookmarkId, userId, embedding)
        SELECT id, userId, :embedding FROM bookmarks WHERE id = :id
        """
    )
    suspend fun upsertEmbeddingForBookmark(id: String, embedding: ByteArray)

    @Query("DELETE FROM bookmark_embeddings WHERE bookmarkId = :id")
    suspend fun deleteEmbedding(id: String)

    suspend fun updateEmbedding(id: String, embedding: ByteArray?) {
        if (embedding == null) {
            deleteEmbedding(id)
        } else {
            upsertEmbeddingForBookmark(id, embedding)
        }
    }

    /**
     * Bulk-write embeddings inside a single SQLite transaction (perf-14).
     * Amortises per-statement transaction overhead: N individual [updateEmbedding] calls each
     * open+commit their own transaction, whereas a single [@Transaction] wraps them all in one,
     * cutting WAL flush overhead from O(N) to O(1). Writes only to `bookmark_embeddings`, so
     * `bookmarks` Flow observers are never invalidated.
     */
    @Transaction
    suspend fun updateEmbeddings(updates: List<Pair<String, ByteArray>>) {
        updates.forEach { (id, vec) -> upsertEmbeddingForBookmark(id, vec) }
    }

    @Query("SELECT bookmarkId AS id, embedding FROM bookmark_embeddings WHERE userId = :userId")
    suspend fun getIdsAndEmbeddings(userId: String): List<IdEmbeddingRow>

    /**
     * id + Space membership + embedding for every embedded bookmark — the input to the
     * embedding-driven auto-organiser ([com.example.data.embedding.SemanticOrganizer]). A null
     * [SpaceEmbeddingRow.spaceId] marks an unfiled card (an organisation candidate); non-null rows
     * define each Space's semantic centroid.
     */
    @Query(
        """
        SELECT b.id, b.spaceId, e.embedding
        FROM bookmarks b
        INNER JOIN bookmark_embeddings e ON b.id = e.bookmarkId
        WHERE b.userId = :userId
        """
    )
    suspend fun getSpaceEmbeddings(userId: String): List<SpaceEmbeddingRow>

    /** Analyzed bookmarks that still lack an embedding — the charging-time backfill work list. */
    @Query(
        """
        SELECT b.* FROM bookmarks b
        WHERE b.isAnalyzed = 1
          AND b.userId = :userId
          AND NOT EXISTS (SELECT 1 FROM bookmark_embeddings e WHERE e.bookmarkId = b.id)
        LIMIT 200
        """
    )
    suspend fun getUnembedded(userId: String): List<BookmarkEntity>

    /**
     * Every bookmark that still lacks an embedding, regardless of analysis state — the work list for
     * the user-initiated "Embed All Bookmarks" action. Unlike [getUnembedded], this is not restricted
     * to analyzed items (embedding falls back to the raw text) and is uncapped so a single tap embeds
     * the whole library rather than an arbitrary first-N window. Ordered newest-first for stable,
     * user-meaningful progress.
     */
    @Query(
        """
        SELECT b.* FROM bookmarks b
        WHERE b.userId = :userId
          AND NOT EXISTS (SELECT 1 FROM bookmark_embeddings e WHERE e.bookmarkId = b.id)
        ORDER BY $ADDED_AT_DESC
        """
    )
    suspend fun getAllUnembedded(userId: String): List<BookmarkEntity>

    @Query("SELECT * FROM bookmarks WHERE id IN (:ids)")
    suspend fun getBookmarksByIds(ids: List<String>): List<BookmarkEntity>

    /** Drops every stored embedding — used when switching embedding model/dimensions. */
    @Query("DELETE FROM bookmark_embeddings")
    suspend fun clearAllEmbeddings()

    @Query("UPDATE bookmarks SET isDeepAnalyzed = :isDeepAnalyzed, deepSummary = :deepSummary WHERE id = :id")
    suspend fun updateDeepSummary(id: String, deepSummary: String?, isDeepAnalyzed: Boolean)

    @Query("UPDATE bookmarks SET isFavorite = :isFavorite WHERE id = :id")
    suspend fun updateFavorite(id: String, isFavorite: Boolean)

    @Query("UPDATE bookmarks SET isFavorite = :isFavorite WHERE id = :id AND userId = :userId")
    suspend fun updateFavoriteForUser(id: String, userId: String, isFavorite: Boolean): Int

    @Query("UPDATE bookmarks SET isSavedForLater = :isSavedForLater WHERE id = :id")
    suspend fun updateSavedForLater(id: String, isSavedForLater: Boolean)

    @Query("UPDATE bookmarks SET notes = :notes WHERE id = :id")
    suspend fun updateNotes(id: String, notes: String?)

    @Query("UPDATE bookmarks SET notes = :notes WHERE id = :id AND userId = :userId")
    suspend fun updateNotesForUser(id: String, userId: String, notes: String?): Int
}

/**
 * Outcome of a source fold: the merged [keepers] to upsert and, per keeper id, the ids of the rows
 * [foldedInto] it (in fold order: the first one with an embedding supplies it to a keeper without).
 */
data class SourceFoldPlan(val keepers: List<BookmarkEntity>, val foldedInto: Map<String, List<String>>) {
    /** Every row the fold removes. */
    val dropIds: List<String> get() = foldedInto.values.flatten()

    companion object {
        val EMPTY = SourceFoldPlan(emptyList(), emptyMap())
    }
}

data class IdEmbeddingRow(val id: String, val embedding: ByteArray?)

data class SpaceEmbeddingRow(val id: String, val spaceId: String?, val embedding: ByteArray?)

data class BookmarkUrlRow(val id: String, val url: String)
