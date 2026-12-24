package com.example

import android.app.Application
import android.content.Intent
import com.example.domain.model.Bookmark
import com.example.domain.model.SourceType
import com.example.ui.authorInitial
import com.example.ui.cleanSnippet
import com.example.ui.displayAuthor
import com.example.ui.exportBackupJson
import com.example.ui.openUrl
import com.example.ui.readingTime
import com.example.ui.resolveOpenableWebUri
import com.example.ui.safeWebUri
import com.example.ui.sourceDisplayName
import org.json.JSONArray
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows
import org.robolectric.annotation.Config

/** Pure formatting helpers used across the feed/cards. */
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class)
class CurioFormatTest {

    private fun bm(
        sourceType: SourceType? = null,
        authorName: String? = null,
        url: String? = null
    ) = Bookmark(id = "1", text = "t", createdAt = 1_700_000_000_000L, userId = "u",
        sourceType = sourceType, authorName = authorName, url = url)

    private fun words(n: Int) = (1..n).joinToString(" ") { "word" }

    @Test
    fun `readingTime null for short posts, scales by word count`() {
        assertNull(readingTime("a short note"))
        assertNull(readingTime(words(39)))
        assertEquals("1 min read", readingTime(words(50)))   // 50/200 -> round 0 -> floored to 1
        assertEquals("3 min read", readingTime(words(600)))  // 600/200 -> 3
    }

    @Test
    fun `cleanSnippet strips urls but keeps a pure-url post intact`() {
        val s = cleanSnippet("read this https://example.com/x/y now")
        assertTrue(s.contains("read this"))
        assertTrue(s.contains("now"))
        assertTrue(!s.contains("http"))
        // Stripping a URL-only post would blank it, so it falls back to the original.
        assertEquals("https://example.com", cleanSnippet("https://example.com"))
    }

    @Test
    fun `sourceDisplayName maps known sources and falls back to host`() {
        assertEquals("arXiv", sourceDisplayName(bm(sourceType = SourceType.ARXIV)))
        assertEquals("GitHub", sourceDisplayName(bm(sourceType = SourceType.GITHUB)))
        assertEquals("Hugging Face", sourceDisplayName(bm(sourceType = SourceType.HUGGING_FACE)))
        assertEquals("DOI", sourceDisplayName(bm(sourceType = SourceType.DOI)))
        assertEquals("example.com", sourceDisplayName(bm(url = "https://www.example.com/post/1")))
        assertEquals("Curio", sourceDisplayName(bm()))
    }

    @Test
    fun `authorInitial only for tweet-like entries`() {
        assertNull(authorInitial(bm(sourceType = SourceType.ARXIV, authorName = "Albert Gu")))
        assertEquals('E', authorInitial(bm(authorName = "elon")))
        assertNull(authorInitial(bm())) // no author
    }

    @Test
    fun `displayAuthor prefers real author then source`() {
        assertEquals("Ada Lovelace", displayAuthor(bm(authorName = "Ada Lovelace")))
        assertEquals("GitHub", displayAuthor(bm(sourceType = SourceType.GITHUB)))
    }

    @Test
    fun `exportBackupJson escapes quotes, backslashes, and control characters without key injection`() {
        val bookmark = Bookmark(
            id = "bm-\"1\"\\id",
            text = "trailing-backslash\\\t\r\nline2",
            createdAt = 1_700_000_000_000L,
            userId = "u",
            ocrText = "ocr \"quote\" \\\t\r\n\u0007",
            summary = "summary\\end\t\r\n\"quoted\"",
            category = "tech\", \"injected_key\": \"marker_value",
            tags = listOf("news\", \"injected_tag", "plain\\tag")
        )

        val json = exportBackupJson(listOf(bookmark))
        val parsed = JSONArray(json)
        assertEquals(1, parsed.length())

        val entry = parsed.getJSONObject(0)
        assertFalse(entry.has("injected_key"))
        assertEquals(7, entry.length())
        assertEquals(bookmark.id, entry.getString("id"))
        assertEquals(bookmark.text, entry.getString("text"))
        assertEquals(bookmark.createdAt, entry.getLong("createdAt"))
        assertEquals(bookmark.ocrText, entry.getString("ocrText"))
        assertEquals(bookmark.summary, entry.getString("summary"))
        assertEquals(bookmark.category, entry.getString("category"))

        val parsedTags = entry.getJSONArray("tags")
        assertEquals(2, parsedTags.length())
        assertEquals("news\", \"injected_tag", parsedTags.getString(0))
        assertEquals("plain\\tag", parsedTags.getString(1))
    }

