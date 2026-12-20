package com.example.domain.usecase

import com.example.domain.model.AuthChallenge
import com.example.domain.repo.AuthRepository

/**
 * Orchestrates login actions and session handshakes for the presentation layer.
 */
class LoginUseCase(private val authRepository: AuthRepository) {

    /**
     * Prepares authentication challenge properties to kickstart Custom Tabs display.
     */
    suspend fun beginLogin(): AuthChallenge {
        return authRepository.beginLogin()
    }

    /**
     * Reads the persisted pending PKCE challenge if present and unexpired.
     */
    suspend fun getPendingChallenge(): AuthChallenge? {
        return authRepository.getPendingChallenge()
    }

    /**
     * Clears any persisted pending PKCE challenge.
     */
    suspend fun clearPendingChallenge() {
        authRepository.clearPendingChallenge()
    }

    /**
     * Executes official endpoint code resolution handshake.
     */
    suspend fun completeLogin(code: String, codeVerifier: String): Result<Unit> {
        return authRepository.completeLogin(code, codeVerifier)
    }
}
