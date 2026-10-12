package com.example

import com.example.data.local.BookmarkEntity
import com.example.data.repo.BookmarkRepositoryImpl
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * Known issue ft-7e89188: cloud pull never adopts a newer curation edit made on another device.
 *
 * [BookmarkRepositoryImpl.mergeCloudPull] applies last-writer-wins to CONTENT fields only
 * (`cloudNewer`, BookmarkRepositoryImpl.kt). `notes`, `spaceId`, `isFavorite` and
 * `isSavedForLater` are copied from the local row unconditionally, so device A keeps its stale
 * note/Space even when the cloud document is provably newer. The design is in
 * `docs/design/sync-last-writer-wins.md`.
 *
 * Scenario: device A holds the row with note "A-old" / Space "space_A". Device B edited both
 * later; the cloud document carries the edit and a server stamp newer than A's local stamp.
 * (The shipped push payload does not upload `notes` yet; this test models the post-fix cloud
 * document, which is what the merge must be able to honour.)
 *
 * STRICT EXPECTED FAILURE: the LWW assertion is wrapped in [assertThrows], so this class is
 * green today because the bug exists. When ft-7e89 lands the wrapped assertion starts passing,
 * [assertThrows] fails, and this build breaks on purpose: flip to a plain assertion when
 * ft-7e89 lands (call [assertAdopted] directly and delete the assertThrows wrapper).
 *
 * `favorites stay local even when cloud is newer` in CloudPullMergeHardeningTest deliberately
 * locks in the opposite rule for the boolean flags; ft-7e89 must revisit that test too (see the
 * design note, "Per-field versus per-row").
 */
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE)
class CloudPullCurationLwwKnownIssueTest {

    private val localStamp = 1_000L
    private val cloudStamp = 2_000L

    private fun deviceALocalRow() = BookmarkEntity(
        id = "lwwc1", text = "body", createdAt = 1L, userId = "u1",
        notes = "A-old", spaceId = "space_A", updatedAt = localStamp
    )

    private fun deviceBEditedCloudRow() = BookmarkEntity(
        id = "lwwc1", text = "", createdAt = 1L, userId = "u1",
        title = "t", notes = "B-new", spaceId = "space_B"
    )

    private fun pull(cloudStampMs: Long): BookmarkEntity =
        BookmarkRepositoryImpl.mergeCloudPull(
            existingById = mapOf("lwwc1" to deviceALocalRow()),
            fresh = listOf(deviceBEditedCloudRow()),
            cloudUpdatedAtById = mapOf("lwwc1" to cloudStampMs)
        ).single { it.id == "lwwc1" }

    /** The behaviour ft-7e89 must deliver: the later edit (device B) is adopted by device A. */
    private fun assertAdopted(merged: BookmarkEntity) {
        assertEquals("notes edited later on device B must be adopted", "B-new", merged.notes)
        assertEquals("spaceId edited later on device B must be adopted", "space_B", merged.spaceId)
    }

    @Test
    fun `KNOWN ISSUE ft-7e89 newer cloud curation is not adopted yet`() {
        val merged = pull(cloudStampMs = cloudStamp)
        val failure = assertThrows(AssertionError::class.java) { assertAdopted(merged) }
        // Guard the reason: it must fail on the note value, not on an unrelated error.
        assertTrue("unexpected failure: ${failure.message}", failure.message!!.contains("notes edited later"))
    }

    /** Control that must hold before AND after ft-7e89: an older cloud edit never beats local. */
    @Test
    fun `older cloud curation never overwrites a newer local edit`() {
        val merged = pull(cloudStampMs = 500L)
        assertEquals("A-old", merged.notes)
        assertEquals("space_A", merged.spaceId)
    }
}
