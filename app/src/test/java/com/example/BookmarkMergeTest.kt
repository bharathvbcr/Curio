package com.example

import com.example.domain.model.Bookmark
import com.example.domain.model.BookmarkMerge
import com.example.domain.model.SourceType
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Pure rule tests for [BookmarkMerge.fold]. Every rule here is a line of iOS
 * `BookmarkMerge.swift`; the iOS twin lives in `ios/CurioTests/BookmarkMergeRulesTests.swift`.
 */
class BookmarkMergeTest {

    private fun b(
        id: String,
        createdAt: Long = 1,
        notes: String? = null,
        tags: List<String> = emptyList(),
        favorite: Boolean = false,
        later: Boolean = false,
        spaceId: String? = null,
        savedAt: Long = 0,
        refs: Int = 1,
        summary: String? = null,
        ocr: String? = null,
        deep: String? = null,
        sourceType: SourceType? = null,
        sourceId: String? = null,
        sourceTitle: String? = null,
        title: String? = null,
        url: String? = null
    ) = Bookmark(
        id = id, text = "text $id", createdAt = createdAt, userId = "u", title = title, url = url,
        summary = summary, tags = tags, ocrText = ocr, sourceType = sourceType, sourceId = sourceId,
        sourceTitle = sourceTitle, referenceCount = refs, deepSummary = deep, isFavorite = favorite,
        isSavedForLater = later, spaceId = spaceId, notes = notes, savedAt = savedAt
    )

    // ── Port of iOS DeskOverhaulTests.mergeKeepsNotesStarsTagsAndEarliestSavedAt ──

    @Test
    fun `keeps notes stars tags and earliest savedAt`() {
        val keeper = b("k", createdAt = 1, tags = listOf("ml"), notes = "one", sourceType = SourceType.ARXIV, sourceId = "1", savedAt = 50)
        val other = b("d", createdAt = 2, tags = listOf("ml", "nlp"), favorite = true, notes = "two", savedAt = 10)
        val merged = BookmarkMerge.fold(keeper, listOf(keeper, other))
        assertTrue(merged.isFavorite)
        assertTrue(merged.notes!!.contains("one"))
        assertTrue(merged.notes!!.contains("two"))
        assertTrue(merged.tags.contains("nlp"))
        assertEquals(10L, merged.savedAt)
        assertEquals(2, merged.referenceCount)
    }

    // ── Degenerate inputs ────────────────────────────────────────────────────

    @Test
    fun `no duplicates returns the keeper itself`() {
        val keeper = b("k", notes = "n")
        assertSame(keeper, BookmarkMerge.fold(keeper, emptyList()))
        assertSame("the keeper listed among its own duplicates is ignored", keeper, BookmarkMerge.fold(keeper, listOf(keeper)))
    }

    @Test
    fun `identity fields stay the keepers`() {
        val merged = BookmarkMerge.fold(b("k", createdAt = 5), listOf(b("d", createdAt = 1)))
        assertEquals("k", merged.id)
        assertEquals("text k", merged.text)
        assertEquals(5L, merged.createdAt)
    }

    // ── Notes ────────────────────────────────────────────────────────────────

    @Test
    fun `notes are trimmed, blanks skipped, exact repeats dropped and joined by a blank line`() {
        val merged = BookmarkMerge.fold(
            b("k", notes = " first "),
            listOf(b("a", notes = "   "), b("b", notes = "second"), b("c", notes = "first"), b("d", notes = null))
        )
        assertEquals("first\n\nsecond", merged.notes)
    }

    @Test
    fun `notes are null when nobody has one`() {
        assertNull(BookmarkMerge.fold(b("k", notes = "  "), listOf(b("d", notes = ""))).notes)
    }

    @Test
    fun `notes that differ only by case are both kept`() {
        // Exact (post-trim) comparison — matches Swift's Set<String>.
        assertEquals("Note\n\nnote", BookmarkMerge.fold(b("k", notes = "Note"), listOf(b("d", notes = "note"))).notes)
    }

    // ── Tags ─────────────────────────────────────────────────────────────────

