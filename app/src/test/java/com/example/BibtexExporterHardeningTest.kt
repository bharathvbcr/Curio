package com.example

import com.example.data.export.BibtexExporter
import com.example.domain.model.Bookmark
import com.example.domain.model.SourceType
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.util.Calendar
import java.util.TimeZone

/**
 * Hardening tests for citation export: LaTeX metacharacter escaping, UTC year derivation with a
 * sane fallback for the legacy epoch-0 sentinel, and BibTeX key uniqueness in list exports.
 */
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE)
class BibtexExporterHardeningTest {

    private fun bookmark(
        title: String,
        createdAt: Long,
        authors: String? = "Ada Lovelace",
        extra: String? = null
    ) = Bookmark(
        id = "t1", text = "body", createdAt = createdAt, userId = "u1",
        sourceType = SourceType.ARXIV, sourceId = "2312.00752",
        sourceTitle = title, sourceAuthors = authors,
        sourceExtra = extra ?: """{"published":"2023-12-01","categories":["cs.LG"]}"""
    )

    @Test
    fun `latex special characters are escaped`() {
        val dollar = '$'
        val title = "Scaling Laws \\& Robustness: 100% {curly} #tags _under_ ${dollar}p${dollar}"
        val b = BibtexExporter.toBibtex(bookmark(title, 1_700_000_000_000L))!!
        // A literal backslash must be typeset via \textbackslash{}, not doubled (\\ is a
        // line-break command in LaTeX) — and the & after it still needs its own escape.
        assertTrue(
            "expected \\textbackslash{}\\& in:\n$b",
            b.contains("Scaling Laws \\textbackslash{}\\&")
        )
        assertTrue(b.contains("100\\%"))
        assertFalse(Regex("\\{curly}").containsMatchIn(b)) // raw braces break .bib grouping
        assertTrue(b.contains("\\{curly\\}"))
        assertTrue(b.contains("\\#tags"))
        assertTrue(b.contains("\\_under\\_"))
        // $p$ → \$p\$
        assertTrue(b.contains("\\" + dollar + "p\\" + dollar))
    }

    @Test
    fun `epoch zero sentinel falls back to current year not 1970`() {
        val expectedYear = Calendar.getInstance(TimeZone.getTimeZone("UTC")).get(Calendar.YEAR)
        // extra must not carry a "published" year — that path wins before the timestamp.
        val b = BibtexExporter.toBibtex(bookmark("Some Paper", createdAt = 0L, extra = "{}"))!!
        assertTrue("expected year $expectedYear in:\n$b", b.contains("year          = {$expectedYear}"))
    }

    @Test
    fun `year derives from UTC not device timezone`() {
        // 2023-12-31 23:30 UTC — a UTC+14 device would call this 2024.
        val b = BibtexExporter.toBibtex(bookmark("Year Edge", createdAt = 1_704_065_400_000L))!!
        // sourceExtra "published" wins; strip it to force the timestamp path.
        val noExtra = bookmark("Year Edge", createdAt = 1_704_065_400_000L).copy(sourceExtra = null)
        val b2 = BibtexExporter.toBibtex(noExtra)!!
        assertTrue(b2.contains("year          = {2023}"))
    }

    @Test
    fun `list export uniquifies duplicate citation keys`() {
        val one = bookmark("Attention Is All You Need", 1_700_000_001_000L)
        val two = bookmark("Attention Is All You Need", 1_700_000_002_000L)
        val list = BibtexExporter.toBibtexList(listOf(one, two))
        val keys = Regex("@article\\{([^,]+),").findAll(list).map { it.groupValues[1] }.toList()
        assertEquals(2, keys.size)
        assertEquals("duplicate BibTeX keys: $keys", keys.size, keys.toSet().size)
    }

    @Test
    fun `doi bibtex escapes authors doi url and normalizes newlines`() {
        val bm = Bookmark(
            id = "d1",
            text = "body",
            createdAt = 1_700_000_000_000L,
            userId = "u1",
            sourceType = SourceType.DOI,
            sourceId = "10.1000/test}, custom = {DOI_MARKER",
            sourceTitle = "Normal\r\nTitle",
            sourceAuthors = "Alice}\\marker{INJECTED_AUTHOR, Bob_Smith",
            sourceAbstract = "Line 1\nLine 2",
            sourceExtra = """{"published":"2024-01-15"}"""
        )
        val bib = BibtexExporter.toBibtex(bm)!!
        assertFalse(bib.contains("author  = {Alice}\\marker{INJECTED_AUTHOR}"))
        assertFalse(bib.contains("doi     = {10.1000/test}, custom = {DOI_MARKER}"))
        assertTrue(bib.contains("title   = {Normal Title},"))
        assertTrue(bib.contains("author  = {Alice\\}\\textbackslash{}marker\\{INJECTED\\_AUTHOR and Bob\\_Smith},"))
        assertTrue(bib.contains("doi     = {10.1000/test\\}, custom = \\{DOI\\_MARKER},"))
        assertTrue(bib.contains("abstract= {Line 1 Line 2},"))
        assertTrue(bib.contains("url     = {https://doi.org/10.1000/test\\}, custom = \\{DOI\\_MARKER}"))
    }

