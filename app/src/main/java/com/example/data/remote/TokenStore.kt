package com.example.data.remote

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.util.Base64
import android.util.Log
import androidx.datastore.core.DataStore
import androidx.datastore.preferences.core.MutablePreferences
import androidx.datastore.preferences.core.Preferences
import androidx.datastore.preferences.core.booleanPreferencesKey
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.longPreferencesKey
import androidx.datastore.preferences.core.stringPreferencesKey
import androidx.datastore.preferences.preferencesDataStore
import com.example.BuildConfig
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import java.security.InvalidAlgorithmParameterException
import java.security.KeyStore
import java.security.UnrecoverableKeyException
import javax.crypto.BadPaddingException
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

// Preferences extension delegate
val Context.tokenDataStore: DataStore<Preferences> by preferencesDataStore(name = "curio_tokens")

/** Where [TokenStore] gets its AES key. The Android Keystore in production; a seam for tests. */
internal interface KeySource {
    /**
     * The AES-GCM key, created if absent (a missing key is not an error: a fresh one is generated,
     * and blobs written under the old one then fail authentication). Throws
     * [android.security.keystore.KeyPermanentlyInvalidatedException] when the stored key can never
     * be used again; any other exception, including [java.security.UnrecoverableKeyException], is a
     * transient Keystore failure. The platform raises UnrecoverableKeyException("Failed to obtain
     * information about key") for EVERY key-lookup error except "permanently invalidated" and
     * "not found" (AndroidKeyStoreProvider.loadAndroidKeyStoreKeyFromKeystore), so it says nothing
     * about the key being gone.
     */
    fun secretKey(): SecretKey

    /** Forgets a key that was lost for good, so the next [secretKey] generates a fresh one. */
    fun discard()
}

/** What the stored X session is, as far as the Keystore lets [TokenStore] tell. */
enum class SessionStatus {
    /** An access token is stored and decrypts. */
    Usable,

    /** No session is stored, or the stored one could never be decrypted and was just dropped. */
    Absent,

    /** A session is stored but the Keystore failed transiently, so nothing is known; nothing was dropped. */
    Unavailable
}

/** Result of [TokenStore.rotateTokensDetailed]. */
enum class RotateOutcome {
    Rotated,

    /** Signed out, a different account, or a different refresh token is stored: the pair is discarded. */
    SessionChanged,

    /** The stored refresh token could not be compared because the Keystore failed transiently. */
    KeystoreUnavailable
}

/**
 * Persists and retrieves OAuth credentials using Keystore-backed AES-GCM encryption
 * over Jetpack Preferences DataStore.
 *
 * Unreadable credentials mean signed out. A stored session token that can never be decrypted again
 * (tampered or truncated envelope, authentication-tag mismatch, or a Keystore key that was
 * permanently invalidated) drops the whole session, and only the last of those also deletes the
 * Keystore key; any other Keystore failure (including the catch-all IllegalBlockSizeException and
 * UnrecoverableKeyException) is transient: the read returns null and the stored credentials and
 * the key are left untouched.
 */
