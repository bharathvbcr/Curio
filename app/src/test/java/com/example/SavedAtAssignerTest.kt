package com.example

import com.example.domain.model.SavedAtAssigner
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Port of the iOS `SavedAtAssigner` tests (`DeskOverhaulTests` / `MacDeskLibraryTests`) plus the
 * adversarial cases. The algorithm must stay identical to `SavedAtAssigner.swift`.
 */
class SavedAtAssignerTest {

    private fun assign(
        ids: List<String>,
        existing: Map<String, Long> = emptyMap(),
        now: Long = 5_000,
        older: Boolean = false
    ) = SavedAtAssigner.assign(ids, existing, now, older)

    // ── Ported from iOS ──────────────────────────────────────────────────────

    @Test
    fun `first import orders by X rank not posting time`() {
        val assigned = assign(listOf("old", "new"))
        assertTrue(assigned.getValue("old") > assigned.getValue("new"))
        assertEquals(5_000L, assigned["old"])
        assertEquals(4_999L, assigned["new"])
    }

    @Test
    fun `existing savedAt is kept and new rows slot below the neighbour`() {
        val assigned = assign(listOf("kept", "fresh"), existing = mapOf("kept" to 100L), now = 9_000)
        assertEquals(100L, assigned["kept"])
        assertEquals(99L, assigned["fresh"])
    }

    @Test
    fun `load older anchors below the oldest savedAt`() {
        val assigned = assign(listOf("older"), existing = mapOf("already" to 80L), now = 9_000, older = true)
        assertEquals(79L, assigned["older"])
    }

    // ── Collisions and stepping ──────────────────────────────────────────────

    @Test
    fun `a taken value is skipped, not reused`() {
        val assigned = assign(
            listOf("a", "n"),
            existing = mapOf("a" to 100L, "x" to 99L),
            now = 9_000
        )
        assertEquals(100L, assigned["a"])
        assertEquals("99 belongs to x, so the new row steps to 98", 98L, assigned["n"])
    }

    @Test
    fun `a long contiguous run is stepped over`() {
        val existing = (0 until 300).associate { "e$it" to (1_000L - it) } // 1000 down to 701
        val assigned = assign(listOf("e0", "n"), existing = existing, now = 50_000)
        assertEquals(1_000L, assigned["e0"])
        assertEquals("999..701 are all taken, so the next free slot is 700", 700L, assigned["n"])
    }

    @Test
    fun `new rows go above the stored newest even when the clock is behind`() {
        val assigned = assign(listOf("n1", "n2"), existing = mapOf("a" to 5_000L), now = 1_000)
        assertEquals(5_001L, assigned["n1"])
        assertEquals("5000 is taken, so n2 steps down to 4999", 4_999L, assigned["n2"])
    }

    @Test
    fun `an existing row between two new ones anchors the lower neighbour`() {
        val assigned = assign(listOf("n1", "kept", "n2"), existing = mapOf("kept" to 100L), now = 5_000)
        assertEquals(5_000L, assigned["n1"])
        assertEquals(100L, assigned["kept"])
        assertEquals(99L, assigned["n2"])
    }

    // ── Zero / unset handling ────────────────────────────────────────────────

    @Test
    fun `existing zero is kept as zero and never counted as the oldest`() {
        val assigned = assign(listOf("z", "n"), existing = mapOf("z" to 0L), now = 5_000)
        assertEquals("a pre-column row keeps 0", 0L, assigned["z"])
        assertEquals("with no non-zero neighbour the first page anchors below now", 4_999L, assigned["n"])
    }

    @Test
    fun `all existing zero with load older anchors below now`() {
        val assigned = assign(listOf("n"), existing = mapOf("a" to 0L, "b" to 0L), now = 5_000, older = true)
        assertEquals(4_999L, assigned["n"])
    }

    @Test
    fun `load older with no existing rows at all anchors below now`() {
        val assigned = assign(listOf("n1", "n2"), now = 7_000, older = true)
        assertEquals(6_999L, assigned["n1"])
        assertEquals(6_998L, assigned["n2"])
    }

    @Test
    fun `mixed zero and non-zero existing rows`() {
        val assigned = assign(
            listOf("a", "b", "c"),
            existing = mapOf("a" to 0L, "b" to 50L),
            now = 9_000
        )
        assertEquals(0L, assigned["a"])
        assertEquals(50L, assigned["b"])
        assertEquals(49L, assigned["c"])
    }

    // ── Boundaries ───────────────────────────────────────────────────────────

    @Test
    fun `empty page assigns nothing`() {
        assertTrue(assign(emptyList(), existing = mapOf("a" to 1L)).isEmpty())
    }

    @Test
    fun `a page of only existing rows changes nothing`() {
        val existing = mapOf("a" to 30L, "b" to 20L, "c" to 0L)
        assertEquals(existing, assign(listOf("a", "b", "c"), existing = existing))
    }

    @Test
    fun `five hundred new rows get unique strictly descending values`() {
        val ids = (0 until 500).map { "id$it" }
        val assigned = assign(ids, now = 1_000_000)
        val values = ids.map { assigned.getValue(it) }
        assertEquals(500, values.toSet().size)
        assertEquals(values.sortedDescending(), values)
        assertEquals(1_000_000L, values.first())
    }

    @Test
    fun `a repeated id in one page still yields a value for every distinct id`() {
        // Parity with the Swift implementation: the second occurrence is treated as another new
        // row (it is not in `existingSavedAt`), so the later value wins in the result map.
        val assigned = assign(listOf("a", "b", "a"), now = 100)
        assertEquals(setOf("a", "b"), assigned.keys)
        assertNotNull(assigned["a"])
        assertEquals(98L, assigned["a"])
        assertEquals(99L, assigned["b"])
    }

    @Test
    fun `second page of a full sync continues below the first page`() {
        val first = assign(listOf("p1a", "p1b"), now = 10_000)
        val second = assign(listOf("p2a", "p2b"), existing = first, now = 10_000, older = true)
        assertEquals(9_998L, second["p2a"])
        assertEquals(9_997L, second["p2b"])
        assertTrue(second.getValue("p2a") < first.getValue("p1b"))
    }
}
