package com.example

import android.content.Context
import android.net.Uri
import androidx.datastore.preferences.core.Preferences
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.stringPreferencesKey
import androidx.test.core.app.ApplicationProvider
import com.example.data.remote.TokenStore
import com.example.data.remote.tokenDataStore
import com.example.domain.model.AuthChallenge
import com.example.domain.model.AuthState
import com.example.domain.repo.AuthRepository
import com.example.domain.usecase.LoginUseCase
import com.example.ui.screens.auth.AuthViewModel
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * sec-5: the PKCE challenge of an in-flight login must survive process death while the user is in
 * the browser, yet stay scoped to that one flow (cleared on success/failure/cancel, expiring).
 * The challenge lives encrypted in [TokenStore]; a process-death restore is simulated by building a
 * NEW view model, token store and repository over the same stored preferences.
 */
@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE)
class AuthPkcePersistenceTest {

    private val context: Context = ApplicationProvider.getApplicationContext()
    private var now = 1_700_000_000_000L

    /** The production challenge storage behind a scripted login and token exchange. */
    private inner class FakeAuthRepository : AuthRepository {
        private val store = TokenStore(context)
        var nextChallenge = AuthChallenge("https://x.test/auth", "verifier-1", "state-1")
        var completeResult: Result<Unit> = Result.success(Unit)
        val redeemed = mutableListOf<Pair<String, String>>()

        override fun authState(): Flow<AuthState> = flowOf(AuthState.SignedOut)
        override suspend fun beginLogin(): AuthChallenge = nextChallenge.also {
            store.savePendingPkce(it.state, it.codeVerifier, now)
        }
        override suspend fun getPendingChallenge(): AuthChallenge? =
            store.getPendingPkce(now)?.let { AuthChallenge("", it.codeVerifier, it.state) }
        override suspend fun clearPendingChallenge() = store.clearPendingPkce()
        override suspend fun completeLogin(code: String, codeVerifier: String): Result<Unit> {
            redeemed += code to codeVerifier
            return completeResult
        }
        override suspend fun currentUserId(): String? = null
        override suspend fun logout() = Unit
        override suspend fun refreshProfile() = Unit
    }

    private val repo = FakeAuthRepository()

    @Before
    fun setUp() {
        Dispatchers.setMain(UnconfinedTestDispatcher())
        runBlocking { context.tokenDataStore.edit { it.clear() } }
    }

    @After
    fun tearDown() = Dispatchers.resetMain()

    /** A view model with nothing in memory; every earlier one's login must come from storage. */
    private fun newVm(): AuthViewModel = AuthViewModel(LoginUseCase(repo), repo)

    private fun storedPkceKeys(): List<String> = runBlocking {
        context.tokenDataStore.data.first().asMap().keys.map(Preferences.Key<*>::name).filter { it.startsWith("pkce_") }
    }

    private fun redirect(code: String?, state: String?, error: String? = null): Uri {
        val b = Uri.Builder().scheme("curio-oauth").authority("callback")
        code?.let { b.appendQueryParameter("code", it) }
        state?.let { b.appendQueryParameter("state", it) }
        error?.let { b.appendQueryParameter("error", it) }
        return b.build()
    }

    private fun AuthViewModel.login() {
        val launched = CompletableDeferred<String>()
        onLoginClick { launched.complete(it) }
        runBlocking { withTimeout(5_000) { launched.await() } }
    }

    private fun AuthViewModel.deliver(uri: Uri): Result<Unit> {
        val result = CompletableDeferred<Result<Unit>>()
        handleRedirect(uri) { result.complete(it) }
        return runBlocking { withTimeout(5_000) { result.await() } }
    }

    @Test
    fun `redirect after process death redeems the code with the original verifier`() {
        newVm().login()

        val recreated = newVm()
        val result = recreated.deliver(redirect("code-1", "state-1"))

        assertTrue(result.isSuccess)
        assertEquals(listOf("code-1" to "verifier-1"), repo.redeemed)
    }

    @Test
    fun `state mismatch is rejected after restore and nothing is redeemed`() {
        newVm().login()

        val result = newVm().deliver(redirect("code-1", "forged"))

        assertTrue(result.isFailure)
        assertTrue(repo.redeemed.isEmpty())
    }

    @Test
    fun `challenge is cleared after a successful exchange and cannot be replayed`() {
        val vm = newVm()
        vm.login()
        assertTrue(vm.deliver(redirect("code-1", "state-1")).isSuccess)

        assertEquals(emptyList<String>(), storedPkceKeys())
        assertTrue(vm.deliver(redirect("code-2", "state-1")).isFailure)
        assertEquals(1, repo.redeemed.size)
    }

    @Test
    fun `challenge is cleared after a failed exchange`() {
        repo.completeResult = Result.failure(Exception("token endpoint down"))
        val vm = newVm()
        vm.login()

        assertTrue(vm.deliver(redirect("code-1", "state-1")).isFailure)
        assertEquals(emptyList<String>(), storedPkceKeys())
    }