class TokenStore internal constructor(
    private val context: Context,
    private val keySource: KeySource
) {

    constructor(context: Context) : this(context, AndroidKeySource)

    companion object {
        private const val TAG = "TokenStore"
        private const val TRANSFORMATION = "AES/GCM/NoPadding"

        private val KEY_ACCESS_TOKEN_SURFACE = stringPreferencesKey("access_token_surface")
        private val KEY_REFRESH_TOKEN_SURFACE = stringPreferencesKey("refresh_token_surface")
        private val KEY_USER_ID = stringPreferencesKey("user_id")
        private val KEY_USERNAME = stringPreferencesKey("user_username")
        private val KEY_NAME = stringPreferencesKey("user_name")
        private val KEY_PROFILE_IMAGE_URL = stringPreferencesKey("user_profile_image_url")
        private val KEY_HF_TOKEN = stringPreferencesKey("hf_token_surface")
        private val KEY_XAI_KEY = stringPreferencesKey("xai_key_surface")
        private val KEY_X_CLIENT_ID = stringPreferencesKey("x_oauth_client_id")
        private val KEY_ALLOW_AGENT_WRITES = booleanPreferencesKey("allow_agent_writes")
        private val KEY_USE_DYNAMIC_COLOR = booleanPreferencesKey("use_dynamic_color")
        private val KEY_THEME_SETTING = stringPreferencesKey("theme_setting")
        private val KEY_GLASS_TIER_OVERRIDE = stringPreferencesKey("glass_tier_override")
        private val KEY_PKCE_STATE = stringPreferencesKey("pkce_state")
        private val KEY_PKCE_CODE_VERIFIER = stringPreferencesKey("pkce_code_verifier_surface")
        private val KEY_PKCE_CREATED_AT = longPreferencesKey("pkce_created_at")

        /** Pending OAuth PKCE challenges expire after 10 minutes. */
        const val PKCE_TTL_MS: Long = 10L * 60L * 1000L

        /** An NTP step while the user is in the browser must not fail a legitimate sign-in. */
        const val PKCE_CLOCK_SKEW_TOLERANCE_MS: Long = 2L * 60L * 1000L

        /** Upper bound on a legitimate envelope IV length (AES-GCM uses 12; allow headroom). */
        private const val MAX_IV_BYTES = 64

        /** AES-GCM appends a 128-bit tag, so a shorter ciphertext cannot be a valid envelope. */
        private const val GCM_TAG_BYTES = 16

        private const val MAX_CAUSE_DEPTH = 8
    }

    init {
        // Warm the key up front, but a Keystore hiccup must never fail construction (it is built
        // on the DI path at app start): the first read or write reports it instead.
        try {
            keySource.secretKey()
        } catch (e: Exception) {
            Log.w(TAG, "Keystore key not ready at startup: ${e.message}")
        }
    }

    /**
     * Observable mapping of current logged in X userId
     */
    val userIdFlow: Flow<String?> = context.tokenDataStore.data.map { preferences ->
        preferences[KEY_USER_ID]
    }

    /**
     * Observable X handle (without the leading @) of the current logged in account.
     */
    val usernameFlow: Flow<String?> = context.tokenDataStore.data.map { preferences ->
        preferences[KEY_USERNAME]
    }

    /**
     * Observable X display name of the current logged in account.
     */
    val nameFlow: Flow<String?> = context.tokenDataStore.data.map { preferences ->
        preferences[KEY_NAME]
    }

    /**
     * Observable X profile photo URL of the current logged in account (the "_normal" 48×48
     * variant as returned by the API), or null if not fetched yet. Plain text: it's a public
     * CDN URL, not a credential.
     */
    val profileImageUrlFlow: Flow<String?> = context.tokenDataStore.data.map { preferences ->
        preferences[KEY_PROFILE_IMAGE_URL]
    }

    /** One-shot read of the stored profile photo URL, or null. */
    suspend fun getProfileImageUrl(): String? =
        context.tokenDataStore.data.first()[KEY_PROFILE_IMAGE_URL]?.takeIf { it.isNotBlank() }

    /** Persists the public account profile fields fetched from GET /2/users/me. */
    suspend fun saveProfile(username: String?, name: String?, profileImageUrl: String?) {
        context.tokenDataStore.edit { preferences ->
            if (!username.isNullOrBlank()) preferences[KEY_USERNAME] = username
            if (!name.isNullOrBlank()) preferences[KEY_NAME] = name
            if (!profileImageUrl.isNullOrBlank()) preferences[KEY_PROFILE_IMAGE_URL] = profileImageUrl
        }
    }

    /**
     * Whether on-device AI agents / system assistants may invoke the *write* AppFunctions
     * (add bookmark, add note, toggle favourite). Defaults to true (current behaviour); the user
     * can revoke it in Settings. Read-only discovery/detail functions are unaffected. This is the
     * only agent-scoping control available on appfunctions alpha09, which does not expose the
     * calling package to function code (see CurioFunctions).
     */
    val allowAgentWritesFlow: Flow<Boolean> = context.tokenDataStore.data.map { preferences ->
        preferences[KEY_ALLOW_AGENT_WRITES] ?: true
    }

    /** Whether Material You dynamic colors are enabled (Settings → Aesthetics). Defaults to false. */
    val useDynamicColorFlow: Flow<Boolean> = context.tokenDataStore.data.map { preferences ->
        preferences[KEY_USE_DYNAMIC_COLOR] ?: false
    }

    /** OS dark-style preference enum name; defaults to DARK when unset. */
    val themeSettingFlow: Flow<String?> = context.tokenDataStore.data.map { preferences ->
        preferences[KEY_THEME_SETTING]
    }

    /** Manual glass-tier override enum name, or null when set to Auto. */
    val glassTierOverrideFlow: Flow<String?> = context.tokenDataStore.data.map { preferences ->
        preferences[KEY_GLASS_TIER_OVERRIDE]
    }

    /** Returns the currently logged-in X userId, or null if not signed in. */
    suspend fun getUserId(): String? =
        context.tokenDataStore.data.first()[KEY_USER_ID]

    /**
     * Whether a usable session exists: a stored access token that decrypts. A blob that is merely
     * present does not count, and one that can never be decrypted again drops the session (see
     * [getAccessToken]).
     */
    suspend fun hasTokens(): Boolean = sessionStatus() == SessionStatus.Usable

    /**
     * Tri-state view of the session for the boot check: a transient Keystore failure is neither
     * "signed in" nor "signed out" — [SessionStatus.Unavailable] lets the caller keep the stored
     * session instead of showing the login screen over credentials that will decrypt again.
     * An undecryptable blob drops the session, exactly as [getAccessToken] does.
     */
    suspend fun sessionStatus(): SessionStatus = when (readSessionSlot(KEY_ACCESS_TOKEN_SURFACE)) {
        is SlotRead.Text -> SessionStatus.Usable
        SlotRead.Missing, SlotRead.Dropped -> SessionStatus.Absent
        SlotRead.KeystoreUnavailable -> SessionStatus.Unavailable
    }

    /**
     * Resolves plain-text decrypted Access Token. Null when there is none, when the Keystore is
     * transiently unavailable (credentials stay stored), or when the stored one can never be
     * decrypted again (the session is signed out).
     */
    suspend fun getAccessToken(): String? =
        (readSessionSlot(KEY_ACCESS_TOKEN_SURFACE) as? SlotRead.Text)?.value

    /**
     * Resolves plain-text decrypted Refresh Token; same contract as [getAccessToken].
     */
    suspend fun getRefreshToken(): String? =
        (readSessionSlot(KEY_REFRESH_TOKEN_SURFACE) as? SlotRead.Text)?.value

    private sealed interface SlotRead {
        data class Text(val value: String) : SlotRead
        object Missing : SlotRead
        object KeystoreUnavailable : SlotRead
        object Dropped : SlotRead
    }

    private suspend fun readSessionSlot(slot: Preferences.Key<String>): SlotRead {
        val encrypted = context.tokenDataStore.data.first()[slot]?.takeIf { it.isNotEmpty() }
            ?: return SlotRead.Missing
        return when (val outcome = decrypt(encrypted)) {
            is Decrypted.Value -> SlotRead.Text(outcome.text)
            Decrypted.Unavailable -> SlotRead.KeystoreUnavailable
            Decrypted.Undecryptable -> {
                Log.w(TAG, "Stored credential is undecryptable; signing out")
                dropSessionIfStillStored(slot, encrypted)
                SlotRead.Dropped
            }
        }
    }

    /**
     * Removes the session, but only if [slot] still holds [blob]: a fresh login or rotation that
     * landed since the read must not be wiped by the verdict on the blob it replaced.
     */
    private suspend fun dropSessionIfStillStored(slot: Preferences.Key<String>, blob: String) {
        context.tokenDataStore.edit { preferences ->
            if (preferences[slot] == blob) preferences.removeSession()
        }
    }

    private fun MutablePreferences.removeSession() {
        remove(KEY_ACCESS_TOKEN_SURFACE)
        remove(KEY_REFRESH_TOKEN_SURFACE)
        remove(KEY_USER_ID)
        remove(KEY_USERNAME)
        remove(KEY_NAME)
        remove(KEY_PROFILE_IMAGE_URL)
    }

    /**
     * Saves credentials safely using crypto envelopes. A session is bound to an account, so a
     * blank [accessToken] or [userId] is rejected rather than stored: a blank user id used to
     * leave a "signed-in" token pair that belonged to nobody.
     */
    suspend fun saveTokens(
        accessToken: String,
        refreshToken: String?,
        userId: String,
        username: String? = null,
        name: String? = null
    ) {
        require(accessToken.isNotBlank()) { "access token must not be blank" }
        require(userId.isNotBlank()) { "user id must not be blank" }
        val encryptedAccess = encrypt(accessToken)
        val encryptedRefresh = refreshToken?.takeIf { it.isNotBlank() }?.let { encrypt(it) }

        context.tokenDataStore.edit { preferences ->
            preferences[KEY_ACCESS_TOKEN_SURFACE] = encryptedAccess
            if (encryptedRefresh != null) preferences[KEY_REFRESH_TOKEN_SURFACE] = encryptedRefresh
            else preferences.remove(KEY_REFRESH_TOKEN_SURFACE)
            preferences[KEY_USER_ID] = userId
            // Null means "not provided by this caller", NOT "remove": the background token
            // refresh saves rotated tokens without profile fields, and removing here made the
            // account name/handle vanish from the UI after the first ~2h refresh. Removal
            // happens only via [clear] at sign-out.
            if (username != null) preferences[KEY_USERNAME] = username
            if (name != null) preferences[KEY_NAME] = name
        }
    }

    /**
     * Compare-and-set persistence of a refreshed credential pair. X rotates the refresh token on
     * every use, so the pair is written only if the stored refresh token is still
     * [consumedRefresh] — the one the refresh call spent. A sign-out ([clear]) or a different
     * account's login that landed while the refresh was in flight leaves a different (or no)
     * refresh token behind; the rotated pair then belongs to a session that is gone and is
     * discarded instead of resurrecting it or binding it to another account. Only the two token
     * slots are written: the user id and profile fields are never touched.
     *
     * The read-compare-write runs inside one DataStore transaction, so it is atomic against
     * [clear] and [saveTokens]. Returns true if the pair was stored.
     */
    suspend fun rotateTokens(consumedRefresh: String, newAccess: String, newRefresh: String): Boolean =
        rotateTokensDetailed(consumedRefresh, newAccess, newRefresh) == RotateOutcome.Rotated

    /**
     * [rotateTokens] with the reason a pair was not stored, so a caller can tell "the session
     * changed under the refresh" from "the Keystore could not be read to compare" (the latter says
     * nothing about the session). Blank arguments are [RotateOutcome.SessionChanged]: nothing to store.
     */
    suspend fun rotateTokensDetailed(consumedRefresh: String, newAccess: String, newRefresh: String): RotateOutcome {
        if (consumedRefresh.isBlank() || newAccess.isBlank() || newRefresh.isBlank()) return RotateOutcome.SessionChanged
        val encryptedAccess = encrypt(newAccess)
        val encryptedRefresh = encrypt(newRefresh)
        var outcome = RotateOutcome.SessionChanged
        context.tokenDataStore.edit { preferences ->
            val blob = preferences[KEY_REFRESH_TOKEN_SURFACE] ?: return@edit
            val stored = when (val read = decrypt(blob)) {
                is Decrypted.Value -> read.text
                Decrypted.Unavailable -> {
                    outcome = RotateOutcome.KeystoreUnavailable
                    return@edit
                }
                Decrypted.Undecryptable -> return@edit
            }
            val matches = java.security.MessageDigest.isEqual(
                stored.toByteArray(Charsets.UTF_8), consumedRefresh.toByteArray(Charsets.UTF_8)
            )
            if (!matches) return@edit
            preferences[KEY_ACCESS_TOKEN_SURFACE] = encryptedAccess
            preferences[KEY_REFRESH_TOKEN_SURFACE] = encryptedRefresh
            outcome = RotateOutcome.Rotated
        }
        return outcome
    }

    /**
     * Resolves the plain-text decrypted Hugging Face token used to fetch gated model weights, or
     * null if none was saved. Independent of the X session — intentionally not removed by [clear].
     */
    suspend fun getHuggingFaceToken(): String? {
        val encryptedBase64 = context.tokenDataStore.data.first()[KEY_HF_TOKEN] ?: return null
        return (decrypt(encryptedBase64) as? Decrypted.Value)?.text
    }

    /** Persists the Hugging Face token under Keystore-backed AES-GCM encryption. */
    suspend fun saveHuggingFaceToken(token: String) {
        val encrypted = encrypt(token)
        context.tokenDataStore.edit { preferences ->
            preferences[KEY_HF_TOKEN] = encrypted
        }
    }

    /**
     * Resolves the user-supplied xAI API key (encrypted), or null if none was saved. Independent
     * of the X session — intentionally not removed by [clear].
     */
    suspend fun getXaiKey(): String? {
        val encryptedBase64 = context.tokenDataStore.data.first()[KEY_XAI_KEY] ?: return null
        return (decrypt(encryptedBase64) as? Decrypted.Value)?.text
    }

    /** Persists (or clears, with a blank value) the xAI API key under AES-GCM encryption. */
    suspend fun saveXaiKey(key: String) {
        context.tokenDataStore.edit { preferences ->
            if (key.isBlank()) preferences.remove(KEY_XAI_KEY)
            else preferences[KEY_XAI_KEY] = encrypt(key)
        }
    }

    /**
     * User-supplied X OAuth client ID (BYOK for bookmark sync), or null if none was saved.
     * Stored in plain text intentionally: an OAuth public-client ID is not a secret (it appears
     * verbatim in the browser authorize URL), and skipping the Keystore round-trip means a
     * Keystore hiccup can never silently knock sync back to the built-in client.
     * Independent of the X session — intentionally not removed by [clear], so signing out to
     * re-login (required after changing the ID) doesn't wipe it.
     */
    suspend fun getXClientId(): String? =
        context.tokenDataStore.data.first()[KEY_X_CLIENT_ID]?.takeIf { it.isNotBlank() }

    /** Persists (or clears, with a blank value) the user-supplied X OAuth client ID. */
    suspend fun saveXClientId(clientId: String) {
        context.tokenDataStore.edit { preferences ->
            if (clientId.isBlank()) preferences.remove(KEY_X_CLIENT_ID)
            else preferences[KEY_X_CLIENT_ID] = clientId.trim()
        }
    }

    /**
     * The single choke point for choosing the X OAuth client ID: user-supplied (BYOK) first, then
     * the secrets-plugin CLIENT_ID, then the gradle-injected X_CLIENT_ID default. Login AND token
     * refresh must both resolve through here — they previously preferred the two BuildConfig
     * fields in OPPOSITE orders, so when the fields differed the refresh went out with a client_id
     * that didn't match the one that minted the token, and every sync after the ~2h access-token
     * expiry failed with HTTP 401.
     */
    suspend fun resolveXClientId(): String {
        getXClientId()?.let { return it }
        return BuildConfig.X_CLIENT_ID
    }

    /** One-shot read of the agent-write permission, for the AppFunction write gate. */
    suspend fun isAgentWritesAllowed(): Boolean =
        context.tokenDataStore.data.first()[KEY_ALLOW_AGENT_WRITES] ?: true

    /** Persists the agent-write permission toggled from Settings. */
    suspend fun setAgentWritesAllowed(allowed: Boolean) {
        context.tokenDataStore.edit { preferences ->
            preferences[KEY_ALLOW_AGENT_WRITES] = allowed
        }
    }

    /** Persists the Material You dynamic-color toggle from Settings. */
    suspend fun setUseDynamicColor(enabled: Boolean) {
        context.tokenDataStore.edit { preferences ->
            preferences[KEY_USE_DYNAMIC_COLOR] = enabled
        }
    }

    /** Persists the OS dark-style preference from Settings. */
    suspend fun setThemeSetting(setting: String) {
        context.tokenDataStore.edit { preferences ->
            preferences[KEY_THEME_SETTING] = setting
        }
    }

    /** Persists (or clears) the manual glass-tier override from Settings. */
    suspend fun setGlassTierOverride(tier: String?) {
        context.tokenDataStore.edit { preferences ->
            if (tier.isNullOrBlank()) preferences.remove(KEY_GLASS_TIER_OVERRIDE)
            else preferences[KEY_GLASS_TIER_OVERRIDE] = tier
        }
    }

    /**
     * Pending OAuth PKCE challenge persisted across background process death.
     */
    data class PendingPkceChallenge(
        val state: String,
        val codeVerifier: String,
        val createdAtMillis: Long
    )

    /**
     * Persists a pending OAuth PKCE challenge with AES-GCM encryption for [codeVerifier].
     */
    suspend fun savePendingPkce(
        state: String,
        codeVerifier: String,
        createdAtMillis: Long = System.currentTimeMillis()
    ) {
        val encryptedVerifier = encrypt(codeVerifier)
        context.tokenDataStore.edit { preferences ->
            preferences[KEY_PKCE_STATE] = state
            preferences[KEY_PKCE_CODE_VERIFIER] = encryptedVerifier
            preferences[KEY_PKCE_CREATED_AT] = createdAtMillis
        }
    }

    /**
     * Reads and decrypts the pending PKCE challenge if present and within [PKCE_TTL_MS]. A stale,
     * partial or permanently unreadable challenge is cleared; a transient Keystore failure returns
     * null but leaves it stored. A stamp further in the future than [PKCE_CLOCK_SKEW_TOLERANCE_MS]
     * means the wall clock jumped back: fail closed rather than let the challenge outlive its window.
     */
    suspend fun getPendingPkce(nowMillis: Long = System.currentTimeMillis()): PendingPkceChallenge? {
        val prefs = context.tokenDataStore.data.first()
        val state = prefs[KEY_PKCE_STATE]
        val encryptedVerifier = prefs[KEY_PKCE_CODE_VERIFIER]
        val createdAt = prefs[KEY_PKCE_CREATED_AT]

        if (state == null && encryptedVerifier == null && createdAt == null) return null
        if (state.isNullOrBlank() || encryptedVerifier.isNullOrBlank() || createdAt == null || createdAt <= 0L) {
            clearPendingPkce()
            return null
        }

        val age = nowMillis - createdAt
        if (age < -PKCE_CLOCK_SKEW_TOLERANCE_MS || age > PKCE_TTL_MS) {
            clearPendingPkce()
            return null
        }

        val verifier = when (val read = decrypt(encryptedVerifier)) {
            is Decrypted.Value -> read.text
            Decrypted.Unavailable -> return null
            Decrypted.Undecryptable -> ""
        }
        if (verifier.isBlank()) {
            clearPendingPkce()
            return null
        }

        return PendingPkceChallenge(
            state = state,
            codeVerifier = verifier,
            createdAtMillis = createdAt
        )
    }

    /**
     * Clears any persisted pending OAuth PKCE challenge.
     */
    suspend fun clearPendingPkce() {
        context.tokenDataStore.edit { preferences -> preferences.removePendingPkce() }
    }

    private fun MutablePreferences.removePendingPkce() {
        remove(KEY_PKCE_STATE)
        remove(KEY_PKCE_CODE_VERIFIER)
        remove(KEY_PKCE_CREATED_AT)
    }

    /**
     * Purges all locally cached session elements completely.
     */
    suspend fun clear() {
        context.tokenDataStore.edit { preferences ->
            preferences.removeSession()
            preferences.removePendingPkce()
        }
    }

    // --- CRYPTO LOGIC ---

    /** Outcome of reading one encrypted blob. */
    private sealed interface Decrypted {
        data class Value(val text: String) : Decrypted

        /** The blob can never be decrypted again: corrupt envelope, failed authentication, or a lost key. */
        object Undecryptable : Decrypted

        /** A transient Keystore failure: the same blob may decrypt later, so nothing is dropped. */
        object Unavailable : Decrypted
    }

    /**
     * Definitive key loss: [KeyPermanentlyInvalidatedException], thrown directly by the key lookup
     * and by `Cipher.init` (the Keystore operation is begun there), or carried as the cause when
     * `engineDoFinal` re-wraps a failed begin as IllegalBlockSizeException. Deliberately NOT
     * UnrecoverableKeyException or IllegalBlockSizeException: the platform raises those for every
     * other Keystore error too, including transient ones (see [KeySource.secretKey]).
     */
    private fun isKeyLoss(e: Throwable): Boolean =
        generateSequence(e) { it.cause }.take(MAX_CAUSE_DEPTH).any { it is KeyPermanentlyInvalidatedException }

    private fun encrypt(plainText: String): String {
        val cipher = encryptingCipher()
        val cipherText = cipher.doFinal(plainText.toByteArray(Charsets.UTF_8))
        val iv = cipher.iv

        // Combine IV and CipherText: [IV_Length (4 bytes)][IV][CipherText]
        val combined = ByteArray(4 + iv.size + cipherText.size)
        combined[0] = (iv.size shr 24).toByte()
        combined[1] = (iv.size shr 16).toByte()
        combined[2] = (iv.size shr 8).toByte()
        combined[3] = iv.size.toByte()

        System.arraycopy(iv, 0, combined, 4, iv.size)
        System.arraycopy(cipherText, 0, combined, 4 + iv.size, cipherText.size)

        return Base64.encodeToString(combined, Base64.DEFAULT)
    }

    /**
     * A cipher initialised for encryption. A key that was lost for good is discarded and replaced
     * once (what it protected is unreadable anyway and is dropped when next read); a transient
     * Keystore failure propagates to the caller — encrypting under a stale or fallback key would
     * store something that cannot be decrypted later.
     */
    private fun encryptingCipher(): Cipher {
        try {
            return Cipher.getInstance(TRANSFORMATION).apply { init(Cipher.ENCRYPT_MODE, keySource.secretKey()) }
        } catch (e: Exception) {
            if (!isKeyLoss(e)) throw e
            Log.w(TAG, "Keystore key lost; generating a new one", e)
            keySource.discard()
            return Cipher.getInstance(TRANSFORMATION).apply { init(Cipher.ENCRYPT_MODE, keySource.secretKey()) }
        }
    }

    private fun decrypt(encryptedBase64: String): Decrypted {
        val combined = try {
            Base64.decode(encryptedBase64, Base64.DEFAULT)
        } catch (e: IllegalArgumentException) {
            return Decrypted.Undecryptable
        }
        if (combined.size < 4) return Decrypted.Undecryptable

        val ivSize = ((combined[0].toInt() and 0xFF) shl 24) or
                ((combined[1].toInt() and 0xFF) shl 16) or
                ((combined[2].toInt() and 0xFF) shl 8) or
                (combined[3].toInt() and 0xFF)

        // Harden the envelope header against corruption/hostility before allocating:
        // a huge or negative length used to slip past the size check via Int overflow
        // (4 + ivSize wraps negative), then ByteArray(huge) threw OutOfMemoryError —
        // an Error the catch below cannot intercept. Real GCM IVs are 12 bytes.
        if (ivSize <= 0 || ivSize > MAX_IV_BYTES || combined.size < 4 + ivSize) return Decrypted.Undecryptable

        val iv = ByteArray(ivSize)
        System.arraycopy(combined, 4, iv, 0, ivSize)

        val cipherTextSize = combined.size - 4 - ivSize
        // Structure, not Keystore state: a truncated envelope would reach the Keystore as a
        // too-short input, which it reports as the catch-all IllegalBlockSizeException.
        if (cipherTextSize < GCM_TAG_BYTES) return Decrypted.Undecryptable
        val cipherText = ByteArray(cipherTextSize)
        System.arraycopy(combined, 4 + ivSize, cipherText, 0, cipherTextSize)

        return try {
            val cipher = Cipher.getInstance(TRANSFORMATION).apply {
                init(Cipher.DECRYPT_MODE, keySource.secretKey(), GCMParameterSpec(128, iv))
            }
            Decrypted.Value(String(cipher.doFinal(cipherText), Charsets.UTF_8))
        } catch (e: Exception) {
            when {
                isKeyLoss(e) -> {
                    Log.w(TAG, "Keystore key lost for good", e)
                    keySource.discard()
                    Decrypted.Undecryptable
                }
                // A healthy key that rejects this blob: the GCM tag does not verify
                // (AEADBadTagException is a BadPaddingException), the platform's invalid-argument
                // verdict (also BadPaddingException), or an IV the Keystore refuses.
                e is BadPaddingException || e is InvalidAlgorithmParameterException -> {
                    Log.w(TAG, "Stored envelope failed authentication", e)
                    Decrypted.Undecryptable
                }
                else -> {
                    Log.w(TAG, "Keystore unavailable while decrypting", e)
                    Decrypted.Unavailable
                }
            }
        }
    }
}

