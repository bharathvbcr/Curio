package com.example.domain.repo

import com.example.domain.model.Bookmark
import com.example.domain.model.Space
import com.example.domain.model.SpaceRules
import com.example.domain.model.SourceType
import kotlinx.coroutines.flow.Flow

interface BookmarkRepository {
    fun getBookmarksFlow(userId: String): Flow<List<Bookmark>>
    suspend fun getBookmarkById(id: String): Bookmark?
    suspend fun getBookmarkById(id: String, userId: String): Bookmark? =
        getBookmarkById(id)?.takeIf { it.userId == userId }
    /** Searches bookmarks by keyword across text, title, summary, and OCR content for [userId].
     *  Returns all bookmarks ordered newest-first when [query] is blank. */
    suspend fun searchBookmarks(userId: String, query: String): List<Bookmark>
    suspend fun syncBookmarks(userId: String, fetchNextPage: Boolean = false): Result<Unit>
    suspend fun clearAll(userId: String)
    /** Cancels in-flight sync/cloud-mirror work for [userId] and wipes local bookmarks and spaces. */
    suspend fun clearLocalUserData(userId: String) = clearAll(userId)

    suspend fun updateAnalysisAndTags(
        id: String,
        summary: String?,
        category: String?,
        tags: List<String>,
        entities: String? = null
    )

    suspend fun updateOcrContent(id: String, ocrText: String?, isOcrScheduled: Boolean)
    suspend fun addBookmark(userId: String, text: String): Result<Bookmark>
    suspend fun deleteBookmarks(ids: List<String>)
    /** Re-inserts previously-deleted bookmarks verbatim (supports Undo). Embeddings are re-derived later. */
    suspend fun restoreBookmarks(bookmarks: List<Bookmark>)
    suspend fun updateCategoryForIds(ids: List<String>, category: String)
    suspend fun updateCreatedAt(id: String, createdAt: Long)
    /**
     * Atomically swaps the library (date-added) position of two bookmarks inside a single DB
     * transaction. [ts1]/[ts2] are the bookmarks' current [Bookmark.addedAt]; `createdAt` is untouched.
     */
    suspend fun swapAddedAt(id1: String, ts1: Long, id2: String, ts2: Long)

    // Phase 8: source resolution
    suspend fun updateSourceInfo(
        id: String,
        sourceType: SourceType?,
        sourceId: String?,
        sourceTitle: String?,
        sourceAuthors: String?,
        sourceAbstract: String?,
        sourceExtra: String?,
        referenceCount: Int = 1
    )
    /**
     * Folds [duplicateIds] into [keeperId] ([com.example.domain.model.BookmarkMerge]: notes, stars,
     * tags, Space and enrichment all survive), deletes them, and mirrors the keeper and the
     * deletions to the cloud. Atomic. Duplicates owned by another user than the keeper's are
     * ignored. Returns the merged keeper, or null when the keeper no longer exists.
     */
    suspend fun mergeDuplicates(keeperId: String, duplicateIds: List<String>): Bookmark?
    /**
     * Merges bookmarks of the same source ([com.example.domain.model.BookmarkMerge.sourceKey]:
     * type, Hugging Face kind and trimmed id — not the id alone) into one canonical entry, folding the dropped rows'
     * notes, stars, tags, Space and enrichment into it ([com.example.domain.model.BookmarkMerge])
     * and mirroring the result to the cloud. Atomic. Returns the number of rows removed.
     */
    suspend fun deduplicateBySource(userId: String): Int

    // Phase 10: embeddings
    suspend fun updateEmbedding(id: String, embedding: ByteArray)
    /** Bulk-write embeddings in a single SQLite transaction (perf-14). */
    suspend fun updateEmbeddings(updates: List<Pair<String, ByteArray>>)
    suspend fun getBookmarksWithEmbeddings(userId: String): List<Pair<String, ByteArray>>
    /** Analyzed bookmarks still lacking an embedding — drives the charging-time on-device backfill. */
    suspend fun getUnembeddedAnalyzed(userId: String): List<Bookmark>
    /** Every bookmark lacking an embedding, analyzed or not — the "Embed All Bookmarks" work list. */
    suspend fun getAllUnembedded(userId: String): List<Bookmark>
    /** Drops all stored embeddings (e.g. when switching embedding models / vector dimensions). */
    suspend fun clearAllEmbeddings()

