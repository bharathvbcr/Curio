package com.example

import android.content.Context
import android.net.Uri
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.stringPreferencesKey
import androidx.test.core.app.ApplicationProvider
import com.example.data.remote.TokenResponse
import com.example.data.remote.TokenStore
import com.example.data.remote.UserData
import com.example.data.remote.UserResponse
import com.example.data.remote.XAuthApi
import com.example.data.remote.tokenDataStore
import com.example.data.repo.AuthRepositoryImpl
import com.example.domain.model.AuthState
import com.example.domain.usecase.LoginUseCase
import com.example.ui.screens.auth.AuthViewModel
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE)
class PkcePersistenceTest {

    private lateinit var context: Context
    private lateinit var tokenStore: TokenStore

    private class FakeXAuthApi : XAuthApi {
        var lastExchangedCode: String? = null
        var lastExchangedVerifier: String? = null

        override suspend fun exchangeToken(
            grantType: String,
            clientId: String,
            redirectUri: String,
            code: String,
            codeVerifier: String
        ): TokenResponse {
            lastExchangedCode = code
            lastExchangedVerifier = codeVerifier
            return TokenResponse(
                accessToken = "access-123",
                refreshToken = "refresh-456",
                expiresIn = 7200,
                scope = "tweet.read users.read bookmark.read offline.access"
            )
        }

        override suspend fun refreshToken(
            grantType: String,
            clientId: String,
            refreshToken: String
        ): TokenResponse = TokenResponse("access-new", "refresh-new", 7200, null)

        override suspend fun getUserMe(authorization: String, userFields: String): UserResponse =
            UserResponse(UserData(id = "42", name = "Ada Lovelace", username = "ada"))
    }

    @Before
    fun setUp() {
        Dispatchers.setMain(Dispatchers.Unconfined)
        context = ApplicationProvider.getApplicationContext()
        runBlocking { context.tokenDataStore.edit { it.clear() } }
        tokenStore = TokenStore(context)
    }

    @After
    fun tearDown() {
        Dispatchers.resetMain()
    }

    @Test
    fun `TokenStore encrypts PKCE verifier and expires after 10 minutes`() = runBlocking {
        val t0 = 1_700_000_000_000L
        tokenStore.savePendingPkce(
            state = "state-abc",
            codeVerifier = "plain-verifier-secret",
            createdAtMillis = t0
        )

        // Raw DataStore entry must not contain the plaintext verifier.
        val rawStored = context.tokenDataStore.data.first()[stringPreferencesKey("pkce_code_verifier_surface")]
        assertNotNull(rawStored)
        assertNotEquals("plain-verifier-secret", rawStored)

        // Within 10-minute window: readable and decrypted.
        val valid = tokenStore.getPendingPkce(nowMillis = t0 + TokenStore.PKCE_TTL_MS - 1_000L)
        assertNotNull(valid)
        assertEquals("state-abc", valid?.state)
        assertEquals("plain-verifier-secret", valid?.codeVerifier)

        // Past 10-minute window: returns null and clears persisted challenge.
        val expired = tokenStore.getPendingPkce(nowMillis = t0 + TokenStore.PKCE_TTL_MS + 1_000L)
        assertNull(expired)
        assertNull(tokenStore.getPendingPkce(nowMillis = t0))
    }

    @Test
    fun `TokenStore clear removes pending PKCE challenge`() = runBlocking {
        val t0 = 1_700_000_000_000L
        tokenStore.savePendingPkce(state = "state-1", codeVerifier = "verifier-1", createdAtMillis = t0)
        tokenStore.clear()
        assertNull(tokenStore.getPendingPkce(nowMillis = t0))
    }

    @Test
    fun `AuthRepositoryImpl and AuthViewModel start in AuthState Loading`() = runBlocking {
        val api = FakeXAuthApi()
        val repo = AuthRepositoryImpl(api, tokenStore)
        val vm = AuthViewModel(LoginUseCase(repo), repo)

        assertEquals(AuthState.Loading, vm.authState.value)
    }

