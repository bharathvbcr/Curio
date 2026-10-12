package com.example

import com.example.data.local.TagCodec
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/**
 * Tag column encoding tests: JSON-array writes must round-trip tags containing commas (LLM
 * analyzers emit them), while legacy CSV rows keep reading exactly as before.
 */
class TagCodecTest {

    @Test
    fun `round-trips tags containing commas`() {
        val tags = listOf("machine learning, transformers", "attention", "  spaced  ")
        val encoded = TagCodec.encode(tags)!!
        assertEquals(listOf("machine learning, transformers", "attention", "spaced"), TagCodec.decode(encoded))
    }

    @Test
    fun `encode trims and drops blank entries`() {
        assertEquals("""["a","b"]""", TagCodec.encode(listOf("", " a ", "  ", "b")))
    }

    @Test
    fun `empty list encodes to null and null decodes to empty`() {
        assertNull(TagCodec.encode(emptyList()))
        assertNull(TagCodec.encode(listOf("   ", "")))
        assertEquals(emptyList<String>(), TagCodec.decode(null))
        assertEquals(emptyList<String>(), TagCodec.decode(""))
        assertEquals(emptyList<String>(), TagCodec.decode("   "))
    }

    @Test
    fun `legacy csv rows still decode`() {
        assertEquals(listOf("ml", "ai"), TagCodec.decode("ml,ai"))
        // A legacy tag that itself contained a comma was already split at write time; the
        // reader preserves that historical behavior rather than inventing new splits.
        assertEquals(listOf("a", "b c", "d"), TagCodec.decode("a,b c,d"))
    }

    @Test
    fun `corrupt json degrades to empty not crash`() {
        // Truncated writes of the shape encode() produces: JSON debris must not become tags.
        assertEquals(emptyList<String>(), TagCodec.decode("[\"broken"))
        assertEquals(emptyList<String>(), TagCodec.decode("[\"a\",\"b"))
        assertEquals(emptyList<String>(), TagCodec.decode("[\"a\"] trailing"))
    }

    @Test
    fun `a bare opening bracket is a legacy tag, not corrupt json`() {
        // Previously decoded to empty (the whole row's tags silently lost).
        assertEquals(listOf("[broken"), TagCodec.decode("[broken"))
    }

    // ── Legacy CSV whose first tag starts with '[' ───────────────────────────

    @Test
    fun `legacy csv starting with a bracketed tag keeps every tag`() {
        assertEquals(listOf("[WIP]", "x"), TagCodec.decode("[WIP],x"))
        assertEquals(listOf("[WIP]", "ml", "ai"), TagCodec.decode("[WIP], ml ,ai"))
    }

    @Test
    fun `legacy csv with several bracketed tags keeps every tag`() {
        assertEquals(listOf("[a]", "[b]"), TagCodec.decode("[a],[b]"))
        assertEquals(listOf("[2024] review", "paper"), TagCodec.decode("[2024] review,paper"))
    }

    @Test
    fun `legacy csv with an unclosed bracket tag keeps the tags`() {
        assertEquals(listOf("[draft", "x"), TagCodec.decode("[draft,x"))
    }

    @Test
    fun `a legacy csv tag that is only a bracketed word is a tag, not an empty array`() {
        assertEquals(listOf("[WIP]"), TagCodec.decode("[WIP]"))
    }

    @Test
    fun `real json arrays still win over the csv fallback`() {
        assertEquals(listOf("a, b", "c"), TagCodec.decode("""["a, b","c"]"""))
        assertEquals(emptyList<String>(), TagCodec.decode("[]"))
        assertEquals(listOf("[WIP]", "x"), TagCodec.decode(TagCodec.encode(listOf("[WIP]", "x"))))
    }

    @Test
    fun `a bracketed tag survives an encode-decode round trip`() {
        val tags = listOf("[WIP]", "x", "[a],[b]")
        assertEquals(tags, TagCodec.decode(TagCodec.encode(tags)))
    }
}
