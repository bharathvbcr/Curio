package com.example

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * The "Delete Local Library" confirmation text is user-facing copy about what can be recovered, so
 * it must be true and identical on both platforms. What it claims is pinned to the cloud mirror
 * (`FirebaseSyncManager.buildMinimalMap`, both platforms): it pushes the link, title, flags,
 * Space id and source ids, and never the typed `text`, notes, OCR or summaries.
 */
class DeleteLibraryCopyTest {

    private val marker = Regex("\"(Permanently deletes all of this account's bookmarks[^\"]*)\"")

    private fun message(path: String): String {
        val file = File(path)
        assertTrue("${file.absolutePath} must exist", file.isFile)
        val match = marker.find(file.readText())
        assertTrue("$path must contain the Delete Local Library message", match != null)
        return match!!.groupValues[1]
    }

    private val android get() = message("src/main/java/com/example/ui/SettingsScreen.kt")
    private val ios get() = message("../ios/Curio/Curio/Screens/SettingsScreen.swift")

    @Test
    fun bothPlatformsShowTheSameMessage() {
        assertEquals(ios, android)
    }

    @Test
    fun doesNotImplyACloudSyncToggleOrPromiseTheTypedTextIsAbsent() {
        // Mirroring runs whenever anonymous Firebase auth succeeds; there is no setting to turn on.
        // And a link-less manual bookmark stores a title that is a prefix of the typed text.
        assertFalse(android, android.contains("when it is on"))
        assertFalse(android, android.contains("not the text you typed"))
    }

    @Test
    fun doesNotClaimManualBookmarksAreUnrecoverable() {
        assertFalse(android, android.contains("manual bookmarks and notes cannot be recovered"))
    }

    @Test
    fun saysManualBookmarksReturnFromCloudSyncIfSyncedWithoutTheirFullTextAndThatNotesAreLocalOnly() {
        assertTrue(android, android.contains("Bookmarks from X download again on the next sync."))
        assertTrue(
            android,
            android.contains(
                "Bookmarks you added yourself come back from cloud sync if they were synced, " +
                    "without the full text you typed; notes are stored only on this device and cannot be recovered."
            )
        )
        assertTrue(android, android.contains("Your Spaces themselves and your X session are unaffected."))
    }
}
