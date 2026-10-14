package com.example

import com.example.data.local.BookmarkEntity
import com.example.data.local.TagCodec
import com.example.data.repo.BookmarkRepositoryImpl
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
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

    private fun merge(text: String, now: Long, storedText: String = "old body"): BookmarkEntity =
        BookmarkRepositoryImpl.mergeXFetch(fresh(text), stored(storedText), now)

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
}
