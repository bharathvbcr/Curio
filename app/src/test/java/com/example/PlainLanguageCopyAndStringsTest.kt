package com.example

import android.content.Context
import android.net.Uri
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performScrollTo
import androidx.test.core.app.ApplicationProvider
import com.example.data.remote.TokenResponse
import com.example.data.remote.TokenStore
import com.example.data.remote.UserData
import com.example.data.remote.UserResponse
import com.example.data.remote.XAuthApi
import com.example.data.repo.AuthRepositoryImpl
import com.example.domain.model.AuthState
import com.example.domain.model.Bookmark
import com.example.domain.model.RuleField
import com.example.domain.model.RuleMatch
import com.example.domain.model.RuleOp
import com.example.domain.model.Space
import com.example.domain.model.SpaceRule
import com.example.domain.model.SpaceRules
import com.example.domain.usecase.LoginUseCase
import com.example.ui.CurioEmptyState
import com.example.ui.ReaderViewScreen
import com.example.ui.SpaceEditorDialog
import com.example.ui.screens.auth.AuthViewModel
import com.example.ui.screens.auth.LoginScreen
import com.example.ui.theme.GlassTier
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "w400dp-h800dp")
class PlainLanguageCopyAndStringsTest {

    @get:Rule
    val composeRule = createComposeRule()

    @Test
    fun `login screen renders plain language copy and preserves privacy disclosure`() {
        composeRule.setContent {
            LoginScreen(
                state = AuthState.SigningIn,
                tier = GlassTier.Solid,
                onLoginClick = {}
            )
        }

        composeRule.onNodeWithText("Signing in…").assertIsDisplayed()
        composeRule.onNodeWithText("Sync and organize your X bookmarks").assertIsDisplayed()
        composeRule.onNodeWithText("Reading text from screenshots runs on-device", substring = true)
            .assertIsDisplayed()
        composeRule.onNodeWithText("xAI (Grok)", substring = true).assertIsDisplayed()
        composeRule.onNodeWithText("SECURE EXCHANGES", substring = true).assertDoesNotExist()
        composeRule.onNodeWithText("OAuth 2.0", substring = true).assertDoesNotExist()
    }

    @Test
    fun `empty state uses plain language CTA`() {
        composeRule.setContent {
            CurioEmptyState(tier = GlassTier.Solid, onActionClick = {})
        }

        composeRule.onNodeWithText("No bookmarks yet").assertIsDisplayed()
        composeRule.onNodeWithText("Sync X bookmarks").assertIsDisplayed()
        composeRule.onNodeWithText("INITIALIZE RETRIEVAL SYNC", substring = true).assertDoesNotExist()
    }

    @Test
    fun `reader view renders plain summary fallback and ocr header`() {
        val bookmark = Bookmark(
            id = "b1",
            text = "Saved post",
            createdAt = 1_700_000_000_000L,
            userId = "u1",
            title = "Sample",
            summary = null,
            ocrText = "Extracted screenshot text"
        )
        composeRule.setContent {
            ReaderViewScreen(
                bookmark = bookmark,
                tier = GlassTier.Solid,
                darkTheme = true,
                dynamicColor = false,
                onClose = {}
            )
        }

        composeRule.onNodeWithText("Reader").assertIsDisplayed()
        composeRule.onNodeWithText(
            "No summary yet. Use Generate summary from the bookmark menu to create one."
        ).assertIsDisplayed()
        composeRule.onNodeWithText("Text from image").assertIsDisplayed()
        composeRule.onNodeWithText("cognitive outline", substring = true).assertDoesNotExist()
        composeRule.onNodeWithText("RAW TEXT TRANSCRIPTION", substring = true).assertDoesNotExist()
    }

    @Test
    fun `smart space editor shows friendly source selectors instead of raw enum tokens`() {
        val space = Space(
            id = "s1",
            userId = "u1",
            name = "Papers",
            color = 0xFF6750A4L,
            icon = "science",
            createdAt = 1_700_000_000_000L,
            rules = SpaceRules(
                match = RuleMatch.ANY,
                autoFile = true,
                rules = listOf(SpaceRule(RuleField.SOURCE, RuleOp.EQUALS, "HUGGING_FACE"))
            )
        )
        composeRule.setContent {
            SpaceEditorDialog(
                existing = space,
                tier = GlassTier.Solid,
                onDismiss = {},
                onConfirm = { _, _, _, _, _, _ -> }
            )
        }

        composeRule.onNodeWithText("arXiv").performScrollTo().assertIsDisplayed()
        composeRule.onNodeWithText("GitHub").performScrollTo().assertIsDisplayed()
        composeRule.onNodeWithText("Hugging Face").performScrollTo().assertIsDisplayed()
        composeRule.onNodeWithText("X").performScrollTo().assertIsDisplayed()
        composeRule.onNodeWithText("DOI").performScrollTo().assertIsDisplayed()
        composeRule.onNodeWithText("HUGGING_FACE", substring = true).assertDoesNotExist()
    }

    @Test
    fun `export description plural resource lists all six formats`() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val singular = context.resources.getQuantityString(R.plurals.export_bookmarks_description, 1, 1)
        val plural = context.resources.getQuantityString(R.plurals.export_bookmarks_description, 3, 3)

        assertEquals(
            "Export 1 bookmark as JSON, CSV, BibTeX, RIS, CSL-JSON, or Markdown.",
            singular
        )
        assertEquals(
            "Export 3 bookmarks as JSON, CSV, BibTeX, RIS, CSL-JSON, or Markdown.",
            plural
        )
    }

    @Test
    fun `auth redirect state mismatch surfaces plain language error`() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val stubApi = object : XAuthApi {
            override suspend fun exchangeToken(
                grantType: String, clientId: String, redirectUri: String, code: String, codeVerifier: String
            ): TokenResponse = TokenResponse("t", null, null, null)

            override suspend fun refreshToken(grantType: String, clientId: String, refreshToken: String): TokenResponse =
                TokenResponse("t", null, null, null)

            override suspend fun getUserMe(authorization: String, userFields: String): UserResponse =
                UserResponse(UserData("1", "n", "h"))
        }
        // handleRedirect resolves the persisted PKCE challenge asynchronously in viewModelScope,
        // so run Main unconfined and await the callback (same pattern as PkcePersistenceTest).
        Dispatchers.setMain(Dispatchers.Unconfined)
        try {
            val repo = AuthRepositoryImpl(stubApi, TokenStore(context))
            val vm = AuthViewModel(
                loginUseCase = LoginUseCase(repo),
                authRepository = repo
            )

            val callbackDeferred = CompletableDeferred<Result<Unit>>()
            vm.handleRedirect(Uri.parse("curio://callback?code=abc&state=wrong_state")) { result ->
                callbackDeferred.complete(result)
            }
            val callbackResult = runBlocking { withTimeout(5_000) { callbackDeferred.await() } }

            assertTrue("expected failure result", callbackResult.isFailure)
            val message = callbackResult.exceptionOrNull()?.message.orEmpty()
            assertEquals("Sign-in session expired. Please try signing in again.", message)
            assertFalse(message.contains("security transaction", ignoreCase = true))
        } finally {
            Dispatchers.resetMain()
        }
    }
}
