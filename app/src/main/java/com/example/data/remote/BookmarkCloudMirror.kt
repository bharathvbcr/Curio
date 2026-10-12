package com.example.data.remote

import com.example.domain.model.Bookmark

/** One pull result: rows plus each document's server-side modification stamp (for LWW). */
data class CloudPullSnapshot(
    val bookmarks: List<Bookmark>,
    /** doc id → Firestore `updatedAt` epoch ms; entries without a timestamp are absent. */
    val updatedAtById: Map<String, Long>
)

/**
 * Best-effort cloud mirror for bookmarks. Firestore ([FirebaseSyncManager]) is the production
 * implementation; the seam lets repository tests record what would be pushed and deleted. Mirrors
 * iOS `BookmarkCloudMirror`. Every operation is resilient: it logs and swallows failures.
 */
interface BookmarkCloudMirror {
    suspend fun pushBookmark(userId: String, bookmark: Bookmark)
    suspend fun pushBookmarks(userId: String, bookmarks: List<Bookmark>)
    suspend fun pullBookmarks(userId: String): CloudPullSnapshot
    suspend fun deleteBookmarks(ids: List<String>)
}
