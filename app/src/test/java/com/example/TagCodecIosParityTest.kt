package com.example

import com.example.data.local.TagCodec
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * Decode parity with iOS `TagCodec.decode` (`ios/Curio/Curio/Persistence/ModelMappers.swift`).
 *
 * Each row is `raw -> what iOS returns`. The iOS column is not hand-derived: every row was run
 * through a verbatim copy of the iOS `decode` (Swift 6.4, Foundation `JSONDecoder`), and the rows
 * the iOS suite also states (`ios/CurioTests/TagCodecTests.swift`: `jsonGateTable`,
 * `jsonShapedButUnparseableValuesDecodeToEmptyNotCsvDebris`, `legacyCsvStartingWithABracketIsNotLostAsEmpty`)
 * match it. The rule both platforms implement: a value that opens `["` or `[]` is JSON and decodes
 * only when it is a well-formed JSON array whose elements are all strings with no trailing comma;
 * anything else of that shape is a corrupt write and decodes to `[]`. A value that does not open
 * that way is legacy CSV.
 */
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE)
class TagCodecIosParityTest {

    private val none = emptyList<String>()

    private fun l(vararg s: String) = listOf(*s)

    /** raw -> the iOS result. Raw strings keep JSON escapes literal; plain strings carry real control characters. */
    private val table: List<Pair<String, List<String>>> = listOf(
        // ── The gate: JSON-shaped only when it opens `["` or `[]` ───────────────────────────
        "[WIP],x" to l("[WIP]", "x"),
        "[a],[b]" to l("[a]", "[b]"),
        "[draft,x" to l("[draft", "x"),
        "[1,2]" to l("[1", "2]"),
        "[null]" to l("[null]"),
        "[1]" to l("[1]"),
        "[WIP]" to l("[WIP]"),
        "[broken" to l("[broken"),
        "[ , ]" to l("[", "]"),
        "[,]" to l("[", "]"),
        """['a']""" to l("['a']"),
        """[["a"]]""" to l("""[["a"]]"""),
        "﻿[\"a\"]" to l("﻿[\"a\"]"),
        // ── Well-formed JSON arrays of strings ──────────────────────────────────────────────
        "[]" to none,
        "[ ]" to none,
        """[""]""" to none,
        """[ "" , " " ]""" to none,
        """["a",""]""" to l("a"),
        """["a"]""" to l("a"),
        """[ "a" ]""" to l("a"),
        """["a" , "b"]""" to l("a", "b"),
        """["a, b","c"]""" to l("a, b", "c"),
        """["a,]","b"]""" to l("a,]", "b"),
        """["a\",b"]""" to l("a\",b"),
        """["\\"]""" to l("\\"),
        """["\/"]""" to l("/"),
        """["A"]""" to l("A"),
        """["é"]""" to l("é"),
        """["🚀"]""" to l("🚀"),
        """["\u0000"]""" to l("\u0000"),
        "[\"a b\"]" to l("a b"),
        // ── Whitespace: the value is trimmed; between tokens only JSON whitespace is allowed ──
        "  [\"a\"]  " to l("a"),
        "\n\t[\"a\",\"b\"]\n" to l("a", "b"),
        "[\"a\"] " to l("a"),
        "[\"a\"\n,\n\"b\"]" to l("a", "b"),
        "[\"a\"\r\n,\"b\"]" to l("a", "b"),
        "[\"a\", \"b\"]" to none,
        "[ \"a\"]" to none,
        "[\"a\"\u0000]" to none,
        "[\"a\"]﻿" to none,
        // Trim set: Foundation's whitespacesAndNewlines trims U+0085 but not U+001C..U+001F
        // (Kotlin's default trim is the other way round).
        "\u0085a,b" to l("a", "b"),
        "a,b\u0085" to l("a", "b"),
        "\u001Fa,b" to l("\u001Fa", "b"),
        "a,\u001Cb" to l("a", "\u001Cb"),
        "[\"a\"]\u0085" to l("a"),
        "[\"\u0085a\"]" to l("a"),
        "[\"a\"]\u001C" to none,
        "[\"\u001Ca\"]" to none,
        // ── JSON-shaped but not a strict array of strings: corrupt, so [] ───────────────────
        """["a"""" to none,
        """["a"]x""" to none,
        """["a"] trailing""" to none,
        """["a",1]""" to none,
        """["a",1.5]""" to none,
        """["a",null]""" to none,
        """["a",true]""" to none,
        """["a",["b"]]""" to none,
        """["a",""" to none,
        """["a",]""" to none,
        """["a"  ,]""" to none,
        """["a","b",]""" to none,
        """["a",]]""" to none,
        """["a","b""" to none,
        """["broken""" to none,
        "[  \"a" to none,
        """["a" "b"]""" to none,
        """["a",,"b"]""" to none,
        """["a"];""" to none,
        """["a"]]""" to none,
        """["a"}""" to none,
        """["a":1]""" to none,
        """["a"/*c*/]""" to none,
        """["a"//c""" to none,
        // ── Strings: strict escapes, no raw control characters, no lone surrogates ──────────
        "[\"a\tb\"]" to none,
        "[\"a\u0001b\"]" to none,
        """["\x"]""" to none,
        """["\"]""" to none,
        """["\\\"]""" to none,
        """["a\u00"]""" to none,
        """["\ud800"]""" to none,
        """["\udc00"]""" to none,
    )

