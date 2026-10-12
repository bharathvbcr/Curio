package com.example

import android.net.Uri
import androidx.lifecycle.SavedStateHandle
import com.example.domain.model.AuthChallenge
import com.example.domain.model.AuthState
import com.example.domain.repo.AuthRepository
import com.example.domain.usecase.LoginUseCase
import com.example.ui.screens.auth.AuthViewModel
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * sec-5: the PKCE challenge of an in-flight login must survive process death while the user is in
 * the browser, yet stay scoped to that one flow (cleared on success/failure/cancel, expiring).
 * A process-death restore is simulated by building a NEW view model from the saved-state contents
 * of the old one's [SavedStateHandle].
 */
@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE)
class AuthPkcePersistenceTest {

    private class FakeAuthRepository : AuthRepository {
        var nextChallenge = AuthChallenge("https://x.test/auth", "verifier-1", "state-1")
        var completeResult: Result<Unit> = Result.success(Unit)
        val redeemed = mutableListOf<Pair<String, String>>()

        override fun authState(): Flow<AuthState> = flowOf(AuthState.SignedOut)
        override suspend fun beginLogin(): AuthChallenge = nextChallenge
        override suspend fun completeLogin(code: String, codeVerifier: String): Result<Unit> {
            redeemed += code to codeVerifier
            return completeResult
        }
        override suspend fun currentUserId(): String? = null
        override suspend fun logout() = Unit
        override suspend fun refreshProfile() = Unit
    }

    private val repo = FakeAuthRepository()
    private var now = 1_000_000L

    @Before
    fun setUp() = Dispatchers.setMain(UnconfinedTestDispatcher())

    @After
    fun tearDown() = Dispatchers.resetMain()

    private fun newVm(handle: SavedStateHandle = SavedStateHandle()) =
        AuthViewModel(LoginUseCase(repo), repo, handle) { now }

    /** What the OS hands the recreated process: the saved-state contents, nothing from memory. */
    private fun restoredHandle(old: SavedStateHandle) =
        SavedStateHandle(old.keys().associateWith { old.get<Any>(it) })

    private fun redirect(code: String?, state: String?, error: String? = null): Uri {
        val b = Uri.Builder().scheme("curio-oauth").authority("callback")
        code?.let { b.appendQueryParameter("code", it) }
        state?.let { b.appendQueryParameter("state", it) }
        error?.let { b.appendQueryParameter("error", it) }
        return b.build()
    }

    private fun AuthViewModel.login() = onLoginClick { }

    private fun AuthViewModel.deliver(uri: Uri): Result<Unit> {
        var result: Result<Unit>? = null
        handleRedirect(uri) { result = it }
        return checkNotNull(result) { "onResult was not invoked" }
    }

    @Test
    fun `redirect after process death redeems the code with the original verifier`() {
        val handle = SavedStateHandle()
        newVm(handle).login()

        val recreated = newVm(restoredHandle(handle))
        val result = recreated.deliver(redirect("code-1", "state-1"))

        assertTrue(result.isSuccess)
        assertEquals(listOf("code-1" to "verifier-1"), repo.redeemed)
    }

    @Test
    fun `state mismatch is rejected after restore and nothing is redeemed`() {
        val handle = SavedStateHandle()
        newVm(handle).login()

        val result = newVm(restoredHandle(handle)).deliver(redirect("code-1", "forged"))

        assertTrue(result.isFailure)
        assertTrue(repo.redeemed.isEmpty())
    }

    @Test
    fun `challenge is cleared after a successful exchange and cannot be replayed`() {
        val handle = SavedStateHandle()
        val vm = newVm(handle)
        vm.login()
        assertTrue(vm.deliver(redirect("code-1", "state-1")).isSuccess)

        assertTrue(handle.keys().isEmpty())
        assertTrue(vm.deliver(redirect("code-2", "state-1")).isFailure)
        assertEquals(1, repo.redeemed.size)
    }

    @Test
    fun `challenge is cleared after a failed exchange`() {
        repo.completeResult = Result.failure(Exception("token endpoint down"))
        val handle = SavedStateHandle()
        val vm = newVm(handle)
        vm.login()

        assertTrue(vm.deliver(redirect("code-1", "state-1")).isFailure)
        assertTrue(handle.keys().isEmpty())
    }

