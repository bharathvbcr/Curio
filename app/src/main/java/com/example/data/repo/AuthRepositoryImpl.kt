package com.example.data.repo

import android.util.Base64
import android.util.Log
import com.example.BuildConfig
import com.example.data.remote.SessionStatus
import com.example.data.remote.TokenStore
import com.example.data.remote.XAuthApi
import com.example.domain.model.AuthChallenge
import com.example.domain.model.AuthState
import com.example.domain.repo.AuthRepository
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.firstOrNull
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.UUID

class AuthRepositoryImpl(
    private val api: XAuthApi,
    private val tokenStore: TokenStore,
    private val clock: () -> Long = System::currentTimeMillis,
    private val onLogoutCleanup: (suspend (String) -> Unit)? = null,
) : AuthRepository {

    private val _authState = MutableStateFlow<AuthState>(AuthState.Loading)
    // IO, not Main: the boot block below reads the encrypted token DataStore (disk I/O +
    // Keystore decrypt). On Main that read can stall the UI thread during app launch.
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val bootJob: kotlinx.coroutines.Job

    /** While true, [logout] owns the transition: signed out is announced after its data wipe, not before. */
    @Volatile
    private var loggingOut = false

    companion object {
        private const val TAG = "AuthRepo"
    }

    init {
        // Automatically check token status during boot and map authState
        bootJob = scope.launch {
            try {
                // Tri-state: a transient Keystore failure is not "signed out". The session is still
                // stored and will decrypt again, so the user stays signed in instead of being shown
                // the login screen over credentials nothing has dropped. Only an absent or
                // undecryptable session (already dropped by the probe) signs out.
                val status = tokenStore.sessionStatus()
                val userId = tokenStore.userIdFlow.firstOrNull()
                if (status != SessionStatus.Absent && userId != null) {
                    if (status == SessionStatus.Unavailable) {
                        Log.w(TAG, "Keystore unavailable at boot; keeping the stored session signed in")
                    }
                    _authState.value = AuthState.SignedIn(
                        userId = userId,
                        username = tokenStore.usernameFlow.firstOrNull(),
                        name = tokenStore.nameFlow.firstOrNull()
                    )
                } else {
                    _authState.value = AuthState.SignedOut
                }
            } catch (e: Exception) {
                Log.e(TAG, "Boot token retrieval failed", e)
                _authState.value = AuthState.SignedOut
            }
        }
        // Signed-in follows the stored session: when it disappears (sign-out elsewhere, or the
        // credentials were found undecryptable and dropped) the user is signed out here too,
        // instead of staying "signed in" on tokens that no longer exist. Only a session that was
        // seen and then lost counts, so the initial "nothing stored" emission cannot race a login.
        scope.launch {
            var hadSession = false
            tokenStore.userIdFlow.collect { userId ->
                val hasSession = !userId.isNullOrBlank()
                if (hadSession && !hasSession && !loggingOut && _authState.value is AuthState.SignedIn) {
                    _authState.value = AuthState.SignedOut
                }
                hadSession = hasSession
            }
        }
    }

    override fun authState(): Flow<AuthState> = _authState.asStateFlow()

    override suspend fun beginLogin(): AuthChallenge {
        val verifier = generateCodeVerifier()
        val challenge = generateCodeChallenge(verifier)
        val state = UUID.randomUUID().toString()

        val clientId = tokenStore.resolveXClientId()
        val redirectUri = BuildConfig.X_REDIRECT_URI
        val scope = "tweet.read users.read bookmark.read offline.access"

        val authUrl = "https://twitter.com/i/oauth2/authorize" +
                "?response_type=code" +
                "&client_id=$clientId" +
                "&redirect_uri=$redirectUri" +
                "&scope=${scope.replace(" ", "%20")}" +
                "&state=$state" +
                "&code_challenge=$challenge" +
                "&code_challenge_method=S256"

        tokenStore.savePendingPkce(
            state = state,
            codeVerifier = verifier,
            createdAtMillis = clock()
        )

        return AuthChallenge(
            authorizationUrl = authUrl,
            codeVerifier = verifier,
            state = state
        )
    }

    override suspend fun getPendingChallenge(): AuthChallenge? {
        val pending = tokenStore.getPendingPkce(nowMillis = clock()) ?: return null
        return AuthChallenge(
            authorizationUrl = "",
            codeVerifier = pending.codeVerifier,
            state = pending.state
        )
    }

    override suspend fun clearPendingChallenge() {
        tokenStore.clearPendingPkce()
    }

    override suspend fun completeLogin(code: String, codeVerifier: String): Result<Unit> {
        return try {
            _authState.value = AuthState.SigningIn
            val clientId = tokenStore.resolveXClientId()
            val redirectUri = BuildConfig.X_REDIRECT_URI

            // Exchange token
            val response = api.exchangeToken(
                grantType = "authorization_code",
                clientId = clientId,
                redirectUri = redirectUri,
                code = code,
                codeVerifier = codeVerifier
            )

            // Query profile credentials to obtain numeric user id and X handle
            val userResponse = api.getUserMe("Bearer ${response.accessToken}")
            val userId = userResponse.data.id
            val username = userResponse.data.username
            val name = userResponse.data.name

            tokenStore.saveTokens(
                accessToken = response.accessToken,
                refreshToken = response.refreshToken,
                userId = userId,
                username = username,
                name = name
            )
            tokenStore.saveProfile(username, name, userResponse.data.profileImageUrl)

            _authState.value = AuthState.SignedIn(userId = userId, username = username, name = name)
            Result.success(Unit)
        } catch (e: Exception) {
            // A cancelled login must propagate as cancellation — swallowing it used to
            // report Result.failure AND clobber _authState to SignedOut even when the user
            // had a valid prior session.
            if (e is kotlinx.coroutines.CancellationException) throw e
            Log.e(TAG, "Token exchange failed", e)
            _authState.value = AuthState.SignedOut
            Result.failure(e)
        } finally {
            withContext(NonCancellable) {
                tokenStore.clearPendingPkce()
            }
        }
    }

    override suspend fun currentUserId(): String? {
        return tokenStore.userIdFlow.map { it }.firstOrNull()
    }

    /**
     * Clears the session, wipes the outgoing user's local data, then announces signed out. Runs to
     * completion even if the caller is cancelled (the settings screen closing mid-way): stopping
     * between the two would leave a signed-out device still holding the library.
     */
    override suspend fun logout() = withContext(NonCancellable) {
        bootJob.cancel()
        loggingOut = true
        try {
            val outgoingUserId = tokenStore.userIdFlow.firstOrNull()
            tokenStore.clear()
            if (outgoingUserId != null) {
                try {
                    onLogoutCleanup?.invoke(outgoingUserId)
                } catch (e: Exception) {
                    Log.e(TAG, "Local user data cleanup failed during logout", e)
                }
            }
            _authState.value = AuthState.SignedOut
        } finally {
            loggingOut = false
        }
    }

    override suspend fun refreshProfile() {
        try {
            if (tokenStore.getProfileImageUrl() != null) return
            val token = tokenStore.getAccessToken() ?: return
            val user = api.getUserMe("Bearer $token").data
            tokenStore.saveProfile(user.username, user.name, user.profileImageUrl)
        } catch (e: Exception) {
            if (e is kotlinx.coroutines.CancellationException) throw e
            // Expired access token or offline — the avatar just stays absent until the next try.
            Log.w(TAG, "Profile backfill skipped: ${e.message}")
        }
    }

    // --- HELPER CRYPTO GENERATORS ---

    private fun generateCodeVerifier(): String {
        val secureRandom = SecureRandom()
        val bytes = ByteArray(32)
        secureRandom.nextBytes(bytes)
        return Base64.encodeToString(bytes, Base64.URL_SAFE or Base64.NO_PADDING or Base64.NO_WRAP)
    }

    private fun generateCodeChallenge(verifier: String): String {
        val bytes = verifier.toByteArray(Charsets.US_ASCII)
        val digest = MessageDigest.getInstance("SHA-256")
        val hash = digest.digest(bytes)
        return Base64.encodeToString(hash, Base64.URL_SAFE or Base64.NO_PADDING or Base64.NO_WRAP)
    }
}
