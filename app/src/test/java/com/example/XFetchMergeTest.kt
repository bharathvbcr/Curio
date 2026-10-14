package com.example

import com.example.data.local.BookmarkEntity
import com.example.data.local.TagCodec
import com.example.data.repo.BookmarkRepositoryImpl
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * X-fetch merge drops analysis only when the fresh post text is not the stored text.
 * Equality is exact: a trailing space and a decomposed e-acute are different bodies.
 */
class XFetchMergeTest {

    private val embedding = byteArrayOf(1, 2, 3, 4)

    private fun stored(text: String = "old body") = BookmarkEntity(
        id = "post-1",
        text = text,
        createdAt = 10L,
        userId = "u1",
        title = "Local title",
        url = "https://local.example/a",
        summary = "old summary",
        tags = TagCodec.encode(listOf("old", "tag")),
        category = "papers",
        ocrText = "ocr keep",
        isOcrScheduled = true,
        isAnalyzed = true,
        sourceType = "ARXIV",
        sourceId = "2401.00001",
        sourceTitle = "Attention",
        sourceAuthors = "Vaswani",
        sourceAbstract = "abstract",
        sourceExtra = "{}",
        referenceCount = 3,
        entities = """{"models":["old"]}""",
        isDeepAnalyzed = true,
        deepSummary = "deep old",
        embedding = embedding,
        isFavorite = true,
        isSavedForLater = true,
        spaceId = "space-1",
        notes = "keep me",
        updatedAt = 1000L,
        savedAt = 42L
    )

    private fun fresh(text: String) = BookmarkEntity(
        id = "post-1",
        text = text,
        createdAt = 99L,
        userId = "u1",
        title = "Fresh title",
        url = "https://fresh.example/b",
        imageUrl = "https://img.example/new",
        authorName = "New Name",
        savedAt = 7L
    )

    private fun merge(
        text: String,
        now: Long,
        storedText: String = "old body",
        storedUpdatedAt: Long = 1000L
    ): BookmarkEntity = BookmarkRepositoryImpl.mergeXFetch(
        fresh(text),
        stored(storedText).copy(updatedAt = storedUpdatedAt),
        now
    )

    private fun assertAnalysisCleared(merged: BookmarkEntity) {
        assertEquals(null, merged.summary)
        assertEquals(emptyList<String>(), TagCodec.decode(merged.tags))
        assertFalse(merged.isAnalyzed)
        assertEquals(null, merged.category)
        assertTrue(merged.embedding == null || merged.embedding!!.isEmpty())
        assertEquals(null, merged.entities)
        assertEquals(null, merged.deepSummary)
        assertFalse(merged.isDeepAnalyzed)
    }

    private fun assertAnalysisKept(merged: BookmarkEntity) {
        assertEquals("old summary", merged.summary)
        assertEquals(listOf("old", "tag"), TagCodec.decode(merged.tags))
        assertTrue(merged.isAnalyzed)
        assertEquals("papers", merged.category)
        assertTrue(merged.embedding!!.contentEquals(embedding))
        assertEquals("""{"models":["old"]}""", merged.entities)
        assertEquals("deep old", merged.deepSummary)
        assertTrue(merged.isDeepAnalyzed)
    }

    private fun assertCurationAndSourceKept(merged: BookmarkEntity, text: String) {
        assertEquals(text, merged.text)
        assertEquals("keep me", merged.notes)
        assertTrue(merged.isFavorite)
        assertTrue(merged.isSavedForLater)
        assertEquals("space-1", merged.spaceId)
        assertEquals(42L, merged.savedAt)
        assertEquals("Local title", merged.title)
        assertEquals("https://local.example/a", merged.url)
        assertEquals("ocr keep", merged.ocrText)
        assertTrue(merged.isOcrScheduled)
        assertEquals("ARXIV", merged.sourceType)
        assertEquals("2401.00001", merged.sourceId)
        assertEquals("Attention", merged.sourceTitle)
        assertEquals(3, merged.referenceCount)
    }

