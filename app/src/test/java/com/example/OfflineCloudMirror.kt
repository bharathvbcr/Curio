package com.example

import com.example.data.remote.BookmarkCloudMirror
import com.example.data.remote.CloudPullSnapshot
import com.example.domain.model.Bookmark

/**
 * An empty cloud that answers immediately. Repository tests that are not about the mirror use this
 * instead of `FirebaseSyncManager`, whose anonymous sign-in reaches the live Firebase endpoint and
 * then waits out the repository's 15 s timeout on every pull and push.
 */
class OfflineCloudMirror : BookmarkCloudMirror {
    override suspend fun pushBookmark(userId: String, bookmark: Bookmark) = Unit
    override suspend fun pushBookmarks(userId: String, bookmarks: List<Bookmark>) = Unit
    override suspend fun pullBookmarks(userId: String) = CloudPullSnapshot(emptyList(), emptyMap())
    override suspend fun deleteBookmarks(ids: List<String>) = Unit
}
