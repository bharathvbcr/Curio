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
}
