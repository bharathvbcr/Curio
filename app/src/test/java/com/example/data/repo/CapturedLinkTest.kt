package com.example.data.repo

import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/** The same rows as `CaptureAndQueryTests.capturedLinkKeepsPortQueryAndUnicodeHost`. */
class CapturedLinkTest {

    @Test
    fun capturedLinkMatchesSharedFixture() {
        val userDir = System.getProperty("user.dir")
        val direct = File("ios/CurioTests/Fixtures/captured-urls.txt")
        val file = fixtureFile()
        println("captured-urls user.dir=$userDir directExists=${direct.isFile} path=${file.path}")
        assertTrue("user.dir=$userDir fixture missing at ${file.path}", file.isFile)
        var cases = 0
        val failures = mutableListOf<String>()
        for (line in file.readLines()) {
            if (line.isEmpty()) continue
            val tab = line.indexOf('\t')
            assertTrue("fixture line needs a tab: $line", tab > 0)
            val input = line.substring(0, tab)
            val expected = line.substring(tab + 1)
            val actual = firstCapturedLink(input)
            if ("café" in input) {
                assertNotEquals("https://caf", actual)
            }
            if (actual?.contains("xn--") == true) {
                failures += "$input punycode $actual"
            }
            if (expected == "-") {
                if (actual != null) failures += "$input expected nil actual $actual"
            } else if (actual != expected) {
                failures += "$input expected $expected actual ${actual ?: "nil"}"
            }
            cases++
        }
        assertTrue(cases >= 89)
        assertTrue(failures.joinToString("\n"), failures.isEmpty())
    }

    /** Newlines, NUL, and a host long enough that URLComponents gives up are not fixture rows. */
    @Test
    fun capturedLinkAttackWhitespaceNulAndLength() {
        val label300 = "https://" + "a".repeat(300) + ".example/p"
        // URLComponents keeps a 2048-character host and drops the link when the host is longer.
        val host2048 = "https://" + "a".repeat(2040) + ".example/p"
        val host2049 = "https://" + "b".repeat(2041) + ".example/p"
        val label8000 = "https://" + "b".repeat(8000) + ".example/z"
        val nulPath = "https://example.com/a\u0000b"
        val nulQuery = "https://example.com/a?\u0000"
        val nulFragment = "https://example.com/a#\u0000"
        val pairs = listOf(
            "  \nhttps://example.com/a\nmore" to "https://example.com/a",
            "see\thttps://example.com/z\there" to "https://example.com/z",
            "https://ok.example/b\r\nhttp://other.example/c" to "https://ok.example/b",
            "https://example.com/a\u000Btail" to "https://example.com/a",
            "https://example.com/a\u00A0tail" to "https://example.com/a",
            nulPath to null,
            "https://ex\u0000ample.com/a" to null,
            nulQuery to null,
            nulFragment to null,
            label300 to label300,
            host2048 to host2048,
            host2049 to null,
            label8000 to null,
        )
        val failures = mutableListOf<String>()
        for ((input, want) in pairs) {
            val actual = firstCapturedLink(input)
            if (actual != want) {
                val wantText = if (want == null) "nil" else if (want.length > 80) "len ${want.length}" else want
                val gotText = if (actual == null) "nil" else if (actual.length > 80) "len ${actual.length} ${actual.take(24)}" else actual
                failures += "len ${input.length} expected $wantText actual $gotText"
            }
            if (actual != null && actual.length < input.length && want == input) {
                failures += "truncated len ${input.length} to ${actual.length}"
            }
            if (actual == "https://example.com/a" && input.startsWith("https://example.com/a\u0000")) {
                failures += "cut at NUL"
            }
        }
        assertNotEquals(label8000.take(64), firstCapturedLink(label8000))
        assertTrue(failures.joinToString("\n"), failures.isEmpty())
    }