    @Test
    fun `tags are trimmed and deduplicated case-insensitively keeping the first casing`() {
        val merged = BookmarkMerge.fold(
            b("k", tags = listOf(" ML ", "nlp", "")),
            listOf(b("d", tags = listOf("ml", "NLP", " vision ", "  ")))
        )
        assertEquals(listOf("ML", "nlp", "vision"), merged.tags)
    }

    @Test
    fun `all-blank tags give an empty list`() {
        assertTrue(BookmarkMerge.fold(b("k", tags = listOf(" ")), listOf(b("d", tags = listOf("")))).tags.isEmpty())
    }

    // ── Space ────────────────────────────────────────────────────────────────

    @Test
    fun `keeper space wins`() {
        assertEquals("s_k", BookmarkMerge.fold(b("k", spaceId = "s_k"), listOf(b("d", spaceId = "s_d"))).spaceId)
    }

    @Test
    fun `first duplicate with a space fills an unfiled keeper, empty strings ignored`() {
        val merged = BookmarkMerge.fold(b("k"), listOf(b("a", spaceId = ""), b("b", spaceId = "s_b"), b("c", spaceId = "s_c")))
        assertEquals("s_b", merged.spaceId)
    }

    // ── Flags ────────────────────────────────────────────────────────────────

    @Test
    fun `flags are the OR of every member`() {
        val merged = BookmarkMerge.fold(
            b("k"),
            listOf(b("a", favorite = true), b("b", later = true))
        )
        assertTrue(merged.isFavorite)
        assertTrue(merged.isSavedForLater)
        val none = BookmarkMerge.fold(b("k"), listOf(b("a")))
        assertTrue(!none.isFavorite && !none.isSavedForLater)
    }

    @Test
    fun `analysis flags are the OR of every member`() {
        val merged = BookmarkMerge.fold(
            b("k"),
            listOf(b("a").copy(isAnalyzed = true), b("b").copy(isOcrScheduled = true), b("c").copy(isDeepAnalyzed = true))
        )
        assertTrue(merged.isAnalyzed && merged.isOcrScheduled && merged.isDeepAnalyzed)
    }

    // ── savedAt ──────────────────────────────────────────────────────────────

    @Test
    fun `savedAt is the earliest non-zero value`() {
        assertEquals(7L, BookmarkMerge.fold(b("k", savedAt = 30), listOf(b("a", savedAt = 0), b("b", savedAt = 7), b("c", savedAt = 9))).savedAt)
    }

    @Test
    fun `savedAt is zero when every member is unset`() {
        assertEquals(0L, BookmarkMerge.fold(b("k"), listOf(b("a"), b("b"))).savedAt)
    }

    @Test
    fun `an unset keeper adopts a duplicates savedAt`() {
        assertEquals(40L, BookmarkMerge.fold(b("k", savedAt = 0), listOf(b("a", savedAt = 40))).savedAt)
    }

    // ── Reference count ──────────────────────────────────────────────────────

    @Test
    fun `reference counts sum, ignore negatives and floor at one`() {
        assertEquals(6, BookmarkMerge.fold(b("k", refs = 2), listOf(b("a", refs = 3), b("b", refs = 1))).referenceCount)
        assertEquals(3, BookmarkMerge.fold(b("k", refs = -5), listOf(b("a", refs = 3))).referenceCount)
        assertEquals(1, BookmarkMerge.fold(b("k", refs = -5), listOf(b("a", refs = 0))).referenceCount)
    }

    // ── Enrichment text ──────────────────────────────────────────────────────

    @Test
    fun `keeper summary wins, else the first non-empty duplicate summary`() {
        assertEquals("mine", BookmarkMerge.fold(b("k", summary = "mine"), listOf(b("d", summary = "theirs"))).summary)
        assertEquals("b", BookmarkMerge.fold(b("k"), listOf(b("a", summary = ""), b("b", summary = "b"), b("c", summary = "c"))).summary)
    }

    @Test
    fun `ocr and deep summary keep the longest, the first of equal length`() {
        val merged = BookmarkMerge.fold(
            b("k", ocr = "abc", deep = "dd"),
            listOf(b("a", ocr = "abcdef", deep = "xx"), b("b", ocr = "uvwxyz", deep = "yyy"))
        )
        assertEquals("abcdef", merged.ocrText)
        assertEquals("yyy", merged.deepSummary)
        assertNull(BookmarkMerge.fold(b("k"), listOf(b("a"))).ocrText)
    }