    @Test
    fun `challenge is cleared when the user cancels in the browser`() {
        val handle = SavedStateHandle()
        val vm = newVm(handle)
        vm.login()

        assertTrue(vm.deliver(redirect(null, "state-1", error = "access_denied")).isFailure)
        assertTrue(handle.keys().isEmpty())
        assertTrue(vm.deliver(redirect("code-1", "state-1")).isFailure)
        assertTrue(repo.redeemed.isEmpty())
    }

    @Test
    fun `a second login replaces the first challenge`() {
        val handle = SavedStateHandle()
        val vm = newVm(handle)
        vm.login()
        repo.nextChallenge = AuthChallenge("https://x.test/auth", "verifier-2", "state-2")
        vm.login()

        val recreated = newVm(restoredHandle(handle))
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
        val handle = SavedStateHandle()
        newVm(handle).login()
        now += AuthViewModel.CHALLENGE_MAX_AGE_MS + 1

        val restored = restoredHandle(handle)
        val result = newVm(restored).deliver(redirect("code-1", "state-1"))

        assertTrue(result.isFailure)
        assertTrue(repo.redeemed.isEmpty())
        assertTrue(restored.keys().isEmpty())
    }

    @Test
    fun `a challenge exactly at the max age is still accepted`() {
        val handle = SavedStateHandle()
        newVm(handle).login()
        now += AuthViewModel.CHALLENGE_MAX_AGE_MS

        assertTrue(newVm(restoredHandle(handle)).deliver(redirect("code-1", "state-1")).isSuccess)
    }

    @Test
    fun `clearing the challenge leaves unrelated saved state untouched`() {
        val handle = SavedStateHandle(mapOf("unrelated" to "keep-me"))
        val vm = newVm(handle)
        vm.login()

        assertTrue(vm.deliver(redirect("code-1", "state-1")).isSuccess)

        assertEquals("keep-me", handle.get<String>("unrelated"))
        assertNull(handle.get<String>("pkce_verifier"))
        assertNull(handle.get<String>("pkce_state"))
        assertNull(handle.get<Long>("pkce_timestamp"))
    }

    @Test
    fun `unrelated saved state is not mistaken for a partial challenge`() {
        val handle = SavedStateHandle(mapOf("unrelated" to "keep-me"))

        val failure = newVm(handle).deliver(redirect("code-1", "state-1")).exceptionOrNull()

        assertEquals("No active PKCE challenge found", failure?.message)
        assertEquals("keep-me", handle.get<String>("unrelated"))
    }

    @Test
    fun `a forged redirect is rejected but does not cancel the genuine in-flight login`() {
        val handle = SavedStateHandle()
        newVm(handle).login()
        val recreated = newVm(restoredHandle(handle))

        assertTrue(recreated.deliver(redirect("attacker-code", "forged")).isFailure)
        assertTrue(recreated.deliver(redirect("code-1", "state-1")).isSuccess)
        assertEquals(listOf("code-1" to "verifier-1"), repo.redeemed)
    }

    @Test
    fun `a forged error redirect does not cancel the genuine in-flight login`() {
        val handle = SavedStateHandle()
        val vm = newVm(handle)
        vm.login()

        assertTrue(vm.deliver(redirect(null, "forged", error = "access_denied")).isFailure)
        assertTrue(vm.deliver(redirect(null, null, error = "access_denied")).isFailure)

        assertTrue(vm.deliver(redirect("code-1", "state-1")).isSuccess)
        assertEquals(listOf("code-1" to "verifier-1"), repo.redeemed)
    }

    @Test
    fun `a challenge stamped far in the future is rejected as expired`() {
        val handle = SavedStateHandle()
        newVm(handle).login()
        now -= AuthViewModel.CLOCK_SKEW_TOLERANCE_MS + 1

        val result = newVm(restoredHandle(handle)).deliver(redirect("code-1", "state-1"))

        assertTrue(result.isFailure)
        assertTrue(repo.redeemed.isEmpty())
    }

    @Test
    fun `a small backwards clock step during the browser round trip is tolerated`() {
        val handle = SavedStateHandle()
        newVm(handle).login()
        now -= AuthViewModel.CLOCK_SKEW_TOLERANCE_MS

        assertTrue(newVm(restoredHandle(handle)).deliver(redirect("code-1", "state-1")).isSuccess)
    }

    @Test
    fun `a partially restored challenge fails closed and is cleared`() {
        val handle = SavedStateHandle(mapOf("pkce_verifier" to "v"))

        assertTrue(newVm(handle).deliver(redirect("code-1", "state-1")).isFailure)
        assertNull(handle.get<String>("pkce_verifier"))
        assertTrue(repo.redeemed.isEmpty())
    }
}
