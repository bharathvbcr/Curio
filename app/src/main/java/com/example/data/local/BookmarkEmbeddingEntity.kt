package com.example.data.local

import androidx.room.Entity
import androidx.room.Index
import androidx.room.PrimaryKey

/**
 * Dedicated storage for bookmark embedding vectors, separated from [BookmarkEntity] so feed,
 * search, and sync queries on `bookmarks` never read or discard multi-kilobyte BLOBs, and
 * background embedding writes never invalidate `bookmarks` Flow observers.
 *
 * Intentionally has NO `ON DELETE CASCADE` foreign key to `bookmarks`: `insertBookmarks` uses
 * `OnConflictStrategy.REPLACE` (which SQLite executes as DELETE + INSERT) and a cascade would
 * silently wipe stored embeddings during sync. Deletions are kept consistent atomically via
 * `@Transaction` helpers in [BookmarkDao.deleteBookmarks] and [BookmarkDao.clearBookmarks].
 */
@Entity(
    tableName = "bookmark_embeddings",
    indices = [
        Index(value = ["userId"])
    ]
)
data class BookmarkEmbeddingEntity(
    @PrimaryKey val bookmarkId: String,
    val userId: String,
    val embedding: ByteArray
) {
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is BookmarkEmbeddingEntity) return false
        return bookmarkId == other.bookmarkId &&
            userId == other.userId &&
            embedding.contentEquals(other.embedding)
    }

    override fun hashCode(): Int {
        var result = bookmarkId.hashCode()
        result = 31 * result + userId.hashCode()
        result = 31 * result + embedding.contentHashCode()
        return result
    }
}
