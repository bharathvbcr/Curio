package com.example.ui.screens.auth

import android.net.Uri
import android.util.Log
import androidx.lifecycle.SavedStateHandle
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

/**
 * Handles active session states and PKCE code exchange redirects.
 */
class AuthViewModel(
    private val loginUseCase: LoginUseCase,
    private val authRepository: AuthRepository,
    // No default: a fresh SavedStateHandle() is detached from the saved-state registry, so the PKCE
    // challenge would silently stop surviving process death. Koin injects the real handle.
    private val savedStateHandle: SavedStateHandle,
    private val clock: () -> Long = System::currentTimeMillis
) : ViewModel() {

    companion object {
        const val CHALLENGE_MAX_AGE_MS: Long = 10 * 60 * 1000L // 10 minutes
        /** An NTP step while the user is in the browser must not fail a legitimate sign-in. */
        const val CLOCK_SKEW_TOLERANCE_MS: Long = 2 * 60 * 1000L // 2 minutes
        private const val KEY_VERIFIER = "pkce_verifier"
        private const val KEY_STATE = "pkce_state"
        private const val KEY_TIMESTAMP = "pkce_timestamp"
    }

    // The in-flight PKCE challenge lives only in [savedStateHandle] (verifier, state, issue time):
    // one source of truth that both config changes and process death restore. Only these three keys
    // are ever read or removed — the handle may carry unrelated state.
    private fun clearChallenge() {
        savedStateHandle.remove<String>(KEY_VERIFIER)
        savedStateHandle.remove<String>(KEY_STATE)
        savedStateHandle.remove<Long>(KEY_TIMESTAMP)
    }

    init {
        // Backfill the profile photo for sessions that signed in before it was fetched at login.
        // Best-effort and self-limiting (no-op once cached) — see AuthRepository.refreshProfile.
        viewModelScope.launch { authRepository.refreshProfile() }
    }

    val authState: StateFlow<AuthState> = authRepository.authState()
        .stateIn(
            scope = viewModelScope,
            started = SharingStarted.WhileSubscribed(5000),
            initialValue = AuthState.SignedOut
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
                savedStateHandle[KEY_VERIFIER] = challenge.codeVerifier
                savedStateHandle[KEY_STATE] = challenge.state
                savedStateHandle[KEY_TIMESTAMP] = clock()
                onLaunchBrowser(challenge.authorizationUrl)
            } catch (e: Exception) {
                clearChallenge()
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

        val verifier = savedStateHandle.get<String>(KEY_VERIFIER)
        val state = savedStateHandle.get<String>(KEY_STATE)
        val timestamp = savedStateHandle.get<Long>(KEY_TIMESTAMP)

        if (code == null) {
            // Same rule as a state mismatch below: only a redirect for THIS flow ends it.
            if (state != null && state == stateParam) clearChallenge()
            val error = uri.getQueryParameter("error") ?: "Authentication cancelled"
            onResult(Result.failure(Exception(error)))
            return
        }

        if (verifier == null && state == null && timestamp == null) {
            onResult(Result.failure(Exception("No active PKCE challenge found")))
            return
        }

        if (verifier == null || state == null || timestamp == null) {
            clearChallenge()
            onResult(Result.failure(Exception("Partial PKCE state in SavedStateHandle")))
            return
        }

        // A stamp far in the future means the wall clock jumped back by more than a sync
        // correction (only the OS holds the saved-state bundle, so this is clock sanity, not tamper defence):
        // fail closed rather than let such a challenge outlive its window.
        val age = clock() - timestamp
        if (age < -CLOCK_SKEW_TOLERANCE_MS || age > CHALLENGE_MAX_AGE_MS) {
            clearChallenge()
            onResult(Result.failure(Exception("PKCE challenge expired")))
            return
        }

        // A mismatch rejects this redirect but keeps the genuine in-flight challenge: the
        // exported BROWSABLE `curio-oauth://` filter lets any app or web page send one, so a forged redirect must not be able
        // to cancel the user's real sign-in. State is unguessable and the challenge expires.
        if (state != stateParam) {
            onResult(Result.failure(Exception("State parameters do not match of active security transaction")))
            return
        }

        clearChallenge()

        viewModelScope.launch {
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