    @Test
    fun `arxiv bibtex escapes id authors primaryClass doi and url`() {
        val bm = Bookmark(
            id = "a1",
            text = "body",
            createdAt = 1_700_000_000_000L,
            userId = "u1",
            sourceType = SourceType.ARXIV,
            sourceId = "2401.00001}\\cmd{ID",
            sourceTitle = "Paper\nTitle",
            sourceAuthors = "Ada\\Lovelace, Grace {Hopper}",
            sourceAbstract = "First\r\nSecond",
            sourceExtra = """{"published":"2024-01-15","categories":["cs.LG}\\cat{X"],"doi":"10.1000/a}\\d{B"}"""
        )
        val bib = BibtexExporter.toBibtex(bm)!!
        assertTrue(bib.contains("title         = {Paper Title},"))
        assertTrue(bib.contains("author        = {Ada\\textbackslash{}Lovelace and Grace \\{Hopper\\}},"))
        assertTrue(bib.contains("journal       = {arXiv preprint arXiv:2401.00001\\}\\textbackslash{}cmd\\{ID},"))
        assertTrue(bib.contains("eprint        = {2401.00001\\}\\textbackslash{}cmd\\{ID},"))
        assertTrue(bib.contains("primaryClass  = {cs.LG\\}\\textbackslash{}cat\\{X},"))
        assertTrue(bib.contains("doi           = {10.1000/a\\}\\textbackslash{}d\\{B},"))
        assertTrue(bib.contains("abstract      = {First Second},"))
        assertTrue(bib.contains("url           = {https://arxiv.org/abs/2401.00001\\}\\textbackslash{}cmd\\{ID}"))
    }

    @Test
    fun `github and huggingface bibtex preserve double title braces while escaping inner braces and url`() {
        val gh = Bookmark(
            id = "g1",
            text = "body",
            createdAt = 1_700_000_000_000L,
            userId = "u1",
            sourceType = SourceType.GITHUB,
            sourceId = "org/repo}, note = {INJECTED",
            sourceTitle = "Repo {Core}\\v1",
            sourceAuthors = "Dev One, Dev {Two}",
            sourceExtra = """{"published":"2024-05-01"}"""
        )
        val ghBib = BibtexExporter.toBibtex(gh)!!
        assertTrue(ghBib.contains("title  = {{Repo \\{Core\\}\\textbackslash{}v1}},"))
        assertTrue(ghBib.contains("author = {Dev One and Dev \\{Two\\}},"))
        assertTrue(ghBib.contains("url    = {https://github.com/org/repo\\}, note = \\{INJECTED},"))

        val hf = gh.copy(
            id = "h1",
            sourceType = SourceType.HUGGING_FACE,
            sourceId = "org/model}\\cmd{X"
        )
        val hfBib = BibtexExporter.toBibtex(hf)!!
        assertTrue(hfBib.contains("title  = {{Repo \\{Core\\}\\textbackslash{}v1}},"))
        assertTrue(hfBib.contains("url    = {https://huggingface.co/org/model\\}\\textbackslash{}cmd\\{X},"))
    }

    @Test
    fun `ris export sanitizes newlines and control chars to prevent tag injection`() {
        val bm = Bookmark(
            id = "r1",
            text = "body",
            createdAt = 1_700_000_000_000L,
            userId = "u1",
            sourceType = SourceType.DOI,
            sourceId = "10.1000/ris-test\nUR  - https://evil.invalid",
            sourceTitle = "Paper Title\nUR  - https://example.invalid/marker",
            sourceAuthors = "Alice\r\nTY  - COMP, Bob\u0007Smith",
            sourceAbstract = "Abstract line 1\r\nER  - \r\nTY  - JOUR\r\nTI  - Forged Record",
            sourceExtra = """{"published":"2024-01-15","doi":"10.1000/x\r\nTI  - Forged"}"""
        )
        val ris = BibtexExporter.toRis(bm)!!
        val lines = ris.lines()
        assertFalse(lines.any { it == "UR  - https://example.invalid/marker" })
        assertFalse(lines.any { it == "TI  - Forged Record" })
        assertFalse(lines.any { it == "TI  - Forged" })
        assertFalse(lines.any { it == "TY  - COMP" })
        assertEquals(1, lines.count { it.startsWith("TY  - ") })
        assertEquals(1, lines.count { it.startsWith("TI  - ") })
        assertEquals(1, lines.count { it.startsWith("UR  - ") })
        assertEquals(1, lines.count { it.trimEnd() == "ER  -" })
        assertTrue(lines.contains("AU  - Alice TY  - COMP"))
        assertTrue(lines.contains("AU  - BobSmith"))
    }
}
