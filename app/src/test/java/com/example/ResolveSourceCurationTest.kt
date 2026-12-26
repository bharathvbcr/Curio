package com.example

import android.content.Context
import android.os.Looper
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.example.data.XAiAnalyzer
import com.example.data.ai.CloudTextGenerator
import com.example.data.ai.GenAiAvailability
import com.example.data.ai.LocalKeywordTextGenerator
import com.example.data.ai.NanoTextGenerator
import com.example.data.ai.TextGeneratorSelector
import com.example.data.embedding.EmbeddingModelManager
import com.example.data.embedding.EmbeddingService
import com.example.data.local.AppDatabase
import com.example.data.local.BookmarkEntity
import com.example.data.local.TagCodec
import com.example.data.ocr.OcrAnalyzer
import com.example.data.remote.ArxivClient
import com.example.data.remote.BookmarkCloudMirror
import com.example.data.remote.CloudPullSnapshot
import com.example.data.remote.CrossrefClient
import com.example.data.remote.GithubApi
import com.example.data.remote.HuggingFaceApi
import com.example.data.remote.TokenStore
import com.example.data.remote.XAuthApi
import com.example.data.remote.XBookmarksApi
import com.example.data.repo.BookmarkRepositoryImpl
import com.example.data.semantic.OnDeviceSemanticLayer
import com.example.data.source.SourceResolver
import com.example.domain.model.Bookmark
import com.example.interop.ChronosFlowBridge
import com.example.notifications.CurioActivityController
import com.example.notifications.CurioNotifier
import com.example.notifications.ReminderScheduler
import com.example.ui.BookmarkViewModel
import com.squareup.moshi.Moshi
import com.squareup.moshi.kotlin.reflect.KotlinJsonAdapterFactory
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.runBlocking
import okhttp3.OkHttpClient
import okhttp3.mockwebserver.MockResponse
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
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import retrofit2.Retrofit
import retrofit2.converter.moshi.MoshiConverterFactory
import java.util.Collections

