package com.example

import com.example.data.remote.FirebaseSyncManager
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The Firestore subtree is keyed by the anonymous Firebase uid, which outlives an X sign-out. If
 * X account A signs out and B signs in on the same device, B's pull must not import A's documents:
 * a document whose own `userId` field is present and differs from the requested user is dropped.
 * Documents with no `userId` field (never written by any shipped build) are still accepted.
 */
class CloudPullUserScopeTest {

    private fun fields(vararg extra: Pair<String, Any?>): Map<String, Any?> =
        mapOf<String, Any?>("id" to "b1", "createdAt" to 1_700_000_000_000L) + extra

    @Test
    fun `a document owned by the requested user is mapped`() {
        val bookmark = FirebaseSyncManager.bookmarkFromFields("userB", fields("userId" to "userB", "title" to "T"))
        assertEquals("b1", bookmark!!.id)
        assertEquals("userB", bookmark.userId)
        assertEquals("T", bookmark.title)
    }

    @Test
    fun `a document owned by another X account is dropped`() {
        assertNull(FirebaseSyncManager.bookmarkFromFields("userB", fields("userId" to "userA", "title" to "A's")))
    }

    @Test
    fun `a document without a userId field is kept and stamped with the requested user`() {
        val bookmark = FirebaseSyncManager.bookmarkFromFields("userB", fields("title" to "old doc"))
        assertEquals("userB", bookmark!!.userId)
    }

    @Test
    fun `a null or blank userId field counts as absent`() {
        assertEquals("userB", FirebaseSyncManager.bookmarkFromFields("userB", fields("userId" to null))!!.userId)
        assertEquals("userB", FirebaseSyncManager.bookmarkFromFields("userB", fields("userId" to ""))!!.userId)
    }

    @Test
    fun `a non-string userId is not treated as the requested users`() {
        // A corrupted/foreign type is "present and different" — fail closed rather than import it.
        assertNull(FirebaseSyncManager.bookmarkFromFields("userB", fields("userId" to 12345L)))
    }

    @Test
    fun `userId comparison is exact`() {
        assertNull(FirebaseSyncManager.bookmarkFromFields("userB", fields("userId" to "USERB")))
        assertNull(FirebaseSyncManager.bookmarkFromFields("userB", fields("userId" to " userB")))
    }

    @Test
    fun `a document without an id is dropped`() {
        assertNull(FirebaseSyncManager.bookmarkFromFields("u", mapOf("userId" to "u")))
    }

    // ── Mapping parity with the former DocumentSnapshot reads ────────────────

    @Test
    fun `fields map exactly as before including savedAt`() {
        val b = FirebaseSyncManager.bookmarkFromFields(
            "u",
            fields(
                "userId" to "u", "text" to "body", "title" to "T", "url" to "https://x.ai",
                "tags" to "[\"a\",\"b\"]", "isOcrScheduled" to true, "isAnalyzed" to true,
                "sourceType" to "ARXIV", "sourceId" to "1", "referenceCount" to 3L,
                "isDeepAnalyzed" to true, "deepSummary" to "deep", "savedAt" to 99L
            )
        )!!
        assertEquals("body", b.text)
        assertEquals(listOf("a", "b"), b.tags)
        assertTrue(b.isOcrScheduled && b.isAnalyzed && b.isDeepAnalyzed)
        assertEquals(com.example.domain.model.SourceType.ARXIV, b.sourceType)
        assertEquals(3, b.referenceCount)
        assertEquals(99L, b.savedAt)
        assertEquals(1_700_000_000_000L, b.createdAt)
    }

    @Test
    fun `defaults for missing fields, savedAt stays zero, unknown source type is null`() {
        val b = FirebaseSyncManager.bookmarkFromFields("u", fields("sourceType" to "NOPE"))!!
        assertEquals("", b.text)
        assertEquals(0L, b.savedAt)
        assertEquals(1, b.referenceCount)
        assertNull(b.sourceType)
        assertTrue(b.tags.isEmpty())
    }

    @Test
    fun `favourite saved-for-later and space are read back`() {
        val b = FirebaseSyncManager.bookmarkFromFields(
            "u", fields("isFavorite" to true, "isSavedForLater" to true, "spaceId" to "space_9")
        )!!
        assertTrue(b.isFavorite)
        assertTrue(b.isSavedForLater)
        assertEquals("space_9", b.spaceId)
    }

    @Test
    fun `curation fields default to unset when the document has none`() {
        val b = FirebaseSyncManager.bookmarkFromFields("u", fields("spaceId" to null))!!
        assertEquals(false, b.isFavorite)
        assertEquals(false, b.isSavedForLater)
        assertNull(b.spaceId)
    }

    @Test
    fun `numeric fields accept any Number type`() {
        val b = FirebaseSyncManager.bookmarkFromFields("u", fields("savedAt" to 7, "referenceCount" to 2.0))!!
        assertEquals(7L, b.savedAt)
        assertEquals(2, b.referenceCount)
    }
}