    @Test
    fun `challenge is cleared when the user cancels in the browser`() {
        val vm = newVm()
        vm.login()

        assertTrue(vm.deliver(redirect(null, "state-1", error = "access_denied")).isFailure)
        assertEquals(emptyList<String>(), storedPkceKeys())
        assertTrue(vm.deliver(redirect("code-1", "state-1")).isFailure)
        assertTrue(repo.redeemed.isEmpty())
    }

    @Test
    fun `a second login replaces the first challenge`() {
        val vm = newVm()
        vm.login()
        repo.nextChallenge = AuthChallenge("https://x.test/auth", "verifier-2", "state-2")
        vm.login()

        val recreated = newVm()
        assertTrue(recreated.deliver(redirect("code-1", "state-1")).isFailure)
        assertTrue(recreated.deliver(redirect("code-2", "state-2")).isSuccess)
        assertEquals(listOf("code-2" to "verifier-2"), repo.redeemed)
    }

    @Test
    fun `redirect with no stored challenge fails closed`() {
        val result = newVm().deliver(redirect("code-1", "state-1"))

        assertTrue(result.isFailure)
        assertTrue(repo.redeemed.isEmpty())
    }

    @Test
    fun `a restored challenge older than the max age is rejected and cleared`() {
        newVm().login()
        now += TokenStore.PKCE_TTL_MS + 1

        val result = newVm().deliver(redirect("code-1", "state-1"))

        assertTrue(result.isFailure)
        assertTrue(repo.redeemed.isEmpty())
        assertEquals(emptyList<String>(), storedPkceKeys())
    }

    @Test
    fun `a challenge exactly at the max age is still accepted`() {
        newVm().login()
        now += TokenStore.PKCE_TTL_MS

        assertTrue(newVm().deliver(redirect("code-1", "state-1")).isSuccess)
    }

    @Test
    fun `clearing the challenge leaves unrelated stored settings untouched`() {
        runBlocking { TokenStore(context).saveXClientId("keep-me") }
        val vm = newVm()
        vm.login()

        assertTrue(vm.deliver(redirect("code-1", "state-1")).isSuccess)

        assertEquals("keep-me", runBlocking { TokenStore(context).getXClientId() })
        assertEquals(emptyList<String>(), storedPkceKeys())
    }

    @Test
    fun `unrelated stored settings are not mistaken for a partial challenge`() {
        runBlocking { TokenStore(context).saveXClientId("keep-me") }

        val failure = newVm().deliver(redirect("code-1", "state-1")).exceptionOrNull()

        assertEquals("Sign-in session expired. Please try signing in again.", failure?.message)
        assertEquals("keep-me", runBlocking { TokenStore(context).getXClientId() })
    }

    @Test
    fun `two copies of one redirect redeem the challenge once`() {
        val vm = newVm()
        vm.login()
        val results = List(2) { CompletableDeferred<Result<Unit>>() }

        results.forEach { r -> vm.handleRedirect(redirect("code-1", "state-1")) { r.complete(it) } }

        val outcomes = runBlocking { withTimeout(5_000) { results.map { it.await().isSuccess } } }
        assertEquals(listOf(false, true), outcomes.sorted())
        assertEquals(listOf("code-1" to "verifier-1"), repo.redeemed)
    }

    @Test
    fun `a forged redirect is rejected but does not cancel the genuine in-flight login`() {
        newVm().login()
        val recreated = newVm()

        assertTrue(recreated.deliver(redirect("attacker-code", "forged")).isFailure)
        assertTrue(recreated.deliver(redirect("code-1", "state-1")).isSuccess)
        assertEquals(listOf("code-1" to "verifier-1"), repo.redeemed)
    }

    @Test
    fun `a forged error redirect does not cancel the genuine in-flight login`() {
        val vm = newVm()
        vm.login()

        assertTrue(vm.deliver(redirect(null, "forged", error = "access_denied")).isFailure)
        assertTrue(vm.deliver(redirect(null, null, error = "access_denied")).isFailure)

        assertTrue(vm.deliver(redirect("code-1", "state-1")).isSuccess)
        assertEquals(listOf("code-1" to "verifier-1"), repo.redeemed)
    }

    @Test
    fun `a challenge stamped far in the future is rejected as expired`() {
        newVm().login()
        now -= TokenStore.PKCE_CLOCK_SKEW_TOLERANCE_MS + 1

        val result = newVm().deliver(redirect("code-1", "state-1"))

        assertTrue(result.isFailure)
        assertTrue(repo.redeemed.isEmpty())
    }

    @Test
    fun `a small backwards clock step during the browser round trip is tolerated`() {
        newVm().login()
        now -= TokenStore.PKCE_CLOCK_SKEW_TOLERANCE_MS

        assertTrue(newVm().deliver(redirect("code-1", "state-1")).isSuccess)
    }

    @Test
    fun `a partially restored challenge fails closed and is cleared`() {
        runBlocking { context.tokenDataStore.edit { it[stringPreferencesKey("pkce_code_verifier_surface")] = "v" } }
        assertNotNull(storedPkceKeys().singleOrNull())

        assertTrue(newVm().deliver(redirect("code-1", "state-1")).isFailure)
        assertEquals(emptyList<String>(), storedPkceKeys())
        assertTrue(repo.redeemed.isEmpty())
    }
}