    /**
     * A non-ASCII host scalar has to be a Unicode letter. Alphabetic scalars that are not
     * letters (roman numerals, combining marks, U+1F170) are rejected. NUL outside the token,
     * U+2028, and U+3000 are boundaries; NUL inside the first token is not.
     */
    @Test
    fun capturedLinkAttackShape() {
        val nulBefore = "see \u0000https://ok.example/b"
        val nulInside = "https://bad\u0000.example/a https://ok.example/b"
        val modifier = "https://a\u02B0.example/p"
        val zwj = "https://\uD83D\uDC68\u200D\uD83D\uDC69.example/p"
        val roman = "https://\u2160.example/p"
        val mark = "https://a\u0345.example/p"
        val squared = "https://" + String(Character.toChars(0x1F170)) + ".example/p"
        val querySlash = "https://example.com/a?q=1\\2"
        val lineSep = "https://ok.example/a\u2028https://other.example/b"
        val head = String(Character.toChars(0x1D400))
        val host2048 = head + "a".repeat(2045) + ".x"
        val host2049 = head + "a".repeat(2046) + ".x"
        val link2048 = "https://$host2048/p"
        val link2049 = "https://$host2049/z"
        val oneMb = "x".repeat(1_000_000) + " https://ok.example/end"
        assertTrue(head.codePointCount(0, head.length) == 1)
        assertTrue(head.length == 2)
        assertTrue(host2048.codePointCount(0, host2048.length) == 2048)
        assertTrue(host2048.length == 2049)
        assertTrue(host2049.codePointCount(0, host2049.length) == 2049)
        val pairs = listOf(
            Triple("nul-before", nulBefore, "https://ok.example/b"),
            Triple("nul-inside-first", nulInside, null),
            Triple("ipv4-mapped", "https://[::ffff:127.0.0.1]/a", null),
            Triple("empty-zone", "https://[fe80::1%]/a", null),
            Triple("triple-colon", "https://[:::1]/a", null),
            Triple("second-compression", "https://[1::2::3]/a", null),
            Triple("modifier-letter", modifier, modifier),
            Triple("zwj-emoji", zwj, null),
            Triple("roman-numeral", roman, null),
            Triple("combining-mark", mark, null),
            Triple("squared-letter", squared, null),
            Triple("port-leading-zero", "https://example.com:0443/a", "https://example.com:0443/a"),
            Triple("space-in-host", "https://exam ple.example/a", "https://exam"),
            Triple("backslash-after-query", querySlash, querySlash),
            Triple("line-separator", lineSep, "https://ok.example/a"),
            Triple("ideographic-space", "see\u3000https://ok.example/b", "https://ok.example/b"),
            Triple("percent40-path", "https://cdn.example/files/a%40b.txt", "https://cdn.example/files/a%40b.txt"),
            Triple("percent40-host", "https://a%40b.example/p", null),
            Triple("one-mb", oneMb, "https://ok.example/end"),
            Triple("host-2048-scalars", link2048, link2048),
            Triple("host-2049-scalars", link2049, null),
        )
        val failures = mutableListOf<String>()
        for ((name, input, want) in pairs) {
            val actual = firstCapturedLink(input)
            if (actual != want) {
                failures += "$name expected ${shown(want)} actual ${shown(actual)}"
            }
        }
        if (firstCapturedLink(nulInside) == "https://ok.example/b") {
            failures += "nul-inside-first used the later link"
        }
        if (firstCapturedLink(nulBefore) == null) {
            failures += "nul-before dropped the link"
        }
        assertTrue(failures.joinToString("\n"), failures.isEmpty())
    }

    private fun fixtureFile(): File {
        val start = System.getProperty("user.dir") ?: error("user.dir is unset")
        var dir = File(start)
        repeat(10) {
            val candidate = File(dir, "ios/CurioTests/Fixtures/captured-urls.txt")
            if (candidate.isFile) return candidate
            val parent = dir.parentFile ?: return candidate
            dir = parent
        }
        return File(start, "ios/CurioTests/Fixtures/captured-urls.txt")
    }

    private fun shown(value: String?): String {
        if (value == null) return "nil"
        if (value.codePointCount(0, value.length) > 80) {
            return "len ${value.codePointCount(0, value.length)}"
        }
        val scalars = StringBuilder()
        var i = 0
        while (i < value.length) {
            val cp = value.codePointAt(i)
            if (scalars.isNotEmpty()) scalars.append(' ')
            scalars.append(String.format("U+%04X", cp))
            i += Character.charCount(cp)
        }
        return "$value [$scalars]"
    }
}