    @Test
    fun `decode matches the iOS TagCodec on every row`() {
        val mismatches = table.mapNotNull { (raw, ios) ->
            val android = TagCodec.decode(raw)
            if (android == ios) null else "decode($raw) = $android, iOS = $ios"
        }
        assertTrue("${mismatches.size} of ${table.size} rows diverge from iOS:\n" + mismatches.joinToString("\n"), mismatches.isEmpty())
    }

    @Test
    fun `every row the iOS suite states is in the table`() {
        // The rows stated by ios/CurioTests/TagCodecTests.swift (jsonGateTable and the corrupt-write list).
        val stated = listOf(
            "[WIP],x" to l("[WIP]", "x"), "[a],[b]" to l("[a]", "[b]"), "[draft,x" to l("[draft", "x"),
            "[]" to none, """[""]""" to none, """["a\",b"]""" to l("a\",b"), "[1,2]" to l("[1", "2]"),
            "[null]" to l("[null]"), """  ["a, b","c"]  """ to l("a, b", "c"), """[ "a" ]""" to l("a"),
            """["a,]","b"]""" to l("a,]", "b"),
            """["a"""" to none, """["a"]x""" to none, """["a",1]""" to none, """["a",""" to none,
            """["a",]""" to none, """["a","b""" to none, """["a"] trailing""" to none, """["broken""" to none,
            "[  \"a" to none,
        )
        stated.forEach { (raw, ios) ->
            assertEquals("decode($raw)", ios, TagCodec.decode(raw))
        }
    }

    @Test
    fun `a tag with an unpaired surrogate does not wipe the row's other tags`() {
        // A Kotlin string can hold a lone surrogate (a truncated emoji); a Swift String cannot, and
        // the strict decoder rejects one. encode must therefore never write one: it substitutes
        // U+FFFD, exactly what Swift does when it builds the string.
        val decoded = TagCodec.decode(TagCodec.encode(listOf("ok", "trunc\uD83D", "\uDE80lead", "pair 🚀")))
        assertEquals(listOf("ok", "trunc�", "�lead", "pair 🚀"), decoded)
    }

    @Test
    fun `encode output always decodes back`() {
        val tags = listOf("say \"hi\"", "back\\slash", "a/b", "ml, transformers", "[x]", "[\"nested\"]", "émoji 🚀")
        assertEquals(tags, TagCodec.decode(TagCodec.encode(tags)))
    }
}