    @Test
    fun `a replaced post body drops the analysis and moves updatedAt to now`() {
        val merged = merge("new body", 1500L)
        assertAnalysisCleared(merged)
        assertCurationAndSourceKept(merged, "new body")
        assertEquals(1500L, merged.updatedAt)
        assertEquals("https://img.example/new", merged.imageUrl)
        assertEquals("New Name", merged.authorName)
    }

    @Test
    fun `an identical post body keeps the analysis and the stored stamp`() {
        val merged = merge("old body", 9000L)
        assertAnalysisKept(merged)
        assertCurationAndSourceKept(merged, "old body")
        assertEquals(1000L, merged.updatedAt)
    }

    @Test
    fun `a trailing space is a different body and the stamp moves when now equals it`() {
        val merged = merge("old body ", 1000L)
        assertAnalysisCleared(merged)
        assertCurationAndSourceKept(merged, "old body ")
        assertEquals(1001L, merged.updatedAt)
    }

    @Test
    fun `an equal cafe keeps the analysis and a decomposed e acute does not`() {
        val cafe = "caf\u00e9"
        val kept = merge(cafe, 9000L, storedText = cafe)
        assertAnalysisKept(kept)
        assertEquals("keep me", kept.notes)
        assertTrue(kept.isFavorite)
        assertEquals(1000L, kept.updatedAt)

        val dropped = merge("cafe\u0301", 1500L, storedText = cafe)
        assertAnalysisCleared(dropped)
        assertCurationAndSourceKept(dropped, "cafe\u0301")
        assertEquals(1500L, dropped.updatedAt)
    }

    @Test
    fun `an empty body keeps the analysis and a single space drops it`() {
        val kept = merge("", 9000L, storedText = "")
        assertAnalysisKept(kept)
        assertCurationAndSourceKept(kept, "")
        assertEquals(1000L, kept.updatedAt)

        val dropped = merge(" ", 1500L, storedText = "")
        assertAnalysisCleared(dropped)
        assertCurationAndSourceKept(dropped, " ")
        assertEquals(1500L, dropped.updatedAt)
    }

    @Test
    fun `a case change drops the analysis`() {
        val dropped = merge("old body", 1500L, storedText = "Old Body")
        assertAnalysisCleared(dropped)
        assertCurationAndSourceKept(dropped, "old body")
        assertEquals(1500L, dropped.updatedAt)
    }

    @Test
    fun `leading whitespace a nbsp and a spaces only body drop the analysis`() {
        val leading = merge(" old body", 1500L)
        assertAnalysisCleared(leading)
        assertCurationAndSourceKept(leading, " old body")

        val bothEnds = merge(" old body ", 1500L)
        assertAnalysisCleared(bothEnds)
        assertEquals(" old body ", bothEnds.text)

        val nbsp = "\u00A0"
        val paddedText = nbsp + "old body" + nbsp
        val padded = merge(paddedText, 1500L)
        assertAnalysisCleared(padded)
        assertCurationAndSourceKept(padded, paddedText)
        // Kotlin trim() removes NBSP, so a trim-then-compare would keep this body.
        assertEquals("old body", paddedText.trim())

        val onlySpaces = merge("   ", 1500L, storedText = "")
        assertAnalysisCleared(onlySpaces)
        assertCurationAndSourceKept(onlySpaces, "   ")
        assertEquals("", "   ".trim())

        val sameNbsp = merge("a" + nbsp + "b", 9000L, storedText = "a" + nbsp + "b")
        assertAnalysisKept(sameNbsp)
        assertEquals(1000L, sameNbsp.updatedAt)
    }

