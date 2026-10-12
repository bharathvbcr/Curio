package com.example

import android.net.Uri
import android.os.Bundle
import androidx.activity.ComponentActivity
import com.example.di.authViewModelModule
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
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.koin.androidx.viewmodel.ext.android.viewModel
import org.koin.core.context.startKoin
import org.koin.core.context.stopKoin
import org.koin.dsl.module
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * sec-5 end to end through the production DI definition: [authViewModelModule] must hand
 * [AuthViewModel] the activity's registry-backed `SavedStateHandle`, otherwise the persisted PKCE
 * challenge never reaches the system's saved state and process death still loses it. Process death
 * is simulated by saving the first activity's instance state and starting a brand-new activity
 * (new ViewModelStore, nothing in memory) from that bundle.
 */
@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE)
class AuthViewModelKoinWiringTest {

    class HostActivity : ComponentActivity() {
        val auth: AuthViewModel by viewModel()
    }

    private class FakeAuthRepository : AuthRepository {
        val redeemed = mutableListOf<Pair<String, String>>()

        override fun authState(): Flow<AuthState> = flowOf(AuthState.SignedOut)
        override suspend fun beginLogin() = AuthChallenge("https://x.test/auth", "verifier-1", "state-1")
        override suspend fun completeLogin(code: String, codeVerifier: String): Result<Unit> {
            redeemed += code to codeVerifier
            return Result.success(Unit)
        }
        override suspend fun currentUserId(): String? = null
        override suspend fun logout() = Unit
        override suspend fun refreshProfile() = Unit
    }

    private val repo = FakeAuthRepository()

    @Before
    fun setUp() {
        Dispatchers.setMain(UnconfinedTestDispatcher())
        // CurioApplication already started the production graph under Robolectric; swap in a graph
        // that keeps the real auth definition but fakes the repository behind it.
        stopKoin()
        startKoin {
            modules(
                module {
                    single<AuthRepository> { repo }
                    single { LoginUseCase(repo) }
                },
                authViewModelModule
            )
        }
    }

    @After
    fun tearDown() {
        stopKoin()
        Dispatchers.resetMain()
    }

    @Test
    fun `koin supplied view model redeems the redirect after the host activity is rebuilt from saved state`() {
        val first = Robolectric.buildActivity(HostActivity::class.java).create().start().resume()
        first.get().auth.onLoginClick { }
        val saved = Bundle()
        first.saveInstanceState(saved).pause().stop().destroy()

        val second = Robolectric.buildActivity(HostActivity::class.java).create(saved)
        var result: Result<Unit>? = null
        second.get().auth.handleRedirect(
            Uri.parse("curio-oauth://callback?code=code-1&state=state-1")
        ) { result = it }

        assertTrue(result?.isSuccess == true)
        assertEquals(listOf("code-1" to "verifier-1"), repo.redeemed)
    }
}