    @Test
    fun `category image entities and author fall back to the first duplicate that has one`() {
        val keeper = b("k").copy(category = "ai")
        val a = b("a").copy(category = "ml", imageUrl = "img-a", entities = "{}", authorName = "A", authorUsername = "a", imageAltText = "alt")
        val bb = b("b").copy(imageUrl = "img-b", authorName = "B")
        val merged = BookmarkMerge.fold(keeper, listOf(a, bb))
        assertEquals("ai", merged.category)
        assertEquals("img-a", merged.imageUrl)
        assertEquals("{}", merged.entities)
        assertEquals("A", merged.authorName)
        assertEquals("a", merged.authorUsername)
        assertEquals("alt", merged.imageAltText)
    }

    // ── Source block ─────────────────────────────────────────────────────────

    @Test
    fun `the most complete source block wins as a unit`() {
        val sparse = b("k", sourceId = "1")
        val rich = b(
            "d", sourceType = SourceType.ARXIV, sourceId = "1", sourceTitle = "Attention",
            title = "T", url = "https://arxiv.org/abs/1"
        )
        val merged = BookmarkMerge.fold(sparse, listOf(rich))
        assertEquals(SourceType.ARXIV, merged.sourceType)
        assertEquals("Attention", merged.sourceTitle)
        assertEquals("T", merged.title)
        assertEquals("https://arxiv.org/abs/1", merged.url)
    }

    @Test
    fun `equally complete sources keep the keepers`() {
        val keeper = b("k", sourceType = SourceType.ARXIV, sourceId = "1", sourceTitle = "Keeper")
        val other = b("d", sourceType = SourceType.ARXIV, sourceId = "1", sourceTitle = "Other")
        assertEquals("Keeper", BookmarkMerge.fold(keeper, listOf(other)).sourceTitle)
    }

    @Test
    fun `title and url fall back to the keepers when the winning source has none`() {
        val keeper = b("k", title = "Keeper title", url = "https://k.example")
        val winner = b("d", sourceType = SourceType.GITHUB, sourceId = "o/r", sourceTitle = "Repo")
        val merged = BookmarkMerge.fold(keeper, listOf(winner))
        assertEquals(SourceType.GITHUB, merged.sourceType)
        assertEquals("Keeper title", merged.title)
        assertEquals("https://k.example", merged.url)
    }

    @Test
    fun `a blank-only source field scores nothing`() {
        val keeper = b("k", sourceType = SourceType.DOI, sourceId = "10.1/x")
        val blank = b("d", sourceTitle = "   ", sourceId = " ")
        assertEquals("10.1/x", BookmarkMerge.fold(keeper, listOf(blank)).sourceId)
    }

    // ── sourceKey: the iOS DuplicateDetector.sourceKey twin ──────────────────

    @Test
    fun `sourceKey is null without a usable id`() {
        assertNull(BookmarkMerge.sourceKey("ARXIV", null, null))
        assertNull(BookmarkMerge.sourceKey("ARXIV", "", null))
        assertNull(BookmarkMerge.sourceKey("ARXIV", "  \t", null))
    }

    @Test
    fun `sourceKey separates source types and trims the id`() {
        val gh = BookmarkMerge.sourceKey("GITHUB", "acme/widget", null)
        val hf = BookmarkMerge.sourceKey("HUGGING_FACE", "acme/widget", null)
        assertNotEquals(gh, hf)
        assertEquals(gh, BookmarkMerge.sourceKey("GITHUB", "  acme/widget\n", null))
        assertNotEquals(gh, BookmarkMerge.sourceKey(null, "acme/widget", null))
        assertEquals(BookmarkMerge.sourceKey(null, "x", null), BookmarkMerge.sourceKey(null, " x", "https://anything"))
    }

