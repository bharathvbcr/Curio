package com.example

import android.os.Looper
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.example.data.GrokImageService
import com.example.data.XAiAnalyzer
import com.example.data.ai.CloudTextGenerator
import com.example.data.ai.GenAiAvailability
import com.example.data.ai.LocalKeywordTextGenerator
import com.example.data.ai.NanoTextGenerator
import com.example.data.ai.TextGeneratorSelector
import com.example.data.embedding.EmbeddingModelManager
import com.example.data.embedding.EmbeddingService
import com.example.data.local.AppDatabase
import com.example.data.ocr.OcrAnalyzer
import com.example.data.remote.ArxivClient
import com.example.data.remote.CrossrefClient
import com.example.data.remote.TokenStore
import com.example.data.semantic.OnDeviceSemanticLayer
import com.example.data.source.SourceResolver
import com.example.domain.model.Bookmark
import com.example.domain.repo.BookmarkRepository
import com.example.interop.ChronosFlowBridge
import com.example.notifications.CurioActivityController
import com.example.notifications.CurioNotifier
import com.example.notifications.ReminderScheduler
import com.example.ui.BookmarkViewModel
import com.example.ui.SyncUiState
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.test.runTest
import okhttp3.OkHttpClient
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class SettingsMaintenanceTest {

    private class RecordingMaintenanceRepository(
        private val delegate: FakeBookmarkRepository = FakeBookmarkRepository()
    ) : BookmarkRepository by delegate {
        var dedupGate: CompletableDeferred<Unit>? = null
        var dedupCalls = 0
        var clearEmbeddingsCalls = 0
        var getAllUnembeddedCalls = 0

        override suspend fun deduplicateBySource(userId: String): Int {
            dedupCalls++
            dedupGate?.await()
            return 2
        }

        override suspend fun clearAllEmbeddings() {
            clearEmbeddingsCalls++
        }

        override suspend fun getAllUnembedded(userId: String): List<Bookmark> {
            getAllUnembeddedCalls++
            return emptyList()
        }
    }

    private fun buildViewModel(repository: BookmarkRepository): BookmarkViewModel {
        val context = ApplicationProvider.getApplicationContext<android.content.Context>()
        val fakeXAiApi = FakeXAiApi()
        val aiAnalyzer = XAiAnalyzer(fakeXAiApi)
        val ocrAnalyzer = OcrAnalyzer()
        val embeddingService = EmbeddingService(fakeXAiApi)
        val sourceResolver = SourceResolver(
            ArxivClient(OkHttpClient()),
            FakeGithubApi(),
            FakeHuggingFaceApi(),
            CrossrefClient(OkHttpClient())
        )
        val availability = GenAiAvailability(context)
        val localGen = LocalKeywordTextGenerator(aiAnalyzer)
        val textGenerator = TextGeneratorSelector(
            NanoTextGenerator(availability, localGen),
            CloudTextGenerator(aiAnalyzer),
            localGen,
            availability
        )
        val grokImageService = GrokImageService(fakeXAiApi)
        val tokenStore = TokenStore(context)
        val embeddingModelManager = EmbeddingModelManager(context, tokenStore)
        val chronosFlowBridge = ChronosFlowBridge(context)
        val curioActivityController = CurioActivityController(
            CoroutineScope(SupervisorJob()),
            CurioNotifier(context)
        )
        val reminderScheduler = ReminderScheduler(context)
        val semanticDb = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java)
            .allowMainThreadQueries()
            .build()
        val semanticLayer = OnDeviceSemanticLayer(context, semanticDb.semanticCacheDao())

        return BookmarkViewModel(
            repository,
            ocrAnalyzer,
            aiAnalyzer,
            embeddingService,
            sourceResolver,
            textGenerator,
            grokImageService,
            embeddingModelManager,
            tokenStore,
            chronosFlowBridge,
            curioActivityController,
            reminderScheduler,
            semanticLayer
        )
    }

    @Test
    fun `single-flight guard blocks overlapping maintenance jobs and resets busy flag`() = runTest {
        val gate = CompletableDeferred<Unit>()
        val repo = RecordingMaintenanceRepository().apply { dedupGate = gate }
        val viewModel = buildViewModel(repo)
        viewModel.setUserId("test_user")
        shadowOf(Looper.getMainLooper()).idle()

        assertFalse(viewModel.isMaintenanceRunning.value)

        // Start deduplication; it suspends on `gate`.
        viewModel.deduplicateBySource()
        shadowOf(Looper.getMainLooper()).idle()

        assertTrue("Expected maintenance job to be marked running", viewModel.isMaintenanceRunning.value)
        assertEquals(SyncUiState.Loading("Deduplicating sources…"), viewModel.syncState.value)

        // Attempt concurrent maintenance jobs while dedup is active — all must be ignored.
        viewModel.embedAllBookmarks()
        viewModel.resolveNewSources()
        viewModel.clearEmbeddingsForReindex()
        viewModel.deduplicateBySource()
        shadowOf(Looper.getMainLooper()).idle()

        assertEquals(1, repo.dedupCalls)
        assertEquals(0, repo.getAllUnembeddedCalls)
        assertEquals(0, repo.clearEmbeddingsCalls)
        assertEquals(SyncUiState.Loading("Deduplicating sources…"), viewModel.syncState.value)

        // Release dedup; busy flag must reset and status banner must update cleanly.
        gate.complete(Unit)
        shadowOf(Looper.getMainLooper()).idle()

        assertFalse(viewModel.isMaintenanceRunning.value)
        assertEquals(SyncUiState.Success("Merged 2 duplicates"), viewModel.syncState.value)
    }

    @Test
    fun `clearEmbeddingsForReindex clears vectors and reports success`() = runTest {
        val repo = RecordingMaintenanceRepository()
        val viewModel = buildViewModel(repo)
        viewModel.setUserId("test_user")
        shadowOf(Looper.getMainLooper()).idle()

        viewModel.clearEmbeddingsForReindex()
        shadowOf(Looper.getMainLooper()).idle()

        assertEquals(1, repo.clearEmbeddingsCalls)
        assertFalse(viewModel.isMaintenanceRunning.value)
        assertEquals(
            SyncUiState.Success("Embeddings cleared — tap Embed All to rebuild"),
            viewModel.syncState.value
        )
    }
}
