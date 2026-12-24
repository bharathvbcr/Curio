package com.example.data.local

import androidx.room.Dao
import androidx.room.Insert
import androidx.room.OnConflictStrategy
import androidx.room.Query
import androidx.room.Transaction
import kotlinx.coroutines.flow.Flow

@Dao
interface BookmarkDao {
    @Query("SELECT * FROM bookmarks WHERE userId = :userId ORDER BY createdAt DESC")
    fun getBookmarks(userId: String): Flow<List<BookmarkEntity>>

    /** All bookmarks across users, newest first. */
    @Query("SELECT * FROM bookmarks ORDER BY createdAt DESC")
    fun observeAll(): Flow<List<BookmarkEntity>>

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
        ORDER BY createdAt DESC
        """
    )
    fun search(userId: String, query: String): Flow<List<BookmarkEntity>>

    /** Bookmarks in a given category. */
    @Query("SELECT * FROM bookmarks WHERE userId = :userId AND category = :category ORDER BY createdAt DESC")
    fun byCategory(userId: String, category: String): Flow<List<BookmarkEntity>>

    /** Distinct non-null categories present for a user. */
    @Query("SELECT DISTINCT category FROM bookmarks WHERE userId = :userId AND category IS NOT NULL ORDER BY category")
    fun categories(userId: String): Flow<List<String>>

    /** Bookmarks not yet enriched (no AI analysis or summary) — drives foreground enrichment. */
    @Query("SELECT * FROM bookmarks WHERE userId = :userId AND (isAnalyzed = 0 OR summary IS NULL OR summary = '')")
    suspend fun unenriched(userId: String): List<BookmarkEntity>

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

    @Query("SELECT * FROM bookmarks WHERE sourceId = :sourceId AND userId = :userId LIMIT 1")
    suspend fun getBookmarkBySourceId(sourceId: String, userId: String): BookmarkEntity?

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

    /**
     * Atomically swaps the [createdAt] timestamps of two bookmarks so that ordering changes are
     * never visible as a partial state. Without [@Transaction] the two UPDATEs run in separate
     * SQLite statements and a concurrent reader could observe the intermediate state where both
     * items temporarily share the same timestamp (TOCTOU).
     */
    @Transaction
    suspend fun swapCreatedAt(id1: String, ts1: Long, id2: String, ts2: Long) {
        updateCreatedAt(id1, ts2)
        updateCreatedAt(id2, ts1)
    }

    /** Every bookmark on the device, across users — retained for diagnostics/testing. */
    @Query("SELECT * FROM bookmarks")
    suspend fun getAllBookmarksDirect(): List<BookmarkEntity>

    /** Bounded `(id, url)` projection for background stale-link sweeps — avoids full-table scans. */
    @Query(
        "SELECT id, url FROM bookmarks WHERE url IS NOT NULL AND TRIM(url, ' ' || char(9) || char(10) || char(13)) != '' LIMIT :limit"
    )
    suspend fun getBookmarkUrlsForSweep(limit: Int): List<BookmarkUrlRow>

    /** One user's bookmarks (filter pushed into SQL instead of loading every row into memory). */
    @Query("SELECT * FROM bookmarks WHERE userId = :userId ORDER BY createdAt DESC")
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

    @Query("UPDATE bookmarks SET referenceCount = referenceCount + 1 WHERE sourceId = :sourceId AND userId = :userId")
    suspend fun incrementReferenceCount(sourceId: String, userId: String)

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

    /**
     * Alternative batch API that takes parallel id and embedding lists (build-16 / Task 4).
     * Delegates to [upsertEmbeddingForBookmark] inside a single [@Transaction] — same O(1) WAL
     * flush guarantee as [updateEmbeddings]. Callers that collect ids and embeddings as separate
     * lists (e.g. [EmbeddingIndexWorker]) can use this directly.
     *
     * Fails loudly on length mismatch: zip() used to silently truncate, dropping embeddings
     * (or ids) without any error — an invisible data-loss path during index rebuilds.
     */
    @Transaction
    suspend fun batchUpdateEmbeddings(ids: List<String>, embeddings: List<ByteArray>) {
        require(ids.size == embeddings.size) {
            "batchUpdateEmbeddings: ${ids.size} ids vs ${embeddings.size} embeddings"
        }
        ids.zip(embeddings).forEach { (id, emb) -> upsertEmbeddingForBookmark(id, emb) }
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
        ORDER BY b.createdAt DESC
        """
    )
    suspend fun getAllUnembedded(userId: String): List<BookmarkEntity>

    @Query("SELECT * FROM bookmarks WHERE id IN (:ids)")
    suspend fun getBookmarksByIds(ids: List<String>): List<BookmarkEntity>

    @Query("SELECT * FROM bookmarks WHERE userId = :userId AND (spaceId IS NULL OR spaceId = '')")
    suspend fun getUnfiledBookmarks(userId: String): List<BookmarkEntity>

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

data class IdEmbeddingRow(val id: String, val embedding: ByteArray?)

data class SpaceEmbeddingRow(val id: String, val spaceId: String?, val embedding: ByteArray?)

data class BookmarkUrlRow(val id: String, val url: String)
