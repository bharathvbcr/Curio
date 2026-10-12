package com.example

import com.example.domain.model.Bookmark
import com.example.ui.exportBackupJson
import org.json.JSONArray
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * The JSON backup export must be valid JSON for ANY library content. Before the fix it escaped
 * only `"` in text/ocr/summary and folded `\n`, so a backslash or any other control character
 * produced an unparseable file, and quotes in category / tags / id were not escaped at all.
 *
 * The golden vectors below are shared verbatim with the iOS twin
 * (`ios/CurioTests/BackupJsonExportTests.swift`); both platforms must emit these exact bytes.
 * Format contract: RFC 8259 escaping; `\n` in text/ocr/summary is still folded to a space (the
 * long-standing backup format), so inputs that were already valid export byte-identically.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class BackupJsonExportTest {

    // ── Golden vectors (mirrored in BackupJsonExportTests.swift) ──────────────────────

    private val plain = Bookmark(
        id = "a1", text = "plain \"quoted\" text", createdAt = 1_700_000_000_000L, userId = "u",
        summary = "sum", tags = listOf("x", "y"), category = "AI",
    )

    private val plainExpected = listOf(
        "[",
        "  {",
        "    \"id\": \"a1\",",
        "    \"text\": \"plain \\\"quoted\\\" text\",",
        "    \"createdAt\": 1700000000000,",
        "    \"ocrText\": \"\",",
        "    \"summary\": \"sum\",",
        "    \"category\": \"AI\",",
        "    \"tags\": [\"x\",\"y\"]",
        "  }",
        "]",
    ).joinToString("\n")

    private val hostile = Bookmark(
        id = "b\\\"1",
        text = "C:\\dir\\n \"q\" tab\there cr\r end \u0001 \u001f 😀",
        createdAt = 1_700_000_000_001L, userId = "u",
        tags = listOf("a\"b", "c\\d", "new\nline"),
        category = "R&D \"x\"\\",
        ocrText = "line1\nline2\u0000",
    )

    private val hostileExpected = listOf(
        """[""",
        """  {""",
        """    "id": "b\\\"1",""",
        """    "text": "C:\\dir\\n \"q\" tab\there cr\r end \u0001 \u001f 😀",""",
        """    "createdAt": 1700000000001,""",
        """    "ocrText": "line1 line2\u0000",""",
        """    "summary": "",""",
        """    "category": "R&D \"x\"\\",""",
        """    "tags": ["a\"b","c\\d","new\nline"]""",
        """  }""",
        """]""",
    ).joinToString("\n")

    @Test
    fun `already-valid input exports byte-identically to the old format`() {
        assertEquals(plainExpected, exportBackupJson(listOf(plain)))
    }

    @Test
    fun `backslashes, control characters and quotes everywhere are escaped per RFC 8259`() {
        assertEquals(hostileExpected, exportBackupJson(listOf(hostile)))
    }

    @Test
    fun `several entries keep the comma newline layout`() {
        val a = plainExpected.removePrefix("[\n").removeSuffix("\n]")
        val b = hostileExpected.removePrefix("[\n").removeSuffix("\n]")
        assertEquals("[\n$a,\n$b\n]", exportBackupJson(listOf(plain, hostile)))
        assertEquals("[\n]", exportBackupJson(emptyList()))
    }

    // ── Round trip through a real JSON parser ─────────────────────────────────────────

    @Test
    fun `the hostile export parses and every string round-trips`() {
        val row = JSONArray(exportBackupJson(listOf(hostile))).getJSONObject(0)
        assertEquals(hostile.id, row.getString("id"))
        assertEquals(hostile.text, row.getString("text"))
        assertEquals(hostile.category, row.getString("category"))
        assertEquals(hostile.tags, (0 until row.getJSONArray("tags").length()).map { row.getJSONArray("tags").getString(it) })
        // `\n` in text/ocr/summary is folded to a space by the backup format.
        assertEquals("line1 line2\u0000", row.getString("ocrText"))
        assertEquals("", row.getString("summary"))
        assertEquals(1_700_000_000_001L, row.getLong("createdAt"))
    }

    @Test
    fun `every control character quote backslash slash and emoji round-trips in every string field`() {
        val specials = (0..0x1F).map { it.toChar().toString() } +
            listOf("\"", "\\", "/", "\u007f", "\u2028", "\u2029", "😀", "é", "\\u0041", "\"}],[", "\r\n")
        for (special in specials) {
            val value = "a${special}b"
            val b = Bookmark(
                id = value, text = value, createdAt = 1, userId = "u", summary = value,
                tags = listOf(value, value), category = value, ocrText = value,
            )
            val row = JSONArray(exportBackupJson(listOf(b))).getJSONObject(0)
            // LF is folded to a space in text/ocr/summary (format contract); everything else is exact.
            val folded = value.replace("\n", " ")
            val label = special.map { it.code }.toString()
            assertEquals(label, value, row.getString("id"))
            assertEquals(label, folded, row.getString("text"))
            assertEquals(label, folded, row.getString("ocrText"))
            assertEquals(label, folded, row.getString("summary"))
            assertEquals(label, value, row.getString("category"))
            assertEquals(label, value, row.getJSONArray("tags").getString(0))
            assertEquals(label, value, row.getJSONArray("tags").getString(1))
        }
    }

    @Test
    fun `an unpaired surrogate still yields valid JSON`() {
        val value = "a\uD800b"
        val b = Bookmark(id = "x", text = value, createdAt = 1, userId = "u")
        val row = JSONArray(exportBackupJson(listOf(b))).getJSONObject(0)
        assertEquals(value, row.getString("text"))
    }

    @Test
    fun `a null category and no tags still produce valid JSON`() {
        val row = JSONArray(exportBackupJson(listOf(Bookmark(id = "x", text = "t", createdAt = 5, userId = "u")))).getJSONObject(0)
        assertEquals("", row.getString("category"))
        assertTrue(row.getJSONArray("tags").length() == 0)
    }
}
