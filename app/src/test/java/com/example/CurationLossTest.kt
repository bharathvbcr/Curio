package com.example

import android.content.Context
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.example.data.local.AppDatabase
import com.example.data.local.BookmarkEntity
import com.example.data.local.TagCodec
import com.example.data.remote.BookmarkCloudMirror
import com.example.data.remote.CloudPullSnapshot
import com.example.data.remote.TokenStore
import com.example.data.remote.XAuthApi
import com.example.data.remote.XBookmarksApi
import com.example.data.repo.BookmarkRepositoryImpl
import com.example.domain.model.Bookmark
import com.squareup.moshi.Moshi
import com.squareup.moshi.kotlin.reflect.KotlinJsonAdapterFactory
import kotlinx.coroutines.runBlocking
import okhttp3.mockwebserver.MockWebServer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import retrofit2.Retrofit
import retrofit2.converter.moshi.MoshiConverterFactory
import java.util.Collections

/**
 * Source dedupe must never drop curation. Port of iOS `CurationLossTests` plus the adversarial
 * cases: `deduplicateBySource` folds every duplicate into the keeper (see
 * [com.example.domain.model.BookmarkMerge]) in ONE Room transaction, re-pushes the keeper and
 * deletes the dropped documents from the cloud mirror.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class CurationLossTest {

    /** Records every mirror call; optionally fails deletes to prove the local result is independent. */
    private class RecordingMirror : BookmarkCloudMirror {
        val pushed: MutableList<Bookmark> = Collections.synchronizedList(mutableListOf())
        val deleted: MutableList<String> = Collections.synchronizedList(mutableListOf())
        @Volatile var failDeletes = false

        override suspend fun pushBookmark(userId: String, bookmark: Bookmark) { pushed += bookmark }
        override suspend fun pushBookmarks(userId: String, bookmarks: List<Bookmark>) { pushed += bookmarks }
        override suspend fun pullBookmarks(userId: String) = CloudPullSnapshot(emptyList(), emptyMap())
        override suspend fun deleteBookmarks(ids: List<String>) {
            if (failDeletes) throw IllegalStateException("cloud down")
            deleted += ids
        }
    }

    private lateinit var server: MockWebServer
    private lateinit var db: AppDatabase
    private lateinit var repo: BookmarkRepositoryImpl
    private val mirror = RecordingMirror()

    private val uid = "u"
    private val source = "2401.00001"

    @Before
    fun setup() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        server = MockWebServer().also { it.start() }
        val moshi = Moshi.Builder().addLast(KotlinJsonAdapterFactory()).build()
        val retrofit = Retrofit.Builder()
            .baseUrl(server.url("/"))
            .addConverterFactory(MoshiConverterFactory.create(moshi))
            .build()
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java)
            .allowMainThreadQueries().build()
        val tokenStore = TokenStore(context)
        runBlocking { tokenStore.saveTokens(accessToken = "acc", refreshToken = "ref", userId = uid) }
        repo = BookmarkRepositoryImpl(
            retrofit.create(XBookmarksApi::class.java),
            db.bookmarkDao(), db.spaceDao(), tokenStore, mirror, retrofit.create(XAuthApi::class.java)
        )
    }

    @After
    fun teardown() {
        repo.close()
        server.shutdown()
        db.close()
    }

    private fun row(
        id: String,
        createdAt: Long,
        sourceId: String? = source,
        user: String = uid,
        tags: List<String> = emptyList(),
        notes: String? = null,
        favorite: Boolean = false,
        later: Boolean = false,
        spaceId: String? = null,
        summary: String? = null,
        ocr: String? = null,
        savedAt: Long = 0,
        refs: Int = 1,
        sourceType: String? = "ARXIV",
        sourceTitle: String? = "Attention",
        url: String? = null
    ) = BookmarkEntity(
        id = id, text = "text $id", createdAt = createdAt, userId = user,
        tags = TagCodec.encode(tags), notes = notes, isFavorite = favorite, isSavedForLater = later,
        spaceId = spaceId, summary = summary, ocrText = ocr, savedAt = savedAt, referenceCount = refs,
        sourceType = sourceType, sourceId = sourceId, sourceTitle = sourceTitle, url = url
    )

    private fun insert(vararg rows: BookmarkEntity) = runBlocking { db.bookmarkDao().insertBookmarks(rows.toList()) }

    private fun all(user: String = uid) = runBlocking { db.bookmarkDao().getBookmarksByUserDirect(user) }

    private fun one(id: String = "keep"): BookmarkEntity = runBlocking { db.bookmarkDao().getBookmarkById(id) }!!

    private fun tagsOf(e: BookmarkEntity) = TagCodec.decode(e.tags)

    /** Polls until [condition] holds: mirror calls run fire-and-forget on the repository's IO scope. */
    private fun awaitMirror(what: String, condition: () -> Boolean) {
        val deadline = System.currentTimeMillis() + 10_000
        while (!condition()) {
            if (System.currentTimeMillis() > deadline) fail("timed out waiting for mirror: $what")
            Thread.sleep(20)
        }
    }

    // ── Port of iOS CurationLossTests ────────────────────────────────────────

    @Test
    fun `source dedupe keeps notes and stars from the dropped row`() {
        insert(
            row("keep", createdAt = 10),
            row("drop", createdAt = 20, favorite = true, notes = "read the appendix")
        )
        val removed = runBlocking { repo.deduplicateBySource(uid) }

        assertEquals(1, removed)
        val rows = all()
        assertEquals(1, rows.size)
        val kept = rows.single()
        assertEquals("keep", kept.id)
        assertTrue(kept.isFavorite)
        assertEquals("read the appendix", kept.notes)
        assertEquals(2, kept.referenceCount)
    }

    // ── Everything iOS BookmarkMerge.fold preserves ──────────────────────────

    @Test
    fun `saved-for-later and favourite flags survive from any dropped row`() {
        insert(
            row("keep", 10),
            row("d1", 20, later = true),
            row("d2", 30, favorite = true)
        )
        runBlocking { repo.deduplicateBySource(uid) }
        val kept = one()
        assertTrue(kept.isSavedForLater)
        assertTrue(kept.isFavorite)
    }

    @Test
    fun `tags union is trimmed and case-insensitive, keeping first casing`() {
        insert(
            row("keep", 10, tags = listOf("ML", " nlp ")),
            row("drop", 20, tags = listOf("ml", "NLP", "vision", "  ", ""))
        )
        runBlocking { repo.deduplicateBySource(uid) }
        assertEquals(listOf("ML", "nlp", "vision"), tagsOf(one()))
    }

    @Test
    fun `notes are joined, blanks skipped and identical notes deduplicated`() {
        insert(
            row("keep", 10, notes = "first"),
            row("d1", 20, notes = "  "),
            row("d2", 30, notes = "second"),
            row("d3", 40, notes = " first ")
        )
        runBlocking { repo.deduplicateBySource(uid) }
        assertEquals("first\n\nsecond", one().notes)
    }

    @Test
    fun `a note on a dropped row is kept when the keeper has none`() {
        insert(row("keep", 10), row("drop", 20, notes = "only here"))
        runBlocking { repo.deduplicateBySource(uid) }
        assertEquals("only here", one().notes)
    }

    @Test
    fun `space follows the keeper, else the first dropped row that has one`() {
        insert(
            row("keep", 10, spaceId = null),
            row("d1", 30, spaceId = "space_b"),
            row("d2", 20, spaceId = "space_a")
        )
        runBlocking { repo.deduplicateBySource(uid) }
        // d2 is older than d1, so its Space wins deterministically.
        assertEquals("space_a", one().spaceId)
    }

    @Test
    fun `conflicting spaces keep the keepers`() {
        insert(row("keep", 10, spaceId = "space_keep"), row("drop", 20, spaceId = "space_other"))
        runBlocking { repo.deduplicateBySource(uid) }
        assertEquals("space_keep", one().spaceId)
    }

    @Test
    fun `blank space strings on dropped rows are ignored`() {
        insert(row("keep", 10), row("drop", 20, spaceId = ""))
        runBlocking { repo.deduplicateBySource(uid) }
        assertTrue(one().spaceId.isNullOrEmpty())
    }

    @Test
    fun `summary ocr and deep fields fill from dropped rows`() {
        insert(
            row("keep", 10, summary = null, ocr = "short"),
            row("drop", 20, summary = "the summary", ocr = "a much longer ocr transcript")
        )
        runBlocking { repo.deduplicateBySource(uid) }
        val kept = one()
        assertEquals("the summary", kept.summary)
        assertEquals("a much longer ocr transcript", kept.ocrText)
    }

    @Test
    fun `keeper summary wins over a dropped rows summary`() {
        insert(row("keep", 10, summary = "mine"), row("drop", 20, summary = "theirs and longer"))
        runBlocking { repo.deduplicateBySource(uid) }
        assertEquals("mine", one().summary)
    }

    @Test
    fun `earliest non-zero savedAt wins and zero is ignored`() {
        insert(
            row("keep", 10, savedAt = 0),
            row("d1", 20, savedAt = 900),
            row("d2", 30, savedAt = 300),
            row("d3", 40, savedAt = 0)
        )
        runBlocking { repo.deduplicateBySource(uid) }
        assertEquals(300L, one().savedAt)
    }

    @Test
    fun `savedAt stays zero when every row is unset`() {
        insert(row("keep", 10), row("drop", 20))
        runBlocking { repo.deduplicateBySource(uid) }
        assertEquals(0L, one().savedAt)
    }

    @Test
    fun `reference counts are summed`() {
        insert(row("keep", 10, refs = 2), row("d1", 20, refs = 3), row("d2", 30, refs = 1))
        runBlocking { repo.deduplicateBySource(uid) }
        assertEquals(6, one().referenceCount)
    }

    @Test
    fun `a negative reference count contributes nothing and the total is at least one`() {
        insert(row("keep", 10, refs = -4), row("drop", 20, refs = -9))
        runBlocking { repo.deduplicateBySource(uid) }
        assertEquals(1, one().referenceCount)
    }

    @Test
    fun `the keeper's embedding survives and a dropped row's is adopted when the keeper has none`() {
        val a = byteArrayOf(1, 2, 3, 4)
        val b = byteArrayOf(9, 9, 9, 9)
        insert(row("keep", 10), row("drop", 20))
        embed("keep" to a, "drop" to b)
        runBlocking { repo.deduplicateBySource(uid) }
        assertTrue(embeddings().getValue("keep").contentEquals(a))
        assertEquals("the dropped row's vector goes with it", setOf("keep"), embeddings().keys)

        db.clearAllTables()
        insert(row("keep", 10), row("drop", 20), row("drop2", 30))
        embed("drop" to b, "drop2" to a)
        runBlocking { repo.deduplicateBySource(uid) }
        assertTrue(embeddings().getValue("keep").contentEquals(b))
        assertEquals(setOf("keep"), embeddings().keys)
    }

    @Test
    fun `a fold that commits invalidates cached vectors and an empty one does not`() {
        var invalidations = 0
        repo.addEmbeddingInvalidationListener { invalidations++ }
        insert(row("only", 10))
        runBlocking { repo.deduplicateBySource(uid) }
        assertEquals(0, invalidations)

        insert(row("dup", 20))
        runBlocking { repo.mergeDuplicates("only", listOf("dup")) }
        assertEquals(1, invalidations)
    }

    private fun embed(vararg vectors: Pair<String, ByteArray>) =
        runBlocking { db.bookmarkDao().updateEmbeddings(vectors.toList()) }

    private fun embeddings(): Map<String, ByteArray> =
        runBlocking { db.bookmarkDao().getIdsAndEmbeddings(uid) }.associate { it.id to it.embedding!! }

    // ── Keeper selection and group handling ──────────────────────────────────

    @Test
    fun `oldest row is the keeper and keeps its own text and createdAt`() {
        insert(row("late", 500), row("early", 100), row("mid", 300))
        runBlocking { repo.deduplicateBySource(uid) }
        val kept = all().single()
        assertEquals("early", kept.id)
        assertEquals(100L, kept.createdAt)
        assertEquals("text early", kept.text)
    }

    @Test
    fun `equal createdAt picks the smaller id deterministically`() {
        insert(row("b", 100, notes = "nb"), row("a", 100, notes = "na"))
        runBlocking { repo.deduplicateBySource(uid) }
        assertEquals("a", all().single().id)
        assertEquals("na\n\nnb", all().single().notes)
    }

    @Test
    fun `three or more duplicates collapse to one and all curation survives`() {
        insert(
            row("keep", 10, notes = "n0"),
            row("d1", 20, favorite = true, tags = listOf("a")),
            row("d2", 30, later = true, tags = listOf("b")),
            row("d3", 40, notes = "n3", spaceId = "space_x")
        )
        val removed = runBlocking { repo.deduplicateBySource(uid) }
        assertEquals(3, removed)
        val kept = all().single()
        assertTrue(kept.isFavorite && kept.isSavedForLater)
        assertEquals(listOf("a", "b"), tagsOf(kept))
        assertEquals("n0\n\nn3", kept.notes)
        assertEquals("space_x", kept.spaceId)
        assertEquals(4, kept.referenceCount)
    }

    @Test
    fun `independent source groups merge independently`() {
        insert(
            row("a1", 10, sourceId = "S1", notes = "a1"), row("a2", 20, sourceId = "S1", notes = "a2"),
            row("b1", 10, sourceId = "S2", notes = "b1"), row("b2", 20, sourceId = "S2", notes = "b2"),
            row("solo", 5, sourceId = "S3", notes = "alone")
        )
        val removed = runBlocking { repo.deduplicateBySource(uid) }
        assertEquals(2, removed)
        assertEquals(setOf("a1", "b1", "solo"), all().map { it.id }.toSet())
        assertEquals("a1\n\na2", one("a1").notes)
        assertEquals("b1\n\nb2", one("b1").notes)
        assertEquals("alone", one("solo").notes)
    }

    @Test
    fun `a very large group folds into one row without losing anything`() {
        val rows = (0 until 1_200).map { i ->
            row(
                "r%04d".format(i), createdAt = 1_000L + i,
                notes = "note $i", tags = listOf("t${i % 7}"),
                favorite = i == 1_100, spaceId = if (i == 900) "space_late" else null,
                savedAt = if (i % 2 == 0) 0 else 5_000L - i
            )
        }
        insert(*rows.toTypedArray())

        val removed = runBlocking { repo.deduplicateBySource(uid) }

        assertEquals(1_199, removed)
        val kept = all().single()
        assertEquals("r0000", kept.id)
        assertTrue(kept.isFavorite)
        assertEquals("space_late", kept.spaceId)
        assertEquals(1_200, kept.referenceCount)
        assertEquals((0 until 7).map { "t$it" }, tagsOf(kept))
        assertEquals(1_200, kept.notes!!.split("\n\n").size)
        assertEquals("earliest non-zero savedAt = 5000 - 1199", 3_801L, kept.savedAt)
    }

    // ── Boundaries ───────────────────────────────────────────────────────────

    @Test
    fun `empty table is a no-op`() {
        assertEquals(0, runBlocking { repo.deduplicateBySource(uid) })
        assertTrue(all().isEmpty())
    }

    @Test
    fun `a single row is untouched`() {
        val only = row("only", 10, notes = "n", favorite = true, tags = listOf("x"))
        insert(only)
        assertEquals(0, runBlocking { repo.deduplicateBySource(uid) })
        assertEquals("n", one("only").notes)
        assertEquals(1, one("only").referenceCount)
    }

    @Test
    fun `rows without a source id are never merged`() {
        insert(row("n1", 10, sourceId = null, notes = "x"), row("n2", 20, sourceId = null, notes = "y"))
        assertEquals(0, runBlocking { repo.deduplicateBySource(uid) })
        assertEquals(2, all().size)
    }

    @Test
    fun `rows with a blank source id are never merged`() {
        insert(row("e1", 10, sourceId = "", notes = "x"), row("e2", 20, sourceId = "", notes = "y"), row("w", 30, sourceId = "  "))
        assertEquals(0, runBlocking { repo.deduplicateBySource(uid) })
        assertEquals(3, all().size)
    }

    @Test
    fun `all-blank curation folds cleanly`() {
        insert(
            row("keep", 10, notes = null, tags = emptyList()),
            row("drop", 20, notes = "   ", tags = listOf(" ", ""))
        )
        runBlocking { repo.deduplicateBySource(uid) }
        val kept = one()
        assertNull(kept.notes)
        assertTrue(tagsOf(kept).isEmpty())
        assertEquals(false, kept.isFavorite)
        assertEquals(2, kept.referenceCount)
    }

    @Test
    fun `another users rows with the same source id are untouched`() {
        insert(
            row("keep", 10, notes = "mine"), row("drop", 20, favorite = true),
            row("theirs1", 10, user = "other", notes = "private"), row("theirs2", 20, user = "other")
        )
        runBlocking { repo.deduplicateBySource(uid) }
        assertEquals(1, all(uid).size)
        val theirs = all("other")
        assertEquals(setOf("theirs1", "theirs2"), theirs.map { it.id }.toSet())
        assertEquals("private", one("theirs1").notes)
        assertEquals(1, one("theirs1").referenceCount)
        // And nothing of the other user was pushed or deleted in the cloud.
        awaitMirror("keeper push") { mirror.pushed.any { it.id == "keep" } }
        assertTrue(mirror.pushed.none { it.userId == "other" })
        assertTrue(mirror.deleted.none { it.startsWith("theirs") })
    }

    @Test
    fun `running dedupe twice equals running it once`() {
        insert(row("keep", 10, notes = "a"), row("d1", 20, notes = "b", tags = listOf("t")), row("d2", 30, favorite = true))
        assertEquals(2, runBlocking { repo.deduplicateBySource(uid) })
        val once = one()
        assertEquals(0, runBlocking { repo.deduplicateBySource(uid) })
        val twice = one()
        assertEquals(once.notes, twice.notes)
        assertEquals(once.tags, twice.tags)
        assertEquals(once.referenceCount, twice.referenceCount)
        assertEquals(once.isFavorite, twice.isFavorite)
        assertEquals(once.savedAt, twice.savedAt)
        assertEquals(1, all().size)
    }

    // ── Atomicity ────────────────────────────────────────────────────────────

    @Test
    fun `a failure while deleting a duplicate rolls the whole merge back`() {
        insert(row("keep", 10, notes = "mine"), row("boom", 20, favorite = true, notes = "theirs"))
        // The delete of "boom" aborts; the keeper REPLACE that already ran must be undone with it.
        db.openHelper.writableDatabase.execSQL(
            "CREATE TRIGGER fail_delete BEFORE DELETE ON bookmarks WHEN OLD.id = 'boom' " +
                "BEGIN SELECT RAISE(ABORT, 'boom'); END"
        )

        var failed = false
        try {
            runBlocking { repo.deduplicateBySource(uid) }
        } catch (e: Exception) {
            failed = true
        }

        assertTrue("the aborted delete must surface", failed)
        assertEquals(setOf("keep", "boom"), all().map { it.id }.toSet())
        assertEquals("keeper must be exactly as before", "mine", one().notes)
        assertEquals(false, one().isFavorite)
        assertEquals(1, one().referenceCount)
        assertEquals("duplicate must be intact", "theirs", one("boom").notes)
        assertTrue("nothing may be mirrored for a rolled-back merge", mirror.deleted.isEmpty())
    }

    // ── Cloud mirror ─────────────────────────────────────────────────────────

    @Test
    fun `the merged keeper is re-pushed and the dropped documents are deleted`() {
        insert(
            row("keep", 10, notes = "a"),
            row("d1", 20, favorite = true, spaceId = "space_x"),
            row("d2", 30, later = true)
        )
        runBlocking { repo.deduplicateBySource(uid) }

        awaitMirror("keeper push") { mirror.pushed.any { it.id == "keep" } }
        awaitMirror("dropped deletes") { mirror.deleted.toSet() == setOf("d1", "d2") }
        val pushed = mirror.pushed.last { it.id == "keep" }
        assertTrue("pushed copy is the merged row", pushed.isFavorite && pushed.isSavedForLater)
        assertEquals("space_x", pushed.spaceId)
        assertNotNull(pushed.sourceId)
        assertTrue("dropped rows are never re-pushed", mirror.pushed.none { it.id == "d1" || it.id == "d2" })
    }

    @Test
    fun `nothing is mirrored when there is nothing to dedupe`() {
        insert(row("a", 10, sourceId = "S1"), row("b", 20, sourceId = "S2"))
        runBlocking { repo.deduplicateBySource(uid) }
        Thread.sleep(300)
        assertTrue(mirror.pushed.isEmpty())
        assertTrue(mirror.deleted.isEmpty())
    }

    @Test
    fun `a failing cloud delete does not undo the local merge`() {
        mirror.failDeletes = true
        insert(row("keep", 10), row("drop", 20, notes = "kept"))
        val removed = runBlocking { repo.deduplicateBySource(uid) }
        assertEquals(1, removed)
        assertEquals("kept", one().notes)
        assertEquals(1, all().size)
    }

    // ── What counts as "the same source": (sourceType, kind, trimmed id) ─────

    @Test
    fun `a GitHub repo and a Hugging Face model sharing an id are different sources`() {
        insert(
            row("gh", 10, sourceId = "acme/widget", sourceType = "GITHUB", notes = "repo"),
            row("hf", 20, sourceId = "acme/widget", sourceType = "HUGGING_FACE", notes = "model")
        )
        assertEquals(0, runBlocking { repo.deduplicateBySource(uid) })
        assertEquals(setOf("gh", "hf"), all().map { it.id }.toSet())
        assertEquals("repo", one("gh").notes)
        assertEquals("model", one("hf").notes)
    }

    @Test
    fun `a Hugging Face model and a dataset sharing an id are different sources`() {
        insert(
            row("model", 10, sourceId = "acme/widget", sourceType = "HUGGING_FACE", url = "https://huggingface.co/acme/widget"),
            row("data", 20, sourceId = "acme/widget", sourceType = "HUGGING_FACE", url = "https://huggingface.co/datasets/acme/widget"),
            row("space", 30, sourceId = "acme/widget", sourceType = "HUGGING_FACE", url = "https://www.huggingface.co/spaces/acme/widget")
        )
        assertEquals(0, runBlocking { repo.deduplicateBySource(uid) })
        assertEquals(3, all().size)
    }

    @Test
    fun `two rows of one Hugging Face dataset still merge`() {
        insert(
            row("a", 10, sourceId = "acme/widget", sourceType = "HUGGING_FACE", url = "https://huggingface.co/datasets/acme/widget", notes = "a"),
            row("b", 20, sourceId = "acme/widget", sourceType = "HUGGING_FACE", url = "huggingface.co/datasets/acme/widget/tree/main", notes = "b")
        )
        assertEquals(1, runBlocking { repo.deduplicateBySource(uid) })
        assertEquals("a\n\nb", one("a").notes)
    }

    @Test
    fun `source ids that differ only by surrounding whitespace are the same source`() {
        insert(
            row("a", 10, sourceId = "2401.00001", notes = "a"),
            row("b", 20, sourceId = " 2401.00001\n", notes = "b")
        )
        assertEquals(1, runBlocking { repo.deduplicateBySource(uid) })
        assertEquals("a\n\nb", one("a").notes)
    }

    @Test
    fun `rows of different source types with the same id keep their own groups`() {
        insert(
            row("a1", 10, sourceId = "S", sourceType = "ARXIV", notes = "a1"),
            row("a2", 20, sourceId = "S", sourceType = "ARXIV", notes = "a2"),
            row("d1", 10, sourceId = "S", sourceType = "DOI", notes = "d1"),
            row("d2", 20, sourceId = "S", sourceType = "DOI", notes = "d2")
        )
        assertEquals(2, runBlocking { repo.deduplicateBySource(uid) })
        assertEquals(setOf("a1", "d1"), all().map { it.id }.toSet())
        assertEquals("a1\n\na2", one("a1").notes)
        assertEquals("d1\n\nd2", one("d1").notes)
    }

    @Test
    fun `a row with no source type groups only with other untyped rows`() {
        insert(
            row("typed", 10, sourceId = "S", sourceType = "ARXIV"),
            row("untyped1", 20, sourceId = "S", sourceType = null),
            row("untyped2", 30, sourceId = "S", sourceType = null)
        )
        assertEquals(1, runBlocking { repo.deduplicateBySource(uid) })
        assertEquals(setOf("typed", "untyped1"), all().map { it.id }.toSet())
    }

    // ── mergeDuplicates (explicit keeper — resolveSource's path) ─────────────

    @Test
    fun `mergeDuplicates keeps the named keeper even when it is the newer row`() {
        insert(row("old", 10, notes = "o"), row("named", 90, notes = "n", favorite = true))
        val merged = runBlocking { repo.mergeDuplicates("named", listOf("old")) }
        assertEquals("named", merged?.id)
        assertEquals(listOf("named"), all().map { it.id })
        assertEquals("n\n\no", one("named").notes)
        assertTrue(one("named").isFavorite)
        awaitMirror("keeper push and delete") { mirror.pushed.any { it.id == "named" } && mirror.deleted == listOf("old") }
    }

    @Test
    fun `mergeDuplicates ignores the keeper listed among its duplicates, repeats and unknown ids`() {
        insert(row("keep", 10, notes = "k"), row("drop", 20, notes = "d"))
        val merged = runBlocking { repo.mergeDuplicates("keep", listOf("keep", "drop", "drop", "ghost")) }
        assertEquals(listOf("keep"), all().map { it.id })
        assertEquals("k\n\nd", merged?.notes)
        assertEquals(2, one().referenceCount)
    }

    @Test
    fun `mergeDuplicates never folds or deletes another users row`() {
        insert(row("keep", 10), row("theirs", 20, user = "other", notes = "private", favorite = true))
        val merged = runBlocking { repo.mergeDuplicates("keep", listOf("theirs")) }
        assertEquals("keep", merged?.id)
        assertNull(one().notes)
        assertEquals("private", one("theirs").notes)
        assertEquals(1, all("other").size)
    }

    @Test
    fun `mergeDuplicates on a missing keeper changes nothing`() {
        insert(row("d", 10, notes = "x"))
        assertNull(runBlocking { repo.mergeDuplicates("ghost", listOf("d")) })
        assertEquals("x", one("d").notes)
        Thread.sleep(200)
        assertTrue(mirror.deleted.isEmpty())
    }

    @Test
    fun `mergeDuplicates with no duplicates returns the keeper untouched`() {
        insert(row("keep", 10, notes = "k"))
        assertEquals("k", runBlocking { repo.mergeDuplicates("keep", emptyList()) }?.notes)
        assertEquals(1, one().referenceCount)
    }
}
