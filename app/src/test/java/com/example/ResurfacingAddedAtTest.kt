package com.example

import com.example.domain.model.Bookmark
import com.example.ui.BookmarkViewModel
import com.example.ui.DigestController
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * "Saved" means [Bookmark.addedAt] (the date added to the library — a persisted `savedAt`, else the
 * post's `createdAt`). Rediscover and the weekly digest used to select and order on the raw
 * `createdAt` while the cards showed "saved N ago" from `addedAt`, so a year-old post bookmarked
 * yesterday was offered for rediscovery and left out of this week's digest.
 */
class ResurfacingAddedAtTest {

    private val day = 24L * 60 * 60 * 1000
    private val now = 1_000 * day

    private fun b(
        id: String,
        createdAt: Long,
        savedAt: Long = 0,
        url: String? = "https://example.com/$id",
        favorite: Boolean = false
    ) = Bookmark(id = id, text = "t $id", createdAt = createdAt, userId = "u", url = url, isFavorite = favorite, savedAt = savedAt)

    // ── Rediscover ───────────────────────────────────────────────────────────

    @Test
    fun `an old post bookmarked yesterday is not offered for rediscovery`() {
        val freshSave = b("fresh-save", createdAt = now - 400 * day, savedAt = now - 1 * day)
        val oldSave = b("old-save", createdAt = now - 20 * day, savedAt = now - 20 * day)

        assertEquals(listOf("old-save"), BookmarkViewModel.rediscoverCandidates(listOf(freshSave, oldSave), now).map { it.id })
    }

    @Test
    fun `a recent post bookmarked long ago is offered for rediscovery`() {
        val longSaved = b("long-saved", createdAt = now - 1 * day, savedAt = now - 60 * day)

        assertEquals(listOf("long-saved"), BookmarkViewModel.rediscoverCandidates(listOf(longSaved), now).map { it.id })
    }

    @Test
    fun `rediscovery is ordered oldest-saved first by addedAt`() {
        val a = b("a", createdAt = now - 30 * day, savedAt = now - 20 * day)    // addedAt -20d
        val bk = b("b", createdAt = now - 25 * day)                              // addedAt -25d (fallback)
        val c = b("c", createdAt = now - 90 * day, savedAt = now - 15 * day)    // addedAt -15d

        assertEquals(listOf("b", "a", "c"), BookmarkViewModel.rediscoverCandidates(listOf(a, bk, c), now).map { it.id })
    }

    @Test
    fun `rows without a savedAt fall back to createdAt exactly as before`() {
        val old = b("old", createdAt = now - 30 * day)
        val newer = b("newer", createdAt = now - 15 * day)
        val tooNew = b("too-new", createdAt = now - 13 * day)

        assertEquals(listOf("old", "newer"), BookmarkViewModel.rediscoverCandidates(listOf(newer, tooNew, old), now).map { it.id })
    }

    @Test
    fun `the two week boundary is inclusive and starred or linkless saves are excluded`() {
        val exactly = b("exactly", createdAt = now - 14 * day)
        val starred = b("starred", createdAt = now - 40 * day, favorite = true)
        val noUrl = b("no-url", createdAt = now - 40 * day, url = null)
        val blankUrl = b("blank-url", createdAt = now - 40 * day, url = "  ")

        assertEquals(listOf("exactly"), BookmarkViewModel.rediscoverCandidates(listOf(exactly, starred, noUrl, blankUrl), now).map { it.id })
    }

    @Test
    fun `an empty library has nothing to rediscover`() {
        assertTrue(BookmarkViewModel.rediscoverCandidates(emptyList(), now).isEmpty())
    }

    // ── Weekly digest ────────────────────────────────────────────────────────

    @Test
    fun `an old post bookmarked this week is in the digest`() {
        val freshSave = b("fresh-save", createdAt = now - 400 * day, savedAt = now - 2 * day)

        assertEquals(listOf("fresh-save"), DigestController.recentSaves(listOf(freshSave), now).map { it.id })
    }

    @Test
    fun `a post from this week bookmarked long ago is not in the digest`() {
        val longSaved = b("long-saved", createdAt = now - 1 * day, savedAt = now - 60 * day)

        assertTrue(DigestController.recentSaves(listOf(longSaved), now).isEmpty())
    }

    @Test
    fun `legacy rows fall back to createdAt and the seven day edge is inclusive`() {
        val inside = b("inside", createdAt = now - 7 * day)
        val outside = b("outside", createdAt = now - 7 * day - 1)

        assertEquals(listOf("inside"), DigestController.recentSaves(listOf(inside, outside), now).map { it.id })
    }

    @Test
    fun `the digest keeps the library order`() {
        val first = b("first", createdAt = now - 3 * day)
        val second = b("second", createdAt = now - 1 * day)

        assertEquals(listOf("first", "second"), DigestController.recentSaves(listOf(first, second), now).map { it.id })
    }
}