    @Test
    fun `exportBackupJson preserves empty strings for null fields and empty arrays`() {
        val emptyParsed = JSONArray(exportBackupJson(emptyList()))
        assertEquals(0, emptyParsed.length())

        val minimal = Bookmark(
            id = "bm-empty",
            text = "hello",
            createdAt = 42L,
            userId = "u",
            ocrText = null,
            summary = null,
            category = null,
            tags = emptyList()
        )
        val parsed = JSONArray(exportBackupJson(listOf(minimal)))
        assertEquals(1, parsed.length())

        val entry = parsed.getJSONObject(0)
        assertFalse(entry.isNull("ocrText"))
        assertFalse(entry.isNull("summary"))
        assertFalse(entry.isNull("category"))
        assertEquals("", entry.getString("ocrText"))
        assertEquals("", entry.getString("summary"))
        assertEquals("", entry.getString("category"))
        assertEquals(0, entry.getJSONArray("tags").length())
    }

    @Test
    fun `safeWebUri allows http and https with non-blank host and rejects non-web schemes`() {
        assertEquals("https://example.com/a?b=1", safeWebUri("https://example.com/a?b=1")?.toString())
        assertEquals("http://example.com", safeWebUri("  http://example.com  ")?.toString())
        assertEquals("https://example.com/upper", safeWebUri("HTTPS://example.com/upper")?.toString())
        assertNull(safeWebUri("example.com"))

        val hostile = listOf(
            null,
            "",
            "   ",
            "https://",
            "http://",
            "https:example.com",
            "https://exa mple.com",
            "curio-test-scheme://example/action",
            "tel:5550100",
            "tel:911",
            "file:///etc/passwd",
            "intent://scan/#Intent;scheme=zxing;end",
            "javascript:alert(1)",
            "data:text/html,hi",
            "ftp://x.test",
            "x-apple.systempreferences:"
        )
        hostile.forEach { candidate ->
            assertNull("Expected null for '$candidate'", safeWebUri(candidate))
        }
    }

    @Test
    fun `resolveOpenableWebUri normalizes bare hosts and host port while rejecting non-HTTP schemes`() {
        assertEquals("https://example.com/a?b=1", resolveOpenableWebUri("https://example.com/a?b=1")?.toString())
        assertEquals("https://example.com/upper", resolveOpenableWebUri("  HTTPS://example.com/upper  ")?.toString())
        assertEquals("https://example.com", resolveOpenableWebUri("example.com")?.toString())
        assertEquals("https://example.com/a?b=c:d", resolveOpenableWebUri("example.com/a?b=c:d")?.toString())
        assertEquals("https://example.com:8080/path", resolveOpenableWebUri("example.com:8080/path")?.toString())
        assertEquals("https://localhost:3000/docs", resolveOpenableWebUri("localhost:3000/docs")?.toString())

        val hostile = listOf(
            null,
            "",
            "   ",
            "https://",
            "https:example.com",
            "curio-test-scheme://example/action",
            "tel:5550100",
            "tel:911",
            "file:///etc/passwd",
            "intent://scan/#Intent;scheme=zxing;end",
            "javascript:alert(1)",
            "data:text/html,hi",
            "ftp://x.test",
            "x-apple.systempreferences:",
            "not a url"
        )
        hostile.forEach { candidate ->
            assertNull("Expected null for '$candidate'", resolveOpenableWebUri(candidate))
        }
    }

    @Test
    fun `openUrl launches ACTION_VIEW for valid web urls and blocks non-HTTP schemes`() {
        val app = RuntimeEnvironment.getApplication()
        val shadowApp = Shadows.shadowOf(app)

        openUrl(app, "https://example.com/post")
        val httpsIntent = shadowApp.nextStartedActivity
        assertNotNull(httpsIntent)
        assertEquals(Intent.ACTION_VIEW, httpsIntent.action)
        assertEquals("https://example.com/post", httpsIntent.dataString)

        openUrl(app, "example.com/bare")
        val bareIntent = shadowApp.nextStartedActivity
        assertNotNull(bareIntent)
        assertEquals(Intent.ACTION_VIEW, bareIntent.action)
        assertEquals("https://example.com/bare", bareIntent.dataString)

        listOf(
            "curio-test-scheme://example/action",
            "tel:5550100",
            "file:///etc/passwd",
            "intent://scan/#Intent;scheme=zxing;end",
            "javascript:alert(1)"
        ).forEach { hostile ->
            openUrl(app, hostile)
            assertNull("Hostile URL '$hostile' must not launch an Activity", shadowApp.nextStartedActivity)
        }
    }
}
