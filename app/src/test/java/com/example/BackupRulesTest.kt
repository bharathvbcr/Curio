package com.example

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.w3c.dom.Element
import java.io.File
import javax.xml.parsers.DocumentBuilderFactory

/**
 * The Room database holds the user's private library (notes, OCR text, AI summaries, Spaces), so
 * it is deliberately kept out of Google Drive backup and device transfer (commit 0e15273). The
 * SQLite sidecars (write-ahead log, shared memory, and the rollback journal used on low-RAM
 * devices) must be excluded with it, otherwise a restore could bring back part of the database. These rules are plain XML the OS reads, so the test reads the same files.
 */
class BackupRulesTest {

    // -journal is the rollback journal Room uses instead of the WAL (TRUNCATE mode) on low-RAM devices.
    private val excludedDatabaseFiles = setOf(
        "curio_database", "curio_database-wal", "curio_database-shm", "curio_database-journal"
    )
    private val tokenStore = "datastore/curio_tokens.preferences_pb"

    private fun parse(name: String): Element {
        val file = File("src/main/res/xml/$name")
        assertTrue("${file.absolutePath} must exist", file.isFile)
        return DocumentBuilderFactory.newInstance().newDocumentBuilder().parse(file).documentElement
    }

    private fun rules(section: Element): Pair<Set<String>, Int> {
        val excludes = section.getElementsByTagName("exclude")
        val paths = (0 until excludes.length).map { i ->
            val e = excludes.item(i) as Element
            "${e.getAttribute("domain")}:${e.getAttribute("path")}"
        }.toSet()
        return paths to section.getElementsByTagName("include").length
    }

    private fun assertDatabaseAndTokensExcluded(label: String, section: Element) {
        val (paths, includes) = rules(section)
        for (file in excludedDatabaseFiles) {
            assertTrue("$label must exclude database:$file, has $paths", "database:$file" in paths)
        }
        assertTrue("$label must exclude file:$tokenStore, has $paths", "file:$tokenStore" in paths)
        assertEquals("$label must not widen what is backed up with <include>", 0, includes)
    }

    @Test
    fun dataExtractionRulesExcludeDatabaseSidecarsFromCloudBackupAndDeviceTransfer() {
        val root = parse("data_extraction_rules.xml")
        for (tag in listOf("cloud-backup", "device-transfer")) {
            val section = root.getElementsByTagName(tag).item(0) as Element
            assertDatabaseAndTokensExcluded(tag, section)
        }
    }

    @Test
    fun legacyBackupRulesExcludeDatabaseSidecars() {
        assertDatabaseAndTokensExcluded("backup_rules.xml", parse("backup_rules.xml"))
    }
}