    @Test
    fun `a hundred thousand character body keeps analysis only when every character matches`() {
        val body = "a".repeat(100_000)
        val changed = body.dropLast(1) + "b"
        assertEquals(100_000, body.length)
        assertEquals(100_000, changed.length)
        assertNotEquals(body, changed)

        val kept = merge(body, 9000L, storedText = body)
        assertAnalysisKept(kept)
        assertCurationAndSourceKept(kept, body)
        assertEquals(1000L, kept.updatedAt)

        val dropped = merge(changed, 1500L, storedText = body)
        assertAnalysisCleared(dropped)
        assertCurationAndSourceKept(dropped, changed)
        assertEquals(1500L, dropped.updatedAt)
    }

    @Test
    fun `a nul in the middle drops the analysis and an identical nul keeps it`() {
        val withNul = "a\u0000b"
        assertEquals(3, withNul.length)
        assertNotEquals("ab", withNul)

        val dropped = merge("ab", 1500L, storedText = withNul)
        assertAnalysisCleared(dropped)
        assertCurationAndSourceKept(dropped, "ab")
        assertEquals(1500L, dropped.updatedAt)

        val kept = merge(withNul, 9000L, storedText = withNul)
        assertAnalysisKept(kept)
        assertCurationAndSourceKept(kept, withNul)
        assertEquals(1000L, kept.updatedAt)
    }

    @Test
    fun `an identical emoji keeps the analysis and dropping a skin tone scalar does not`() {
        val toned = "\uD83D\uDC4D\uD83C\uDFFD"
        val bare = "\uD83D\uDC4D"
        assertEquals(2, toned.codePointCount(0, toned.length))
        assertEquals(1, bare.codePointCount(0, bare.length))

        val kept = merge(toned, 9000L, storedText = toned)
        assertAnalysisKept(kept)
        assertCurationAndSourceKept(kept, toned)
        assertEquals(1000L, kept.updatedAt)

        val dropped = merge(bare, 1500L, storedText = toned)
        assertAnalysisCleared(dropped)
        assertCurationAndSourceKept(dropped, bare)
        assertEquals(1500L, dropped.updatedAt)
    }

    @Test
    fun `a case folded cafe drops the analysis`() {
        val lower = "caf\u00e9"
        val upper = "CAF\u00c9"
        assertTrue(upper.equals(lower, ignoreCase = true))
        assertNotEquals(upper, lower)

        val dropped = merge(upper, 1500L, storedText = lower)
        assertAnalysisCleared(dropped)
        assertCurationAndSourceKept(dropped, upper)
        assertEquals(1500L, dropped.updatedAt)
    }

    @Test
    fun `a clock behind the stored stamp still moves updatedAt forward`() {
        val merged = merge("new body", 500L)
        assertAnalysisCleared(merged)
        assertEquals(1001L, merged.updatedAt)
    }

    @Test
    fun `a clock equal to the stored stamp moves updatedAt to the next millisecond`() {
        val merged = merge("new body", 1000L)
        assertAnalysisCleared(merged)
        assertEquals(1001L, merged.updatedAt)
    }

    @Test
    fun `a negative clock still moves a positive stamp forward`() {
        val merged = merge("new body", -5L)
        assertAnalysisCleared(merged)
        assertEquals(1001L, merged.updatedAt)

        val minClock = merge("newer body", Long.MIN_VALUE)
        assertAnalysisCleared(minClock)
        assertEquals(1001L, minClock.updatedAt)
    }

    @Test
    fun `a stamp one below Long MAX_VALUE advances to Long MAX_VALUE`() {
        val merged = merge("new body", 0L, storedUpdatedAt = Long.MAX_VALUE - 1)
        assertAnalysisCleared(merged)
        assertCurationAndSourceKept(merged, "new body")
        assertEquals(Long.MAX_VALUE, merged.updatedAt)
    }

    @Test
    fun `a stamp at Long MAX_VALUE does not move backwards`() {
        val merged = merge("new body", 5L, storedUpdatedAt = Long.MAX_VALUE)
        assertAnalysisCleared(merged)
        assertCurationAndSourceKept(merged, "new body")
        assertEquals(Long.MAX_VALUE, merged.updatedAt)
    }
}
