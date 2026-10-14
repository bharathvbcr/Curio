package com.example.data.repo

import org.junit.Assert.assertEquals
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
            if (expected == "-") {
                assertEquals(input, null, actual)
            } else {
                assertEquals(input, expected, actual)
            }
            cases++
        }
        assertTrue(cases >= 8)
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