/**
 * `BookmarkViewModel.resolveSource` used to collapse a newly-resolved duplicate into the row that
 * already holds its source with `incrementReferenceCount` + `deleteBookmarks` — the duplicate's
 * notes, stars, tags and Space died with it, and the cloud mirror never saw the keeper change.
 * It now folds through [com.example.domain.model.BookmarkMerge] (iOS `mergeDuplicates`).
 *
 * Drives the real view model over a real in-memory Room database and a recording cloud mirror.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class ResolveSourceCurationTest {

    private class RecordingMirror : BookmarkCloudMirror {
        val pushed: MutableList<Bookmark> = Collections.synchronizedList(mutableListOf())
        val deleted: MutableList<String> = Collections.synchronizedList(mutableListOf())
        override suspend fun pushBookmark(userId: String, bookmark: Bookmark) { pushed += bookmark }
        override suspend fun pushBookmarks(userId: String, bookmarks: List<Bookmark>) { pushed += bookmarks }
        override suspend fun pullBookmarks(userId: String) = CloudPullSnapshot(emptyList(), emptyMap())
        override suspend fun deleteBookmarks(ids: List<String>) { deleted += ids }
    }

    private lateinit var server: MockWebServer
    private lateinit var db: AppDatabase
    private lateinit var repo: BookmarkRepositoryImpl
    private lateinit var viewModel: BookmarkViewModel
    private val mirror = RecordingMirror()
    private val uid = "u"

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
        repo = BookmarkRepositoryImpl(
            retrofit.create(XBookmarksApi::class.java),
            db.bookmarkDao(), db.spaceDao(), tokenStore, mirror, retrofit.create(XAuthApi::class.java)
        )
        val resolver = SourceResolver(
            ArxivClient(OkHttpClient(), server.url("/").toString()),
            retrofit.create(GithubApi::class.java),
            retrofit.create(HuggingFaceApi::class.java),
            CrossrefClient(OkHttpClient(), server.url("/").toString())
        )
        viewModel = buildViewModel(context, repo, resolver, tokenStore)
    }

    @After
    fun teardown() {
        repo.close()
        server.shutdown()
        db.close()
    }

    private fun buildViewModel(
        context: Context,
        repository: BookmarkRepositoryImpl,
        resolver: SourceResolver,
        tokenStore: TokenStore
    ): BookmarkViewModel {
        val xai = FakeXAiApi()
        val aiAnalyzer = XAiAnalyzer(xai)
        val availability = GenAiAvailability(context)
        val localGen = LocalKeywordTextGenerator(aiAnalyzer)
        val textGenerator = TextGeneratorSelector(
            NanoTextGenerator(availability, localGen), CloudTextGenerator(aiAnalyzer), localGen, availability
        )
        return BookmarkViewModel(
            repository, OcrAnalyzer(), aiAnalyzer, EmbeddingService(xai), resolver, textGenerator,
            com.example.data.GrokImageService(xai), EmbeddingModelManager(context, tokenStore), tokenStore,
            ChronosFlowBridge(context),
            CurioActivityController(CoroutineScope(SupervisorJob()), CurioNotifier(context)),
            ReminderScheduler(context),
            OnDeviceSemanticLayer(context, db.semanticCacheDao())
        )
    }

    private fun entity(
        id: String,
        createdAt: Long,
        text: String = "text $id",
        sourceType: String? = null,
        sourceId: String? = null,
        notes: String? = null,
        favorite: Boolean = false,
        later: Boolean = false,
        tags: List<String> = emptyList(),
        spaceId: String? = null,
        refs: Int = 1
    ) = BookmarkEntity(
        id = id, text = text, createdAt = createdAt, userId = uid,
        tags = TagCodec.encode(tags), notes = notes, isFavorite = favorite, isSavedForLater = later,
        spaceId = spaceId, referenceCount = refs, sourceType = sourceType, sourceId = sourceId
    )

    private fun insert(vararg rows: BookmarkEntity) = runBlocking { db.bookmarkDao().insertBookmarks(rows.toList()) }
    private fun row(id: String) = runBlocking { db.bookmarkDao().getBookmarkById(id) }

    /** The view model and Room flows run on the main looper and IO executors: pump both until [condition]. */
    private fun await(what: String, condition: () -> Boolean) {
        val deadline = System.currentTimeMillis() + 15_000
        while (true) {
            shadowOf(Looper.getMainLooper()).idle()
            if (condition()) return
            if (System.currentTimeMillis() > deadline) fail("timed out waiting for: $what")
            Thread.sleep(20)
        }
    }

    /** Serves GitHub repo lookups by path (a queue would let an unrelated sync request steal the response). */
    private fun serveGithubRepo(fullName: String) {
        server.dispatcher = object : okhttp3.mockwebserver.Dispatcher() {
            override fun dispatch(request: okhttp3.mockwebserver.RecordedRequest): MockResponse =
                if (request.path == "/repos/$fullName") {
                    MockResponse().setBody(
                        """{"full_name":"$fullName","description":"d","stargazers_count":1,"owner":{"login":"o"}}"""
                    )
                } else MockResponse().setResponseCode(404)
        }
    }

    @Test
    fun `resolving a duplicate source folds its curation into the existing row`() {
        serveGithubRepo("o/r")
        insert(
            entity("keep", 10, sourceType = "GITHUB", sourceId = "o/r", refs = 1),
            entity(
                "dup", 20, text = "look at https://github.com/o/r",
                notes = "read the appendix", favorite = true, later = true,
                tags = listOf("ml"), spaceId = "space_x"
            )
        )
        viewModel.setUserId(uid)
        await("both rows observed") { viewModel.rawBookmarks.value.size == 2 }

        viewModel.resolveSource(viewModel.rawBookmarks.value.first { it.id == "dup" })
        await("duplicate folded away") { row("dup") == null }

        val kept = row("keep")
        assertNotNull(kept)
        kept!!
        assertEquals("read the appendix", kept.notes)
        assertTrue(kept.isFavorite)
        assertTrue(kept.isSavedForLater)
        assertEquals(listOf("ml"), TagCodec.decode(kept.tags))
        assertEquals("space_x", kept.spaceId)
        assertEquals(2, kept.referenceCount)
        assertEquals("o/r", kept.sourceId)

        val deadline = System.currentTimeMillis() + 10_000
        // Wait for the post-merge push specifically: an earlier push of "keep" (before the fold) also
        // matches a bare id check, and reading it raced the merge's own re-push.
        while (System.currentTimeMillis() < deadline &&
            !(mirror.deleted.contains("dup") && synchronized(mirror.pushed) { mirror.pushed.any { it.id == "keep" && it.isFavorite } })
        ) {
            Thread.sleep(20)
        }
        assertTrue("dropped document deleted from the mirror", mirror.deleted.contains("dup"))
        val pushedKeeper = synchronized(mirror.pushed) { mirror.pushed.last { it.id == "keep" } }
        assertEquals("keeper re-pushed with the merged curation", true, pushedKeeper.isFavorite)
    }

    @Test
    fun `a row on another source type with the same id is not a duplicate`() {
        serveGithubRepo("o/r")
        insert(
            entity("model", 10, sourceType = "HUGGING_FACE", sourceId = "o/r", notes = "the model"),
            entity("dup", 20, text = "look at https://github.com/o/r", notes = "the repo")
        )
        viewModel.setUserId(uid)
        await("both rows observed") { viewModel.rawBookmarks.value.size == 2 }

        viewModel.resolveSource(viewModel.rawBookmarks.value.first { it.id == "dup" })
        await("source recorded") { row("dup")?.sourceId == "o/r" }

        assertEquals("GITHUB", row("dup")!!.sourceType)
        assertEquals("the repo", row("dup")!!.notes)
        assertEquals("the model", row("model")!!.notes)
        assertEquals(1, row("model")!!.referenceCount)
    }

    @Test
    fun `an unrelated source row is left alone and the resolved row records its source`() {
        serveGithubRepo("o/new")
        insert(
            entity("other", 10, sourceType = "GITHUB", sourceId = "o/other"),
            entity("dup", 20, text = "look at https://github.com/o/new", notes = "n")
        )
        viewModel.setUserId(uid)
        await("both rows observed") { viewModel.rawBookmarks.value.size == 2 }

        viewModel.resolveSource(viewModel.rawBookmarks.value.first { it.id == "dup" })
        await("source recorded") { row("dup")?.sourceId == "o/new" }

        assertNull(row("other")!!.notes)
        assertEquals("n", row("dup")!!.notes)
    }
}
