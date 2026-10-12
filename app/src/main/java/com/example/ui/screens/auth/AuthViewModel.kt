package com.example.ui.screens.auth

import android.net.Uri
import android.util.Log
import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.viewModelScope
import com.example.domain.model.AuthChallenge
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
    private val savedStateHandle: SavedStateHandle = SavedStateHandle(),
    private val clock: () -> Long = System::currentTimeMillis
) : ViewModel() {

    companion object {
        const val CHALLENGE_MAX_AGE_MS: Long = 10 * 60 * 1000L // 10 minutes
        private const val KEY_VERIFIER = "pkce_verifier"
        private const val KEY_STATE = "pkce_state"
        private const val KEY_TIMESTAMP = "pkce_timestamp"
    }

    private var activeChallenge: AuthChallenge? = null

    private fun clearChallenge() {
        activeChallenge = null
        savedStateHandle.remove<String>(KEY_VERIFIER)
        savedStateHandle.remove<String>(KEY_STATE)
        savedStateHandle.remove<Long>(KEY_TIMESTAMP)
        savedStateHandle.keys().toList().forEach { savedStateHandle.remove<Any>(it) }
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
                activeChallenge = challenge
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

        val verifier = savedStateHandle.get<String>(KEY_VERIFIER) ?: activeChallenge?.codeVerifier
        val state = savedStateHandle.get<String>(KEY_STATE) ?: activeChallenge?.state
        val timestamp = savedStateHandle.get<Long>(KEY_TIMESTAMP)

        if (code == null) {
            clearChallenge()
            val error = uri.getQueryParameter("error") ?: "Authentication cancelled"
            onResult(Result.failure(Exception(error)))
            return
        }

        val hasPartialSavedState = savedStateHandle.keys().isNotEmpty() &&
            (verifier == null || state == null || timestamp == null)

        if (hasPartialSavedState) {
            clearChallenge()
            onResult(Result.failure(Exception("Partial PKCE state in SavedStateHandle")))
            return
        }

        if (verifier == null || state == null) {
            clearChallenge()
            onResult(Result.failure(Exception("No active PKCE challenge found")))
            return
        }

        if (timestamp != null && clock() - timestamp > CHALLENGE_MAX_AGE_MS) {
            clearChallenge()
            onResult(Result.failure(Exception("PKCE challenge expired")))
            return
        }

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

    /**
     * Simple VM factory mapping dependency containers manually.
     */
    class Factory(
        private val loginUseCase: LoginUseCase,
        private val authRepository: AuthRepository
    ) : ViewModelProvider.Factory {
        @Suppress("UNCHECKED_CAST")
        override fun <T : ViewModel> create(modelClass: Class<T>): T {
            return AuthViewModel(loginUseCase, authRepository) as T
        }
    }
}
