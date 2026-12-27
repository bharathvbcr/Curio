package com.example

import android.content.Context
import android.net.Uri
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.datastore.preferences.core.edit
import androidx.test.core.app.ApplicationProvider
import com.example.data.remote.TokenResponse
import com.example.data.remote.TokenStore
import com.example.data.remote.UserData
import com.example.data.remote.UserResponse
import com.example.data.remote.XAuthApi
import com.example.data.remote.tokenDataStore
import com.example.data.repo.AuthRepositoryImpl
import com.example.di.authViewModelModule
import com.example.domain.repo.AuthRepository
import com.example.domain.usecase.LoginUseCase
import com.example.ui.screens.auth.AuthViewModel
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import kotlinx.coroutines.withTimeout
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
 * sec-5 end to end through the production DI definition: the [AuthViewModel] that
 * [authViewModelModule] builds must reach the challenge the previous process persisted. Process
 * death is simulated by destroying the first activity AND the whole graph (view model, repository,
 * token store), then starting a brand-new activity from the saved instance state over a new graph.
 */
@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE)
class AuthViewModelKoinWiringTest {

    class HostActivity : ComponentActivity() {
        val auth: AuthViewModel by viewModel()
    }

    private class FakeXAuthApi : XAuthApi {
        val redeemed = mutableListOf<String>()

        override suspend fun exchangeToken(
            grantType: String, clientId: String, redirectUri: String, code: String, codeVerifier: String
        ): TokenResponse {
            redeemed += code
            return TokenResponse("access", "refresh", 7200, null)
        }
        override suspend fun refreshToken(grantType: String, clientId: String, refreshToken: String) =
            TokenResponse("access", "refresh", 7200, null)
        override suspend fun getUserMe(authorization: String, userFields: String) =
            UserResponse(UserData(id = "42", name = "Ada", username = "ada"))
    }

    private val api = FakeXAuthApi()

    /** The real auth definition over a real repository; only the X endpoints are faked. */
    private fun startGraph() {
        stopKoin()
        val context = ApplicationProvider.getApplicationContext<Context>()
        startKoin {
            modules(
                module {
                    single<AuthRepository> { AuthRepositoryImpl(api, TokenStore(context)) }
                    single { LoginUseCase(get()) }
                },
                authViewModelModule
            )
        }
    }

    @Before
    fun setUp() {
        Dispatchers.setMain(UnconfinedTestDispatcher())
        runBlocking { ApplicationProvider.getApplicationContext<Context>().tokenDataStore.edit { it.clear() } }
        // CurioApplication already started the production graph under Robolectric; startGraph swaps it.
        startGraph()
    }

    @After
    fun tearDown() {
        stopKoin()
        Dispatchers.resetMain()
    }

    @Test
    fun `koin supplied view model redeems the redirect after the host activity is rebuilt from saved state`() {
        val first = Robolectric.buildActivity(HostActivity::class.java).create().start().resume()
        val launched = CompletableDeferred<String>()
        first.get().auth.onLoginClick { launched.complete(it) }
        val state = Uri.parse(runBlocking { withTimeout(5_000) { launched.await() } }).getQueryParameter("state")
        val saved = Bundle()
        first.saveInstanceState(saved).pause().stop().destroy()
        startGraph()

        val second = Robolectric.buildActivity(HostActivity::class.java).create(saved)
        val result = CompletableDeferred<Result<Unit>>()
        second.get().auth.handleRedirect(
            Uri.parse("curio-oauth://callback?code=code-1&state=$state")
        ) { result.complete(it) }

        assertTrue(runBlocking { withTimeout(5_000) { result.await() } }.isSuccess)
        assertEquals(listOf("code-1"), api.redeemed)
    }
}
