package com.example

import android.content.Context
import android.net.Uri
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.StateRestorationTester
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.longClick
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.unit.Density
import androidx.test.core.app.ApplicationProvider
import com.example.di.AppContainer
import com.example.domain.model.AuthChallenge
import com.example.domain.model.AuthState
import com.example.domain.model.Bookmark
import com.example.domain.repo.AuthRepository
import com.example.domain.usecase.LoginUseCase
import com.example.ui.BookmarkApp
import com.example.ui.BookmarkViewModel
import com.example.ui.CurioNotifier
import com.example.ui.decodeOcrBitmap
import com.example.ui.screens.auth.AuthViewModel
import com.example.ui.screens.auth.LoginScreen
import com.example.ui.theme.GlassTier
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLog
import java.io.IOException

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "w400dp-h800dp")
class LifecycleResilienceUiTest {

    @get:Rule
    val composeRule = createComposeRule()

    private class FakeAuthRepository(initialState: AuthState) : AuthRepository {
        val stateFlow = MutableStateFlow(initialState)
        override fun authState(): Flow<AuthState> = stateFlow
        override suspend fun beginLogin(): AuthChallenge =
            AuthChallenge("https://example.com/auth", "verifier", "state")
        override suspend fun getPendingChallenge(): AuthChallenge? = null
        override suspend fun clearPendingChallenge() {}
        override suspend fun completeLogin(code: String, codeVerifier: String): Result<Unit> =
            Result.success(Unit)
        override suspend fun currentUserId(): String? =
            (stateFlow.value as? AuthState.SignedIn)?.userId
        override suspend fun logout() {
            stateFlow.value = AuthState.SignedOut
        }
        override suspend fun refreshProfile() {}
    }

    private fun buildBookmarkViewModel(context: Context): Pair<AppContainer, BookmarkViewModel> {
        val container = AppContainer(context)
        val vm = BookmarkViewModel(
            repository = container.bookmarkRepository,
            ocrAnalyzer = container.ocrAnalyzer,
            aiAnalyzer = container.aiAnalyzer,
            embeddingService = container.embeddingProvider,
            sourceResolver = container.sourceResolver,
            textGenerator = container.textGenerator,
            grokImageService = container.grokImageService,
            embeddingModelManager = container.embeddingModelManager,
            tokenStore = container.tokenStore,
            chronosFlowBridge = container.chronosFlowBridge,
            curioActivityController = container.curioActivityController,
            reminderScheduler = container.reminderScheduler,
            semanticLayer = container.onDeviceSemanticLayer
        )
        return container to vm
    }

    @Test
    fun `BookmarkApp renders loading placeholder instead of LoginScreen while AuthState is Loading`() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val (_, bookmarkVm) = buildBookmarkViewModel(context)
        val fakeAuthRepo = FakeAuthRepository(AuthState.Loading)
        val authVm = AuthViewModel(LoginUseCase(fakeAuthRepo), fakeAuthRepo)

        composeRule.setContent {
            BookmarkApp(authViewModel = authVm, bookmarkViewModel = bookmarkVm)
        }