/** The production [KeySource]: an AES-GCM key held by the Android Keystore under [KEY_ALIAS]. */
internal object AndroidKeySource : KeySource {
    private const val KEY_ALIAS = "CurioTokenStoreKey"
    private const val ANDROID_KEY_STORE = "AndroidKeyStore"

    @Volatile private var debugFallbackKey: SecretKey? = null

    override fun secretKey(): SecretKey {
        try {
            val keyStore = KeyStore.getInstance(ANDROID_KEY_STORE).apply { load(null) }
            (keyStore.getKey(KEY_ALIAS, null) as? SecretKey)?.let { return it }

            val keyGenerator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, ANDROID_KEY_STORE)
            val spec = KeyGenParameterSpec.Builder(
                KEY_ALIAS,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .build()
            keyGenerator.init(spec)
            return keyGenerator.generateKey()
        } catch (e: KeyPermanentlyInvalidatedException) {
            throw e // definitive key loss: the caller decides (it is not a reason for a fallback key)
        } catch (e: UnrecoverableKeyException) {
            throw e // transient or not, the lookup failed on a real Keystore: a fallback key would store unreadable data
        } catch (e: Exception) {
            // Software fallback only in debug builds (JVM unit / screenshot tests where the
            // AndroidKeyStore provider is absent). A release build reports the failure to the caller;
            // it never clears credentials over what may be a transient Keystore error.
            if (BuildConfig.DEBUG) {
                return debugFallbackKey ?: synchronized(this) {
                    debugFallbackKey ?: SecretKeySpec(
                        ByteArray(16) { 0x55.toByte() }, // 128-bit stable fallback test key
                        "AES"
                    ).also { debugFallbackKey = it }
                }
            }
            throw SecurityException("AndroidKeyStore unavailable", e)
        }
    }

    override fun discard() {
        try {
            KeyStore.getInstance(ANDROID_KEY_STORE).apply { load(null) }.deleteEntry(KEY_ALIAS)
        } catch (e: Exception) {
            Log.w("TokenStore", "Could not delete the lost Keystore key: ${e.message}")
        }
    }
}

