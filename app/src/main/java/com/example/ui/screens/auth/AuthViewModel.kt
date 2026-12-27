package com.example.ui.screens.auth

import android.net.Uri
import android.util.Log
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.example.domain.model.AuthState
import com.example.domain.usecase.LoginUseCase
import com.example.domain.repo.AuthRepository
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/**
 * Handles active session states and PKCE code exchange redirects.
 */
class AuthViewModel(
    private val loginUseCase: LoginUseCase,
    private val authRepository: AuthRepository
) : ViewModel() {

    // The in-flight PKCE challenge lives only in the repository's encrypted store: one source of
    // truth that survives config changes and process death. Taking it is serialized so two redirects
    // delivered together cannot both redeem the same single-use challenge.
    private val redirectMutex = Mutex()

    init {
        // Backfill the profile photo for sessions that signed in before it was fetched at login.
        // Best-effort and self-limiting (no-op once cached) — see AuthRepository.refreshProfile.
        viewModelScope.launch { authRepository.refreshProfile() }
    }

    val authState: StateFlow<AuthState> = authRepository.authState()
        .stateIn(
            scope = viewModelScope,
            started = SharingStarted.WhileSubscribed(5000),
            initialValue = AuthState.Loading
        )

    private val _loginError = MutableStateFlow<String?>(null)
    val loginError: StateFlow<String?> = _loginError.asStateFlow()

    private val _loginSuccessMessage = MutableStateFlow<String?>(null)
    val loginSuccessMessage: StateFlow<String?> = _loginSuccessMessage.asStateFlow()

    fun clearLoginError() {
        _loginError.value = null
    }

    fun reportLoginSuccess() {
        _loginSuccessMessage.value = "Logged in successfully to X!"
    }

    fun clearLoginSuccess() {
        _loginSuccessMessage.value = null
    }

    fun reportLoginFailure(message: String) {
        _loginError.value = message
    }

    /**
     * Prepares PKCE parameters and triggers Custom Tabs navigation.
     */
    fun onLoginClick(onLaunchBrowser: (String) -> Unit) {
        viewModelScope.launch {
            _loginError.value = null
            try {
                val challenge = loginUseCase.beginLogin()
                onLaunchBrowser(challenge.authorizationUrl)
            } catch (e: Exception) {
                runCatching { loginUseCase.clearPendingChallenge() }
                Log.e("AuthVM", "Failed to construct PKCE login redirect URL", e)
                _loginError.value = "Could not start sign-in. Check your connection and try again."
            }
        }
    }

    /**
     * Processes custom tabs redirect custom scheme callback URL.
     */
    fun handleRedirect(uri: Uri, onResult: (Result<Unit>) -> Unit) {
        val code = uri.getQueryParameter("code")
        val stateParam = uri.getQueryParameter("state")

        viewModelScope.launch {
            // Only a redirect carrying THIS flow's state may end it: the exported BROWSABLE
            // `curio-oauth://` filter lets any app or web page send one, so a forged redirect (wrong
            // or missing state, with a code or an error) is rejected but must not cancel the user's
            // real sign-in. State is unguessable and the challenge expires. A matching redirect
            // takes the challenge before the exchange, so it cannot be replayed.
            val verifier = redirectMutex.withLock {
                loginUseCase.getPendingChallenge()
                    ?.takeIf { it.state == stateParam }
                    ?.also { loginUseCase.clearPendingChallenge() }
                    ?.codeVerifier
            }

            if (code == null) {
                val error = uri.getQueryParameter("error") ?: "Sign-in was cancelled."
                onResult(Result.failure(Exception(error)))
                return@launch
            }
            if (verifier == null) {
                onResult(Result.failure(Exception("Sign-in session expired. Please try signing in again.")))
                return@launch
            }

            val result = loginUseCase.completeLogin(code, verifier)
            onResult(result)
        }
    }

    fun onLogout() {
        viewModelScope.launch {
            authRepository.logout()
        }
    }
}