    // Phase 9: deep analysis
    suspend fun updateDeepSummary(id: String, deepSummary: String)

    // Phase 12: personal curation
    suspend fun setFavorite(id: String, isFavorite: Boolean)
    suspend fun setFavorite(id: String, userId: String, isFavorite: Boolean) {
        if (getBookmarkById(id, userId) != null) setFavorite(id, isFavorite)
    }
    suspend fun setSavedForLater(id: String, isSavedForLater: Boolean)
    /** Sets (or clears, when [notes] is null/blank) the user's personal note on an entry. Local-only. */
    suspend fun updateNotes(id: String, notes: String?)
    suspend fun updateNotes(id: String, userId: String, notes: String?) {
        if (getBookmarkById(id, userId) != null) updateNotes(id, notes)
    }

    // Spaces: user-created collections
    fun getSpacesFlow(userId: String): Flow<List<Space>>
    suspend fun createSpace(
        userId: String,
        name: String,
        color: Long,
        icon: String,
        description: String = "",
        rules: SpaceRules = SpaceRules.EMPTY,
        isPinned: Boolean = false
    ): Space
    suspend fun updateSpace(
        id: String,
        name: String,
        color: Long,
        icon: String,
        description: String = "",
        rules: SpaceRules = SpaceRules.EMPTY,
        isPinned: Boolean = false
    )
    suspend fun deleteSpace(id: String)
    /** Pins (or unpins) a Space so it floats to the top of the list. */
    suspend fun setSpacePinned(id: String, pinned: Boolean)
    /** Files (or unfiles, when [spaceId] is null) the given bookmarks into a Space. */
    suspend fun assignToSpace(ids: List<String>, spaceId: String?)

    // Smart Spaces: rule-driven auto-filing
    /**
     * Files [bookmark] into the first auto-file Smart Space whose [SpaceRules] match it, returning
     * that Space's id (or null when nothing matches). Eligible sources are unfiled bookmarks and
     * those in AI category Spaces; a manual filing into a user Space is never overridden.
     */
    suspend fun fileByRules(bookmark: Bookmark): String?

    /**
     * Files every eligible bookmark matching [spaceId]'s rules into it, regardless of the Space's
     * auto-file toggle (the explicit "Apply rules now" / save action). Eligible = unfiled or in an
     * AI category Space. Returns the number filed.
     */
    suspend fun applySpaceRules(spaceId: String): Int

    /**
     * Backfill across all of [userId]'s auto-file Smart Spaces: every eligible bookmark is filed
     * into the best-matching Space. Idempotent and cheap; safe to call on every login. Returns the
     * number of bookmarks filed.
     */
    suspend fun applyRulesToLibrary(userId: String): Int

    /**
     * Ensures the canonical default Space for an AI [category] exists for [userId] (creating it from
     * [com.example.domain.model.CategorySpaces] the first time) and returns its id. Returns null when
     * [category] is blank. Idempotent — an existing Space (including one the user has since renamed)
     * is left untouched.
     */
    suspend fun ensureCategorySpace(userId: String, category: String): String?

    /**
     * Backfills Space membership for already-analysed bookmarks: any item that has an AI [category]
     * but no Space yet is filed into its category's default Space (created on demand). Idempotent and
     * cheap — only unfiled, categorised items are touched. Safe to call on every login.
     */
    suspend fun backfillCategorySpaces(userId: String)

    /**
     * Embedding-driven auto-organisation. Compares every unfiled bookmark's vector against each
     * Space's semantic centroid (the mean of its filed members): high-confidence matches are filed
     * automatically, cohesive clusters of the remainder become brand-new Spaces, and the
     * medium-confidence middle is returned as per-card [com.example.domain.model.SpaceSuggestion]s.
     * A no-op (returns [OrganizeResult.EMPTY]) when nothing is embedded/unfiled.
     */
    suspend fun organizeByEmbedding(userId: String): com.example.domain.model.OrganizeResult
}
