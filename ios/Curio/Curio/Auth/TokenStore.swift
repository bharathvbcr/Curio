import Foundation
import Combine
import Security
import os

/// Persists and retrieves OAuth credentials (and the HF / xAI secrets) in the iOS **Keychain**.
/// Ports `data/remote/TokenStore.kt`.
///
/// Android used AndroidKeyStore AES-GCM over a Preferences DataStore named `curio_tokens`. On iOS
/// the Keychain already provides hardware-backed, at-rest-encrypted secure storage, so we take
/// **Path A** (direct Keychain, CONVENTIONS §"AndroidKeyStore AES-GCM + DataStore" / §9) — each
/// secret is a `kSecClassGenericPassword` item with
/// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` (available after first unlock, never
/// migrated to a new device — mirroring the device-bound, non-exportable AndroidKeyStore key). The
/// per-item AES-GCM envelope the Android code hand-rolled is unnecessary and intentionally dropped:
/// the Keychain is the encryption boundary.
///
/// **Account-string fidelity (CONVENTIONS §"Persistence-key stability is sacred"):** the Keychain
/// `kSecAttrAccount` values are the *exact* DataStore preference keys from Android
/// (`access_token_surface`, `refresh_token_surface`, `user_id`, `user_username`, `user_name`,
/// `hf_token_surface`, `xai_key_surface`) so a migrated install (or a shared semantic contract)
/// reads/writes the same logical slots. Never rename these.
///
/// **Semantics preserved verbatim from Kotlin:**
/// - `hasTokens()` = access-token item present AND non-empty (`!isNullOrEmpty`).
/// - `saveTokens(refreshToken: nil)` removes the refresh slot (Kotlin stores an empty string there;
///   the Keychain cannot reliably overwrite an item with empty data on macOS), so a later
///   `getRefreshToken()` returns `nil` (absent and empty are both "no refresh token").
/// - `saveTokens` writes access, then refresh (or deletes it), then user id. A throw from the
///   second or third mutation restores the previous three items and does not publish. Username
///   and name stay best-effort after that trio commits.
/// - `saveTokens(username: nil)` / `name: nil` leave that item untouched (nil = "not provided");
///   only `clear()` removes the profile. Token refresh goes through `rotateTokens` (compare-and-set).
/// - `saveXaiKey("")` / blank **deletes** the xAI item (Kotlin `if (key.isBlank()) remove`).
/// - `clear()` removes ONLY the X-session items (access/refresh/userId/username/name). If the
///   access delete fails, nothing is published. If a later delete fails, identity publishers go
///   nil and the error is thrown. The HF token and xAI key survive (Kotlin `clear` leaves
///   `KEY_HF_TOKEN` / `KEY_XAI_KEY`).
///
/// **Reactive identity (CONVENTIONS §11):** Android exposed `userIdFlow` / `usernameFlow` /
/// `nameFlow` as hot DataStore-backed `Flow<String?>`. Here three `CurrentValueSubject<String?,
/// Never>` carry the current value and re-emit on every `saveTokens` / `clear`, exposed as
/// `AnyPublisher`s. They are seeded from the Keychain at construction. The subjects are reference
/// types, created before isolation is established, and are `nonisolated` so `AuthRepositoryImpl`'s
/// boot restore and the auth controller can subscribe without hopping onto the actor.
///
/// `actor` per CONVENTIONS §5 (owns mutable secure-storage access; serializes reads/writes).
actor TokenStore {

    // MARK: - Account keys (mirror Android DataStore preference keys EXACTLY)

    private enum Account {
        static let accessToken = "access_token_surface"
        static let refreshToken = "refresh_token_surface"
        static let userId = "user_id"
        static let username = "user_username"
        static let name = "user_name"
        static let huggingFaceToken = "hf_token_surface"
        static let xaiKey = "xai_key_surface"
    }

    /// Default Keychain service namespace for all Curio secrets (groups the items; mirrors the
    /// `curio_tokens` DataStore name).
    static let defaultService = "com.curio.app.tokens"

    /// Active service namespace for this store instance (configurable for tests to isolate state).
    /// `rotateTokens` addresses SecItem with this service directly; session reads and writes go
    /// through `keychain`, which uses the same service unless a test injects a scripted store.
    private let service: String
    private let keychain: any TokenKeychain

    /// UserDefaults key for the agent-write permission (Android DataStore `allow_agent_writes`).
    /// A plain preference, not a secret — it lives in UserDefaults, not the Keychain.
    private static let allowAgentWritesKey = "allow_agent_writes"

    private static let logger = Logger(subsystem: "com.curio.app", category: "TokenStore")

    // MARK: - Reactive identity subjects (nonisolated, reference-typed, thread-safe)

    // `nonisolated(unsafe)`: Combine subjects are reference-typed and thread-safe for send/subscribe
    // but not formally `Sendable`; we vouch for the cross-isolation access.
    private nonisolated(unsafe) let userIdSubject: CurrentValueSubject<String?, Never>
    private nonisolated(unsafe) let usernameSubject: CurrentValueSubject<String?, Never>
    private nonisolated(unsafe) let nameSubject: CurrentValueSubject<String?, Never>
    private nonisolated(unsafe) let allowAgentWritesSubject: CurrentValueSubject<Bool, Never>

    /// Observable mapping of the current logged-in X userId (Android `userIdFlow`).
    nonisolated var userIdPublisher: AnyPublisher<String?, Never> {
        userIdSubject.eraseToAnyPublisher()
    }

    /// Observable X handle (without the leading `@`) of the current account (Android `usernameFlow`).
    nonisolated var usernamePublisher: AnyPublisher<String?, Never> {
        usernameSubject.eraseToAnyPublisher()
    }

    /// Observable X display name of the current account (Android `nameFlow`).
    nonisolated var namePublisher: AnyPublisher<String?, Never> {
        nameSubject.eraseToAnyPublisher()
    }

    /// Whether on-device AI agents / system assistants may invoke the *write* App Intents
    /// (add bookmark, add note, toggle favourite). Defaults to true; the user can revoke it in
    /// Settings. Read-only discovery/detail intents are unaffected. Android `allowAgentWritesFlow`.
    nonisolated var allowAgentWritesPublisher: AnyPublisher<Bool, Never> {
        allowAgentWritesSubject.eraseToAnyPublisher()
    }

    // MARK: - Init

    init(service: String = TokenStore.defaultService, keychain: (any TokenKeychain)? = nil) {
        self.service = service
        let resolved: any TokenKeychain = keychain ?? SecItemTokenKeychain(service: service)
        self.keychain = resolved
        userIdSubject = CurrentValueSubject(resolved.read(account: Account.userId))
        usernameSubject = CurrentValueSubject(resolved.read(account: Account.username))
        nameSubject = CurrentValueSubject(resolved.read(account: Account.name))
        allowAgentWritesSubject = CurrentValueSubject(Self.readAllowAgentWrites())
    }

    // MARK: - Session reads

    /// Returns the currently logged-in X userId, or `nil` if not signed in. Plain `suspend` →
    /// `async` (no throws), per CONVENTIONS §3.
    func getUserId() -> String? {
        keychain.read(account: Account.userId)
    }

    /// Checks whether cached credentials exist: the access-token item must be present AND non-empty
    /// (Kotlin `!prefs[KEY_ACCESS_TOKEN_SURFACE].isNullOrEmpty()`).
    func hasTokens() -> Bool {
        guard let token = keychain.read(account: Account.accessToken) else { return false }
        return !token.isEmpty
    }

    /// Resolves the plain-text access token, or `nil` if none was saved.
    func getAccessToken() -> String? {
        keychain.read(account: Account.accessToken)
    }

    /// Resolves the stored X handle (without the leading `@`), or `nil`. Mirrors reading the
    /// Android `usernameFlow`'s current value (used by the boot restore).
    func getUsername() -> String? {
        keychain.read(account: Account.username)
    }

    /// Resolves the stored X display name, or `nil`. Mirrors reading the Android `nameFlow`'s
    /// current value (used by the boot restore).
    func getName() -> String? {
        keychain.read(account: Account.name)
    }

    /// Resolves the plain-text refresh token, or `nil` if none was saved. The empty-string sentinel
    /// written for a missing refresh token (see `saveTokens`) is normalised back to `nil`.
    func getRefreshToken() -> String? {
        guard let token = keychain.read(account: Account.refreshToken), !token.isEmpty else {
            return nil
        }
        return token
    }

    // MARK: - Session writes

    /// Saves a NEW sign-in's credentials. Throws if the access token, refresh token, or user id
    /// cannot be written, so a sign-in is not reported as successful when the Keychain rejected it,
    /// and `TokenStoreError.invalidUserId` for a blank user id (nothing is written: a session
    /// without an identity would be bound to whatever account the next request resolves to).
    /// Access, refresh, and user id commit together: a failure of the refresh or user-id mutation
    /// restores the previous three items and does not publish. If that restore throws, the restore
    /// error propagates and the new user id is still not published. Display name and handle are
    /// best-effort after the session commits and never roll it back. Semantics (port of the Android twin):
    /// - refresh token: persisted, or removed when `nil`;
    /// - username / name: written (and emitted) only when non-nil. `nil` means "not provided by
    ///   this caller", NOT "remove" — only [clear] removes the profile at sign-out.
    ///
    /// Token *refresh* must NOT come through here; use [rotateTokens], which cannot resurrect a
    /// signed-out session or rebind tokens to another account.
    func saveTokens(
        accessToken: String,
        refreshToken: String?,
        userId: String,
        username: String? = nil,
        name: String? = nil
    ) throws {
        guard !userId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TokenStoreError.invalidUserId
        }
        let previousAccess = keychain.read(account: Account.accessToken)
        let previousRefresh = keychain.read(account: Account.refreshToken)
        let previousUserId = keychain.read(account: Account.userId)

        try keychain.write(account: Account.accessToken, value: accessToken)
        do {
            if let refreshToken {
                try keychain.write(account: Account.refreshToken, value: refreshToken)
            } else {
                // "No refresh token" is the absence of the item (`getRefreshToken` reads absent and empty
                // alike). Writing "" over an existing item is not reliable on the macOS keychain, where
                // the update left the PREVIOUS session's refresh token in place.
                try keychain.delete(account: Account.refreshToken)
            }
            try keychain.write(account: Account.userId, value: userId)
        } catch let mutationError {
            let previous: [(account: String, value: String?)] = [
                (Account.accessToken, previousAccess),
                (Account.refreshToken, previousRefresh),
                (Account.userId, previousUserId)
            ]
            var restoreError: Error?
            for snapshot in previous {
                do {
                    try restore(snapshot.account, snapshot.value)
                } catch {
                    if restoreError == nil { restoreError = error }
                }
            }
            if let restoreError { throw restoreError }
            throw mutationError
        }

        // Re-emit identity only after access, refresh, and user id have all committed.
        userIdSubject.send(userId)
        if let username, (try? keychain.write(account: Account.username, value: username)) != nil {
            usernameSubject.send(username)
        }
        if let name, (try? keychain.write(account: Account.name, value: name)) != nil {
            nameSubject.send(name)
        }
    }

    /// Compare-and-set rotation for the OAuth refresh flow. Writes the new access token (and the
    /// new refresh token, or keeps the consumed one when the server did not rotate it) ONLY if the
    /// stored refresh token still equals `consumedRefresh`, the one the refresh request spent.
    /// Returns whether it wrote.
    ///
    /// Refresh runs for seconds between reading the stored token and persisting the result. If the
    /// user signed out ([clear]) or signed in as someone else in that window, the stored refresh
    /// token no longer matches, so the late result is dropped: no credential survives sign-out
    /// and a token minted for account A is never written next to account B's identity. Never
    /// touches the user id or profile, and runs without suspension, so the actor makes the
    /// check-and-write atomic against every other `TokenStore` call.
    @discardableResult
    func rotateTokens(consumedRefresh: String, access: String, refresh: String?) throws -> Bool {
        guard !consumedRefresh.isEmpty,
              Self.readString(account: Account.refreshToken, service: service) == consumedRefresh else {
            return false
        }
        // Refresh first: if the access write then fails, the next 401 can still recover from the
        // newer refresh token, whereas the consumed one is already dead server-side.
        try Self.write(account: Account.refreshToken, value: refresh ?? consumedRefresh, service: service)
        try Self.write(account: Account.accessToken, value: access, service: service)
        return true
    }

    // MARK: - Hugging Face token (survives clear())

    /// Resolves the Hugging Face token used to fetch gated model weights, or `nil`. Independent of
    /// the X session — intentionally **not** removed by `clear()`.
    func getHuggingFaceToken() -> String? {
        keychain.read(account: Account.huggingFaceToken)
    }

    /// Persists the Hugging Face token. Throws when the Keychain rejects the write.
    func saveHuggingFaceToken(_ token: String) throws {
        try keychain.write(account: Account.huggingFaceToken, value: token)
    }

    // MARK: - xAI key (survives clear(); blank deletes)

    /// Resolves the user-supplied xAI API key, or `nil`. Independent of the X session — intentionally
    /// **not** removed by `clear()`.
    func getXaiKey() -> String? {
        keychain.read(account: Account.xaiKey)
    }

    /// Persists (or clears, with a blank value) the xAI API key. A blank key removes the item.
    /// Throws when the Keychain rejects the write.
    func saveXaiKey(_ key: String) throws {
        if key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try keychain.delete(account: Account.xaiKey)
        } else {
            try keychain.write(account: Account.xaiKey, value: key)
        }
    }

    // MARK: - Agent write permission (plain preference; survives clear())

    /// One-shot read of the agent-write permission, for the App Intent write gate
    /// (Android `isAgentWritesAllowed`). Defaults to true when never set.
    func isAgentWritesAllowed() -> Bool {
        Self.readAllowAgentWrites()
    }

    /// Persists the agent-write permission toggled from Settings (Android `setAgentWritesAllowed`).
    func setAgentWritesAllowed(_ allowed: Bool) {
        UserDefaults.standard.set(allowed, forKey: Self.allowAgentWritesKey)
        allowAgentWritesSubject.send(allowed)
    }

    /// Reads the persisted permission, defaulting to true when the key was never written
    /// (mirrors Android `preferences[KEY_ALLOW_AGENT_WRITES] ?: true`).
    private static func readAllowAgentWrites() -> Bool {
        UserDefaults.standard.object(forKey: allowAgentWritesKey) as? Bool ?? true
    }

    // MARK: - Session purge

    /// Purges the X-session items ONLY (access/refresh/userId/username/name). The HF token and xAI
    /// key intentionally survive (mirrors Kotlin `clear`, which leaves `KEY_HF_TOKEN` / `KEY_XAI_KEY`
    /// in place). A missing item is success. If the access-token delete fails, publishers are left
    /// unchanged and the error is thrown. If a later delete fails after the access token is gone,
    /// user id, username, and name are published as nil and the first of those errors is thrown so
    /// a retry can remove whatever remains.
    func clear() throws {
        try keychain.delete(account: Account.accessToken)
        var firstFailure: Error?
        for account in [Account.refreshToken, Account.userId, Account.username, Account.name] {
            do {
                try keychain.delete(account: account)
            } catch {
                if firstFailure == nil { firstFailure = error }
            }
        }
        userIdSubject.send(nil)
        usernameSubject.send(nil)
        nameSubject.send(nil)
        if let firstFailure { throw firstFailure }
    }

    /// Puts one session slot back. An item that was absent is deleted, including a refresh token
    /// the failed save had just created.
    private func restore(_ account: String, _ previous: String?) throws {
        if let previous {
            try keychain.write(account: account, value: previous)
        } else {
            try keychain.delete(account: account)
        }
    }

    // MARK: - Keychain primitives (static — used during init before isolation is established)

    /// Base query identifying a single generic-password item by service + account.
    private static func baseQuery(account: String, service: String) throws -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        for (key, value) in try KeychainScope.extras() {
            query[key] = value
        }
        return query
    }

    /// Reads a UTF-8 string for `account`, or `nil` if absent. A Keychain rejection other than
    /// "not found" is recorded and logged; it is not reported as a normal signed-out state.
    fileprivate static func readString(account: String, service: String) -> String? {
        let (status, item) = copy(account: account, service: service)
        guard status == errSecSuccess else {
            if status != errSecItemNotFound {
                KeychainFailure.record(status)
                logger.error("Keychain read failed (\(KeychainFailure.describe(status), privacy: .public))")
            }
            return nil
        }
        guard let data = item as? Data else { return nil }
        let text = String(data: data, encoding: .utf8)
        if text == nil {
            KeychainFailure.record(errSecDecode)
            logger.error("Keychain item for \(account, privacy: .public) was not UTF-8")
        }
        return text
    }

    private static func copy(account: String, service: String) -> (OSStatus, CFTypeRef?) {
        for _ in 0..<2 {
            let query: [String: Any]
            do {
                var built = try baseQuery(account: account, service: service)
                built[kSecReturnData as String] = true
                built[kSecMatchLimit as String] = kSecMatchLimitOne
                query = built
            } catch let TokenStoreError.keychain(status) {
                return (status, nil)
            } catch {
                return (errSecNotAvailable, nil)
            }
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            if KeychainScope.adoptLoginFallback(after: status) { continue }
            return (status, item)
        }
        return (errSecMissingEntitlement, nil)
    }

    /// Upserts a UTF-8 string for `account`. Accessibility is set on add only; rewriting it on
    /// every update makes macOS prompt again. The value itself is always replaced.
    fileprivate static func write(account: String, value: String, service: String) throws {
        let data = Data(value.utf8)
        for _ in 0..<2 {
            let query = try baseQuery(account: account, service: service)
            let updateStatus = SecItemUpdate(
                query as CFDictionary,
                [kSecValueData as String: data] as CFDictionary
            )
            if updateStatus == errSecSuccess { return }
            if KeychainScope.adoptLoginFallback(after: updateStatus) { continue }

            if updateStatus == errSecItemNotFound {
                var addQuery = query
                addQuery[kSecValueData as String] = data
                addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                #if os(macOS)
                if let access = KeychainScope.loginAccess() {
                    addQuery[kSecAttrAccess as String] = access
                }
                #endif
                let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
                if addStatus == errSecSuccess { return }
                if KeychainScope.adoptLoginFallback(after: addStatus) { continue }
                if addStatus == errSecDuplicateItem {
                    let retry = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
                    if retry == errSecSuccess { return }
                    KeychainFailure.record(retry)
                    logger.error("Keychain replace failed (\(KeychainFailure.describe(retry), privacy: .public))")
                    try KeychainWrite.requireSuccess(retry)
                }
                KeychainFailure.record(addStatus)
                logger.error("Keychain add failed (\(KeychainFailure.describe(addStatus), privacy: .public))")
                try KeychainWrite.requireSuccess(addStatus)
            } else {
                KeychainFailure.record(updateStatus)
                logger.error("Keychain update failed (\(KeychainFailure.describe(updateStatus), privacy: .public))")
                try KeychainWrite.requireSuccess(updateStatus)
            }
            return
        }
        KeychainFailure.record(errSecMissingEntitlement)
        try KeychainWrite.requireSuccess(errSecMissingEntitlement)
    }

    /// Removes the item. `errSecItemNotFound` is success. Any other status throws.
    fileprivate static func delete(account: String, service: String) throws {
        if let forced = KeychainFault.injectedDeleteStatus() {
            if forced == errSecSuccess || forced == errSecItemNotFound { return }
            KeychainFailure.record(forced)
            logger.error("Keychain delete failed (\(KeychainFailure.describe(forced), privacy: .public))")
            try KeychainWrite.requireSuccess(forced)
        }
        for _ in 0..<2 {
            let status = SecItemDelete(try baseQuery(account: account, service: service) as CFDictionary)
            if status == errSecSuccess || status == errSecItemNotFound { return }
            if KeychainScope.adoptLoginFallback(after: status) { continue }
            KeychainFailure.record(status)
            logger.error("Keychain delete failed (\(KeychainFailure.describe(status), privacy: .public))")
            try KeychainWrite.requireSuccess(status)
            return
        }
        KeychainFailure.record(errSecMissingEntitlement)
        try KeychainWrite.requireSuccess(errSecMissingEntitlement)
    }

    private static func tryDelete(account: String, service: String) {
        do {
            try delete(account: account, service: service)
        } catch {
            logger.error("Keychain delete failed for \(account, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Synchronous secret used by the Mac agent token, which is checked on the socket path.
    nonisolated static func readAccount(_ account: String, service: String = TokenStore.defaultService) -> String? {
        readString(account: account, service: service)
    }

    nonisolated static func writeAccount(_ account: String, _ value: String, service: String = TokenStore.defaultService) throws {
        try write(account: account, value: value, service: service)
    }
}

/// Read, write, and delete of one generic-password account. The production implementation is
/// `SecItemTokenKeychain`; tests inject a scripted store so a chosen mutation can fail without
/// touching the login keychain.
protocol TokenKeychain: Sendable {
    func read(account: String) -> String?
    func write(account: String, value: String) throws
    func delete(account: String) throws
}

/// SecItem backend. `delete` still consults `KeychainFault.injectedDeleteStatus()` so the
/// isolated-service tests keep faulting the real keychain path.
struct SecItemTokenKeychain: TokenKeychain {
    let service: String

    func read(account: String) -> String? {
        TokenStore.readString(account: account, service: service)
    }

    func write(account: String, value: String) throws {
        try TokenStore.write(account: account, value: value, service: service)
    }

    func delete(account: String) throws {
        try TokenStore.delete(account: account, service: service)
    }
}

enum TokenStoreError: Error, LocalizedError, Sendable {
    case keychain(OSStatus)
    /// A session must carry the account it belongs to; a blank id is refused before any write.
    case invalidUserId

    var errorDescription: String? {
        switch self {
        case let .keychain(status):
            return "Could not save the sign-in (Keychain \(KeychainFailure.describe(status)))."
        case .invalidUserId:
            return "Could not save the sign-in (the account has no user id)."
        }
    }
}

enum KeychainWrite {
    static func requireSuccess(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            throw TokenStoreError.keychain(status)
        }
    }
}

/// Test-only delete status. Nil in production, so `SecItemDelete` runs on the temporary
/// test keychain or the real store. A non-nil value skips `SecItem` entirely.
enum KeychainFault {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var deleteStatus: OSStatus?

    static func setDeleteStatus(_ status: OSStatus?) {
        lock.lock()
        deleteStatus = status
        lock.unlock()
    }

    static func injectedDeleteStatus() -> OSStatus? {
        lock.lock()
        defer { lock.unlock() }
        return deleteStatus
    }
}

enum KeychainFailure {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var status: OSStatus?

    static func record(_ value: OSStatus) {
        lock.lock()
        status = value
        lock.unlock()
    }

    static func latest() -> OSStatus? {
        lock.lock()
        defer { lock.unlock() }
        return status
    }

    static func describe(_ status: OSStatus) -> String {
        let phrase = SecCopyErrorMessageString(status, nil) as String? ?? "Keychain error"
        return "status \(status): \(phrase)"
    }
}

#if os(macOS)
/// macOS item placement. The data-protection keychain is used when this process can
/// (`kSecUseDataProtectionKeychain`). `errSecMissingEntitlement` (-34018) switches to the
/// login keychain, with an ACL that trusts this app and a search list so reads do not
/// return `errSecItemNotFound` (-25300). Tests never touch the login keychain.
enum KeychainScope {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var useLogin = false
    nonisolated(unsafe) private static var temporary: TemporaryKeychain?
    nonisolated(unsafe) private static var didMigrate = false

    static func extras() throws -> [String: Any] {
        if KeychainProcess.isTesting {
            let keychain = try temporaryKeychain()
            return [
                kSecUseKeychain as String: keychain.ref,
                kSecMatchSearchList as String: [keychain.ref]
            ]
        }
        migrateLegacyFileKeychainIfNeeded()
        if useLogin {
            return try loginExtras()
        }
        return [kSecUseDataProtectionKeychain as String: true]
    }

    /// True when the data-protection keychain refused this process, so the next attempt
    /// uses the login keychain. Returns false for every other status, including "not found".
    static func adoptLoginFallback(after status: OSStatus) -> Bool {
        guard status == errSecMissingEntitlement, !KeychainProcess.isTesting, !useLogin else { return false }
        lock.lock()
        useLogin = true
        lock.unlock()
        logger.warning("Data-protection keychain unavailable (\(KeychainFailure.describe(status), privacy: .public)); using the login keychain")
        return true
    }

    /// Login-keychain adds trust this app until the binary is signed again. Not used for
    /// the data-protection keychain or for the temporary test keychain.
    static func loginAccess() -> SecAccess? {
        guard useLogin, !KeychainProcess.isTesting else { return nil }
        var access: SecAccess?
        let status = SecAccessCreate("Curio" as CFString, nil, &access)
        guard status == errSecSuccess else {
            KeychainFailure.record(status)
            logger.error("Keychain ACL failed (\(KeychainFailure.describe(status), privacy: .public))")
            return nil
        }
        return access
    }

    private static func loginExtras() throws -> [String: Any] {
        var keychain: SecKeychain?
        let status = SecKeychainCopyDefault(&keychain)
        guard status == errSecSuccess, let keychain else {
            throw TokenStoreError.keychain(status == errSecSuccess ? errSecNotAvailable : status)
        }
        return [
            kSecUseKeychain as String: keychain,
            kSecMatchSearchList as String: [keychain]
        ]
    }

    private static func temporaryKeychain() throws -> TemporaryKeychain {
        if let temporary { return temporary }
        let opened = try TemporaryKeychain.open()
        temporary = opened
        return opened
    }

    private static let logger = Logger(subsystem: "com.curio.app", category: "KeychainScope")

    /// Moves items out of the password-on-disk keychain left by an earlier build, then
    /// deletes only that database and its secret file.
    private static func migrateLegacyFileKeychainIfNeeded() {
        lock.lock()
        let already = didMigrate
        didMigrate = true
        lock.unlock()
        guard !already else { return }
        LegacyFileKeychain.migrateAndRemove()
    }
}

enum KeychainProcess {
    static var isTesting: Bool {
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil || env["XCTestBundlePath"] != nil { return true }
        return ProcessInfo.processInfo.arguments.contains { $0.contains("XCTest") || $0.contains("xctest") }
    }
}

/// In-memory password. Never written beside the keychain file.
private final class TemporaryKeychain: @unchecked Sendable {
    let ref: SecKeychain
    private let password: String

    private init(ref: SecKeychain, password: String) {
        self.ref = ref
        self.password = password
    }

    static func open() throws -> TemporaryKeychain {
        // Test process only: an item that would need a prompt fails with a status instead of hanging.
        SecKeychainSetUserInteractionAllowed(false)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("curio-keychain-test-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("curio.keychain-db")
        let password = UUID().uuidString + UUID().uuidString
        var ref: SecKeychain?
        let status = password.withCString { ptr in
            SecKeychainCreate(url.path, UInt32(strlen(ptr)), ptr, false, nil, &ref)
        }
        guard status == errSecSuccess, let ref else {
            throw TokenStoreError.keychain(status == errSecSuccess ? errSecNotAvailable : status)
        }
        let unlocked = password.withCString { ptr in
            SecKeychainUnlock(ref, UInt32(strlen(ptr)), ptr, true)
        }
        guard unlocked == errSecSuccess else { throw TokenStoreError.keychain(unlocked) }
        // A new keychain locks itself after five idle minutes, and the next read would then wait on
        // a password prompt nobody can answer. A test run can outlast that, so never auto-lock.
        var settings = SecKeychainSettings(
            version: UInt32(SEC_KEYCHAIN_SETTINGS_VERS1),
            lockOnSleep: false,
            useLockInterval: false,
            lockInterval: UInt32(Int32.max)
        )
        let configured = SecKeychainSetSettings(ref, &settings)
        guard configured == errSecSuccess else { throw TokenStoreError.keychain(configured) }
        return TemporaryKeychain(ref: ref, password: password)
    }
}

enum LegacyFileKeychain {
    static let accounts = [
        "access_token_surface", "refresh_token_surface", "user_id", "user_username", "user_name",
        "hf_token_surface", "xai_key_surface", "mac_agent_token"
    ]

    static func migrateAndRemove() {
        guard let support = try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false
        ) else { return }
        migrate(directory: support.appendingPathComponent("CurioKeychain", isDirectory: true))
    }

    /// Copies Curio items out of a password-on-disk keychain, then deletes only the
    /// database and secret this app created. A sibling file in the same folder stays.
    static func migrate(directory: URL) {
        let database = directory.appendingPathComponent("curio.keychain-db")
        let secret = directory.appendingPathComponent("curio.keychain.secret")
        let fm = FileManager.default
        guard fm.fileExists(atPath: database.path) || fm.fileExists(atPath: secret.path) else { return }
        let copied: Bool
        if let password = try? String(contentsOf: secret, encoding: .utf8)
            .trimmingCharacters(in: .newlines),
           !password.isEmpty,
           fm.fileExists(atPath: database.path) {
            copied = copyItems(database: database, password: password)
        } else {
            copied = false
        }
        // A secret with no database is only the leftover password file. A database is
        // removed only after its items were copied, so a failed unlock can be retried.
        let databaseExists = fm.fileExists(atPath: database.path)
        guard copied || !databaseExists else { return }
        try? fm.removeItem(at: secret)
        if copied { try? fm.removeItem(at: database) }
        if let left = try? fm.contentsOfDirectory(atPath: directory.path), left.isEmpty {
            try? fm.removeItem(at: directory)
        }
    }

    private static func copyItems(database: URL, password: String) -> Bool {
        var source: SecKeychain?
        let opened = SecKeychainOpen(database.path, &source)
        guard opened == errSecSuccess, let source else { return false }
        let unlocked = password.withCString { ptr in
            SecKeychainUnlock(source, UInt32(strlen(ptr)), ptr, true)
        }
        guard unlocked == errSecSuccess else { return false }
        for account in accounts {
            var query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: TokenStore.defaultService,
                kSecAttrAccount as String: account,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
                kSecUseKeychain as String: source,
                kSecMatchSearchList as String: [source]
            ]
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            guard status == errSecSuccess, let data = item as? Data, let text = String(data: data, encoding: .utf8), !text.isEmpty else {
                continue
            }
            do {
                try TokenStore.writeAccount(account, text)
            } catch {
                return false
            }
        }
        return true
    }
}
#else
enum KeychainScope {
    static func extras() throws -> [String: Any] { [:] }
    static func adoptLoginFallback(after status: OSStatus) -> Bool { false }
}
#endif