        composeRule.onNodeWithTag("auth_loading_placeholder").assertIsDisplayed()
        assertEquals(
            "LoginScreen should not flash while AuthState.Loading",
            0,
            composeRule.onAllNodesWithTag("connect_x_button").fetchSemanticsNodes().size
        )
    }

    @Test
    fun `BookmarkApp preserves active tab across state restoration`() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val (_, bookmarkVm) = buildBookmarkViewModel(context)
        val fakeAuthRepo = FakeAuthRepository(AuthState.SignedIn(userId = "u1", username = "ada", name = "Ada"))
        val authVm = AuthViewModel(LoginUseCase(fakeAuthRepo), fakeAuthRepo)
        val restorationTester = StateRestorationTester(composeRule)

        restorationTester.setContent {
            BookmarkApp(authViewModel = authVm, bookmarkViewModel = bookmarkVm)
        }

        // Navigate to Settings via the feed's Settings gear. (The bottom bar is hidden under
        // Robolectric because `WindowInsets.isImeVisible` stays true until real insets are
        // dispatched, so the drawerless shell is driven through the gear instead.)
        composeRule.onNodeWithTag("feed_settings_button").performClick()
        composeRule.waitForIdle()

        // Simulate configuration change / process recreation.
        restorationTester.emulateSavedInstanceStateRestore()
        composeRule.waitForIdle()

        // The Settings route (with its top-bar Back button) should survive restoration, and the
        // Bookmarks search bar should not be shown.
        assertTrue(
            "Expected Settings top bar to remain visible after restoration",
            composeRule.onAllNodesWithTag("settings_back_button").fetchSemanticsNodes().isNotEmpty()
        )
        assertEquals(
            "Bookmarks search bar should not be displayed when Settings is restored",
            0,
            composeRule.onAllNodesWithTag("search_field_input").fetchSemanticsNodes().size
        )

        // Back returns to the restored previous tab (Bookmarks).
        composeRule.onNodeWithTag("settings_back_button").performClick()
        composeRule.waitForIdle()
        assertEquals(
            "Back from restored Settings should return to the Bookmarks feed",
            1,
            composeRule.onAllNodesWithTag("search_field_input").fetchSemanticsNodes().size
        )
    }

    @Test
    fun `BookmarkApp preserves manual input dialog visibility across state restoration`() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val (_, bookmarkVm) = buildBookmarkViewModel(context)
        val fakeAuthRepo = FakeAuthRepository(AuthState.SignedIn(userId = "u2", username = "ada", name = "Ada"))
        val authVm = AuthViewModel(LoginUseCase(fakeAuthRepo), fakeAuthRepo)
        val restorationTester = StateRestorationTester(composeRule)

        restorationTester.setContent {
            BookmarkApp(authViewModel = authVm, bookmarkViewModel = bookmarkVm)
        }

        composeRule.onNodeWithTag("fab_add_bookmark", useUnmergedTree = true).performClick()
        composeRule.onNodeWithTag("manual_bookmark_input").assertIsDisplayed()

        restorationTester.emulateSavedInstanceStateRestore()
        composeRule.waitForIdle()

        composeRule.onNodeWithTag("manual_bookmark_input").assertIsDisplayed()
    }

    @Test
    fun `BookmarkApp preserves active reader bookmark across state restoration`() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val (container, bookmarkVm) = buildBookmarkViewModel(context)
        val userId = "u3"
        val seeded = Bookmark(
            id = "reader-test-id",
            userId = userId,
            text = "Important research bookmark body text for reader view.",
            title = "Saved Article Title",
            authorName = "Ada Lovelace",
            authorUsername = "ada",
            createdAt = 1_700_000_000_000L
        )
        runBlocking {
            container.bookmarkRepository.restoreBookmarks(listOf(seeded))
        }

        val fakeAuthRepo = FakeAuthRepository(AuthState.SignedIn(userId = userId, username = "ada", name = "Ada"))
        val authVm = AuthViewModel(LoginUseCase(fakeAuthRepo), fakeAuthRepo)
        val restorationTester = StateRestorationTester(composeRule)

        restorationTester.setContent {
            BookmarkApp(authViewModel = authVm, bookmarkViewModel = bookmarkVm)
        }

        // Wait for the seeded bookmark to appear in the feed, open the card options sheet, and tap Reader view.
        composeRule.waitUntil(timeoutMillis = 5_000) {
            composeRule.onAllNodesWithTag("bookmark_card_${seeded.id}").fetchSemanticsNodes().isNotEmpty()
        }
        composeRule.onNodeWithTag("bookmark_card_${seeded.id}").performTouchInput { longClick() }
        composeRule.waitUntil(timeoutMillis = 5_000) {
            composeRule.onAllNodesWithText("Reader view").fetchSemanticsNodes().isNotEmpty()
        }
        composeRule.onNodeWithText("Reader view").performScrollTo().performClick()
        composeRule.waitUntil(timeoutMillis = 5_000) {
            composeRule.onAllNodesWithTag("reader_title").fetchSemanticsNodes().isNotEmpty()
        }
        composeRule.onNodeWithTag("reader_title").assertIsDisplayed()

        // Simulate rotation / recreation and verify ReaderViewScreen is restored.
        restorationTester.emulateSavedInstanceStateRestore()
        composeRule.waitForIdle()
        composeRule.onNodeWithTag("reader_title").assertIsDisplayed()
    }

    @Test
    @Config(sdk = [34], qualifiers = "w800dp-h360dp")
    fun `LoginScreen scrolls to connect_x_button in landscape with error banner`() {
        var clicked = false
        composeRule.setContent {
            LoginScreen(
                state = AuthState.SignedOut,
                tier = GlassTier.Solid,
                errorMessage = "Login connection failed: network timeout while contacting X.",
                onLoginClick = { clicked = true }
            )
        }

        composeRule.onNodeWithTag("connect_x_button").performScrollTo().assertIsDisplayed().performClick()
        assertTrue("Expected connect_x_button to be clickable in landscape", clicked)
    }

    @Test
    fun `LoginScreen scrolls to connect_x_button at 200 percent font scale`() {
        var clicked = false
        composeRule.setContent {
            val baseDensity = LocalDensity.current
            CompositionLocalProvider(
                LocalDensity provides Density(density = baseDensity.density, fontScale = 2.0f)
            ) {
                LoginScreen(
                    state = AuthState.SignedOut,
                    tier = GlassTier.Solid,
                    errorMessage = "Login connection failed: please try again.",
                    onLoginClick = { clicked = true }
                )
            }
        }

        composeRule.onNodeWithTag("connect_x_button").performScrollTo().assertIsDisplayed().performClick()
        assertTrue("Expected connect_x_button to be clickable at 200% font scale", clicked)
    }

    @Test
    fun `decodeOcrBitmap logs warning and notifies user on decode failure`() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        ShadowLog.clear()
        var notifiedMessage: String? = null
        var decodedCalled = false
        val previousHandler = CurioNotifier.showMessage
        CurioNotifier.showMessage = { notifiedMessage = it }

        try {
            decodeOcrBitmap(
                context = context,
                uri = Uri.parse("content://example/corrupt.png"),
                decoder = { _, _ -> throw IOException("Corrupt image stream") },
                onDecoded = { decodedCalled = true }
            )
        } finally {
            CurioNotifier.showMessage = previousHandler
        }

        assertFalse("onDecoded should not be called on decode failure", decodedCalled)
        assertNotNull("Expected user-facing error notification via CurioNotifier", notifiedMessage)
        assertTrue(
            "Expected plain-language image error message, got: $notifiedMessage",
            notifiedMessage!!.contains("image", ignoreCase = true)
        )
        val warningLogs = ShadowLog.getLogsForTag("CurioPostCard")
            .filter { it.type == android.util.Log.WARN }
        assertTrue("Expected Log.w entry for OCR decode failure", warningLogs.isNotEmpty())
    }
}