    @Test
    fun `handleRedirect succeeds in a fresh AuthViewModel after simulated process death`() = runBlocking {
        var now = 1_700_000_000_000L
        val api1 = FakeXAuthApi()
        val repo1 = AuthRepositoryImpl(api1, tokenStore, clock = { now })
        val vm1 = AuthViewModel(LoginUseCase(repo1), repo1)

        val launchedUrlDeferred = CompletableDeferred<String>()
        vm1.onLoginClick { url -> launchedUrlDeferred.complete(url) }
        val launchedUrl = withTimeout(5_000) { launchedUrlDeferred.await() }

        val state = Uri.parse(launchedUrl).getQueryParameter("state")
        assertNotNull("Expected state param in OAuth URL", state)

        // Simulate process death: brand-new AuthRepositoryImpl and AuthViewModel over same TokenStore.
        now += 30_000L
        val api2 = FakeXAuthApi()
        val repo2 = AuthRepositoryImpl(api2, tokenStore, clock = { now })
        val vm2 = AuthViewModel(LoginUseCase(repo2), repo2)

        val callbackDeferred = CompletableDeferred<Result<Unit>>()
        val redirectUri = Uri.parse("curio-oauth://callback?code=auth-code-99&state=$state")
        vm2.handleRedirect(redirectUri) { result -> callbackDeferred.complete(result) }
        val callbackResult = withTimeout(5_000) { callbackDeferred.await() }

        assertTrue("Expected redirect to succeed after process death, got $callbackResult", callbackResult.isSuccess)
        assertEquals("auth-code-99", api2.lastExchangedCode)
        assertNotNull(api2.lastExchangedVerifier)

        // Pending PKCE challenge must be cleared after completion.
        assertNull(tokenStore.getPendingPkce(nowMillis = now))
        assertTrue(repo2.authState().first() is AuthState.SignedIn)
    }

    @Test
    fun `handleRedirect rejects expired PKCE challenge and clears storage`() = runBlocking {
        var now = 1_700_000_000_000L
        val api = FakeXAuthApi()
        val repo = AuthRepositoryImpl(api, tokenStore, clock = { now })
        val vm = AuthViewModel(LoginUseCase(repo), repo)

        val launchedUrlDeferred = CompletableDeferred<String>()
        vm.onLoginClick { url -> launchedUrlDeferred.complete(url) }
        val launchedUrl = withTimeout(5_000) { launchedUrlDeferred.await() }
        val state = Uri.parse(launchedUrl).getQueryParameter("state")

        // Advance clock past the 10-minute TTL.
        now += TokenStore.PKCE_TTL_MS + 5_000L

        val callbackDeferred = CompletableDeferred<Result<Unit>>()
        vm.handleRedirect(Uri.parse("curio-oauth://callback?code=late-code&state=$state")) {
            callbackDeferred.complete(it)
        }
        val callbackResult = withTimeout(5_000) { callbackDeferred.await() }

        assertTrue("Expected expired challenge to fail", callbackResult.isFailure)
        assertNull(tokenStore.getPendingPkce(nowMillis = 1_700_000_000_000L))
    }

    @Test
    fun `handleRedirect keeps pending PKCE on a forged redirect and clears it on cancellation`() = runBlocking {
        val now = 1_700_000_000_000L
        val api = FakeXAuthApi()
        val repo = AuthRepositoryImpl(api, tokenStore, clock = { now })
        val vm = AuthViewModel(LoginUseCase(repo), repo)

        // 1. A redirect with the wrong state is rejected but cannot cancel the real sign-in.
        val launch1 = CompletableDeferred<String>()
        vm.onLoginClick { launch1.complete(it) }
        withTimeout(5_000) { launch1.await() }
        assertNotNull(tokenStore.getPendingPkce(nowMillis = now))

        val mismatchDeferred = CompletableDeferred<Result<Unit>>()
        vm.handleRedirect(Uri.parse("curio-oauth://callback?code=c1&state=wrong-state")) {
            mismatchDeferred.complete(it)
        }
        assertTrue(withTimeout(5_000) { mismatchDeferred.await() }.isFailure)
        assertNotNull(tokenStore.getPendingPkce(nowMillis = now))

        // 2. User cancellation (no code, this flow's state) clears pending PKCE.
        val launch2 = CompletableDeferred<String>()
        vm.onLoginClick { launch2.complete(it) }
        val state2 = Uri.parse(withTimeout(5_000) { launch2.await() }).getQueryParameter("state")
        assertNotNull(tokenStore.getPendingPkce(nowMillis = now))

        val cancelDeferred = CompletableDeferred<Result<Unit>>()
        vm.handleRedirect(Uri.parse("curio-oauth://callback?error=access_denied&state=$state2")) {
            cancelDeferred.complete(it)
        }
        assertTrue(withTimeout(5_000) { cancelDeferred.await() }.isFailure)
        assertNull(tokenStore.getPendingPkce(nowMillis = now))
    }

    @Test
    fun `logout clears pending PKCE challenge`() = runBlocking {
        val now = 1_700_000_000_000L
        val api = FakeXAuthApi()
        val repo = AuthRepositoryImpl(api, tokenStore, clock = { now })

        repo.beginLogin()
        assertNotNull(tokenStore.getPendingPkce(nowMillis = now))

        repo.logout()
        assertNull(tokenStore.getPendingPkce(nowMillis = now))
    }
}