    @Test
    fun `sourceKey tells Hugging Face models, datasets and spaces apart by link`() {
        val model = BookmarkMerge.sourceKey("HUGGING_FACE", "a/b", "https://huggingface.co/a/b")
        val data = BookmarkMerge.sourceKey("HUGGING_FACE", "a/b", "https://huggingface.co/datasets/a/b")
        val space = BookmarkMerge.sourceKey("HUGGING_FACE", "a/b", "https://huggingface.co/spaces/a/b")
        assertEquals(3, setOf(model, data, space).size)
        // No link, a foreign host, or a bare path all key as a model.
        assertEquals(model, BookmarkMerge.sourceKey("HUGGING_FACE", "a/b", null))
        assertEquals(model, BookmarkMerge.sourceKey("HUGGING_FACE", "a/b", "https://example.com/datasets/a/b"))
        assertEquals(model, BookmarkMerge.sourceKey("HUGGING_FACE", "a/b", "not a url at all"))
        // Scheme-less, protocol-relative, www and subdomain forms still read the prefix.
        assertEquals(data, BookmarkMerge.sourceKey("HUGGING_FACE", "a/b", "huggingface.co/datasets/a/b/tree/main"))
        assertEquals(data, BookmarkMerge.sourceKey("HUGGING_FACE", "a/b", "//www.huggingface.co/datasets/a/b"))
        assertEquals(space, BookmarkMerge.sourceKey("HUGGING_FACE", "a/b", "HTTPS://Hf.HuggingFace.co/spaces/a/b"))
    }

    @Test
    fun `sourceKey reads the Hugging Face prefix only from http and https links`() {
        // iOS DuplicateDetector.normalizedURL returns nil for any other scheme, so the kind stays a model.
        val model = BookmarkMerge.sourceKey("HUGGING_FACE", "a/b", null)
        val data = BookmarkMerge.sourceKey("HUGGING_FACE", "a/b", "https://huggingface.co/datasets/a/b")
        assertEquals(data, BookmarkMerge.sourceKey("HUGGING_FACE", "a/b", "http://huggingface.co/datasets/a/b"))
        assertEquals(data, BookmarkMerge.sourceKey("HUGGING_FACE", "a/b", "HTTP://HuggingFace.co/datasets/a/b"))
        for (scheme in listOf("ftp", "file", "javascript", "ws", "data")) {
            assertEquals(
                "$scheme: must not be read as a dataset link",
                model,
                BookmarkMerge.sourceKey("HUGGING_FACE", "a/b", "$scheme://huggingface.co/datasets/a/b")
            )
        }
    }

    /**
     * Swift's `CharacterSet.whitespacesAndNewlines`, enumerated over the BMP with `swift` on macOS:
     * U+0009-000D, 0020, 0085, 00A0, 1680, 2000-200B, 2028, 2029, 202F, 205F, 3000. Kotlin's `trim()`
     * differs: it also trims U+001C-001F and does not trim U+0085 or U+200B.
     */
    @Test
    fun `sourceKey trims the id with the same character set as iOS`() {
        val bare = BookmarkMerge.sourceKey("ARXIV", "2401.00001", null)
        val swiftWhitespace = listOf('\u0009', '\u000A', '\u000B', '\u000C', '\u000D', ' ', '\u0085', ' ',
            ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ', ' ',
            ' ', ' ', '​', ' ', ' ', ' ', ' ', '　')
        for (c in swiftWhitespace) {
            assertEquals("U+%04X must be trimmed".format(c.code), bare, BookmarkMerge.sourceKey("ARXIV", "$c 2401.00001$c", null))
        }
        // Not whitespace to Swift: Kotlin's trim() used to strip these and then group rows iOS keeps apart.
        for (c in '\u001C'..'\u001F') {
            assertNotEquals("U+%04X is not trimmed by Swift".format(c.code), bare, BookmarkMerge.sourceKey("ARXIV", "${c}2401.00001", null))
        }
        // A blank id after the Swift trim has no source at all.
        assertNull(BookmarkMerge.sourceKey("ARXIV", "\u0085​", null))
        // The link is trimmed with the same set before its scheme and host are read.
        val data = BookmarkMerge.sourceKey("HUGGING_FACE", "a/b", "https://huggingface.co/datasets/a/b")
        assertEquals(data, BookmarkMerge.sourceKey("HUGGING_FACE", "a/b", "\u0085https://huggingface.co/datasets/a/b​"))
    }

    @Test
    fun `the Hugging Face link never matters for other source types`() {
        assertEquals(
            BookmarkMerge.sourceKey("GITHUB", "a/b", null),
            BookmarkMerge.sourceKey("GITHUB", "a/b", "https://huggingface.co/datasets/a/b")
        )
    }
}
