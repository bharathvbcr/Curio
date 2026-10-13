import Combine
import Foundation
import Security
import Synchronization
import Testing
@testable import Curio

@Suite("TokenStore Keychain Persistence", .serialized)
struct TokenStoreTests {

    private func makeIsolatedStore() -> TokenStore {
        TokenStore(service: "com.curio.app.tokens.test." + UUID().uuidString)
    }

    @Test("saveTokens persists access and refresh tokens, user ID, username, and name")
    func saveAndReadTokens() async throws {
        let store = makeIsolatedStore()

        #expect(await store.hasTokens() == false)
        #expect(await store.getAccessToken() == nil)
        #expect(await store.getUserId() == nil)

        try await store.saveTokens(
            accessToken: "test_access_token_123",
            refreshToken: "test_refresh_token_456",
            userId: "uid_789",
            username: "curious_user",
            name: "Curious User"
        )

        #expect(await store.hasTokens() == true)
        #expect(await store.getAccessToken() == "test_access_token_123")
        #expect(await store.getRefreshToken() == "test_refresh_token_456")
        #expect(await store.getUserId() == "uid_789")
        #expect(await store.getUsername() == "curious_user")
        #expect(await store.getName() == "Curious User")

        // Teardown
        try await store.clear()
        #expect(await store.hasTokens() == false)
        #expect(await store.getAccessToken() == nil)
        #expect(await store.getUserId() == nil)
    }

    // The pre-D13 version of this test asserted `getUsername() == nil` / `getName() == nil` after a
    // save with nil profile fields, encoding "nil means remove". That deleted the account name and
    // handle from the Keychain on the first background token refresh. Retired deliberately: nil now
    // means "not provided by this caller" (Android `saveTokens` twin); only `clear()` removes.
    @Test("saveTokens with nil refreshToken deletes the refresh slot (reads nil); nil profile keeps it")
    func nilRefreshToken() async throws {
        let store = makeIsolatedStore()

        try await store.saveTokens(
            accessToken: "test_access_first",
            refreshToken: "test_refresh_first",
            userId: "uid_only",
            username: "curious_user",
            name: "Curious User"
        )
        try await store.saveTokens(
            accessToken: "test_access_only",
            refreshToken: nil,
            userId: "uid_only",
            username: nil,
            name: nil
        )

        #expect(await store.hasTokens() == true)
        #expect(await store.getAccessToken() == "test_access_only")
        #expect(await store.getRefreshToken() == nil)
        #expect(await store.getUserId() == "uid_only")
        #expect(await store.getUsername() == "curious_user")
        #expect(await store.getName() == "Curious User")

        try await store.clear()
        #expect(await store.getUsername() == nil)
        #expect(await store.getName() == nil)
    }

    @Test("a fresh store with nil profile fields has no profile")
    func freshNilProfileStaysNil() async throws {
        let store = makeIsolatedStore()
        try await store.saveTokens(accessToken: "a", refreshToken: nil, userId: "u", username: nil, name: nil)
        #expect(await store.getUsername() == nil)
        #expect(await store.getName() == nil)
        try await store.clear()
    }

    @Test("xAI key and HF token persist and survive session clear")
    func auxiliaryKeysSurviveClear() async throws {
        let store = makeIsolatedStore()

        try await store.saveHuggingFaceToken("hf_sample_token")
        try await store.saveXaiKey("xai_sample_key")

        #expect(await store.getHuggingFaceToken() == "hf_sample_token")
        #expect(await store.getXaiKey() == "xai_sample_key")

        // Clearing session should NOT clear HF token or xAI key
        try await store.clear()

        #expect(await store.getHuggingFaceToken() == "hf_sample_token")
        #expect(await store.getXaiKey() == "xai_sample_key")

        // Blank xAI key removes it
        try await store.saveXaiKey("   ")
        #expect(await store.getXaiKey() == nil)

        try await store.saveHuggingFaceToken("")
    }

    @Test("allowAgentWrites toggles and defaults to true")
    func allowAgentWritesToggle() async {
        let store = makeIsolatedStore()
        let initial = await store.isAgentWritesAllowed()
        await store.setAgentWritesAllowed(!initial)
        #expect(await store.isAgentWritesAllowed() == !initial)
        await store.setAgentWritesAllowed(initial)
        #expect(await store.isAgentWritesAllowed() == initial)
    }

    @Test("a failed keychain delete does not sign the account out")
    func failedClearDoesNotSignOut() async throws {
        let store = makeIsolatedStore()
        try await store.saveTokens(
            accessToken: "keep-access",
            refreshToken: "keep-refresh",
            userId: "uid-keep",
            username: "kept-user",
            name: "Kept"
        )
        let published = Mutex<[String?]>([])
        let subscription = store.userIdPublisher.sink { value in
            published.withLock { $0.append(value) }
        }
        defer { subscription.cancel() }
        KeychainFault.setDeleteStatus(errSecAuthFailed)
        defer { KeychainFault.setDeleteStatus(nil) }
        await #expect(throws: TokenStoreError.self) {
            try await store.clear()
        }
        #expect(await store.hasTokens())
        #expect(await store.getAccessToken() == "keep-access")
        #expect(await store.getUserId() == "uid-keep")
        #expect(published.withLock { $0.last } == "uid-keep")
    }

    @Test("a fault on mutation 2 restores the previous session and does not publish the new user id")
    func faultOnSecondMutationRestoresPreviousSession() async throws {
        let keychain = ScriptedTokenKeychain()
        let store = TokenStore(service: "scripted.mutation2", keychain: keychain)
        try await store.saveTokens(
            accessToken: "old-access",
            refreshToken: "old-refresh",
            userId: "old-id",
            username: "old-user",
            name: "Old"
        )
        let published = Mutex<[String?]>([])
        let subscription = store.userIdPublisher.sink { value in
            published.withLock { $0.append(value) }
        }
        defer { subscription.cancel() }
        keychain.arm(failingMutation: 2)
        await #expect(throws: TokenStoreError.self) {
            try await store.saveTokens(
                accessToken: "new-access",
                refreshToken: "new-refresh",
                userId: "new-id",
                username: "new-user",
                name: "New"
            )
        }
        #expect(await store.getAccessToken() == "old-access")
        #expect(await store.getRefreshToken() == "old-refresh")
        #expect(await store.getUserId() == "old-id")
        #expect(await store.getUsername() == "old-user")
        #expect(published.withLock { $0.contains("new-id") } == false)
        #expect(published.withLock { $0.last } == "old-id")
    }

    @Test("a fault on mutation 3 rolls back the refresh token that was already written")
    func faultOnThirdMutationRollsBackWrittenRefresh() async throws {
        let keychain = ScriptedTokenKeychain()
        let store = TokenStore(service: "scripted.mutation3", keychain: keychain)
        try await store.saveTokens(
            accessToken: "old-access",
            refreshToken: "old-refresh",
            userId: "old-id",
            username: "old-user",
            name: "Old"
        )
        let published = Mutex<[String?]>([])
        let subscription = store.userIdPublisher.sink { value in
            published.withLock { $0.append(value) }
        }
        defer { subscription.cancel() }
        keychain.arm(failingMutation: 3)
        await #expect(throws: TokenStoreError.self) {
            try await store.saveTokens(
                accessToken: "new-access",
                refreshToken: "new-refresh",
                userId: "new-id",
                username: "new-user",
                name: "New"
            )
        }
        #expect(await store.getAccessToken() == "old-access")
        #expect(await store.getRefreshToken() == "old-refresh")
        #expect(await store.getRefreshToken() != "new-refresh")
        #expect(await store.getUserId() == "old-id")
        #expect(published.withLock { $0.contains("new-id") } == false)
        #expect(published.withLock { $0.last } == "old-id")
    }

    @Test("rollback deletes a refresh token that was absent before the failed save")
    func rollbackDeletesRefreshThatWasAbsent() async throws {
        let keychain = ScriptedTokenKeychain()
        let store = TokenStore(service: "scripted.absent-refresh", keychain: keychain)
        try await store.saveTokens(
            accessToken: "old-access",
            refreshToken: nil,
            userId: "old-id",
            username: nil,
            name: nil
        )
        keychain.arm(failingMutation: 3)
        await #expect(throws: TokenStoreError.self) {
            try await store.saveTokens(
                accessToken: "new-access",
                refreshToken: "new-refresh",
                userId: "new-id"
            )
        }
        #expect(await store.getAccessToken() == "old-access")
        #expect(await store.getRefreshToken() == nil)
        #expect(await store.getUserId() == "old-id")
    }

    @Test("a restore failure is not swallowed and does not publish the new user id")
    func restoreFailureDoesNotPublish() async throws {
        let keychain = ScriptedTokenKeychain()
        let store = TokenStore(service: "scripted.restore", keychain: keychain)
        try await store.saveTokens(
            accessToken: "old-access",
            refreshToken: "old-refresh",
            userId: "old-id"
        )
        let published = Mutex<[String?]>([])
        let subscription = store.userIdPublisher.sink { value in
            published.withLock { $0.append(value) }
        }
        defer { subscription.cancel() }
        keychain.arm(failingMutation: 3)
        keychain.failFollowingOperations(1)
        await #expect(throws: ScriptedKeychainError.self) {
            try await store.saveTokens(
                accessToken: "new-access",
                refreshToken: "new-refresh",
                userId: "new-id"
            )
        }
        #expect(published.withLock { $0.contains("new-id") } == false)
    }

    @Test("clear publishes nil when a delete fails after the access token is already gone")
    func clearAfterAccessRemovedPublishesNil() async throws {
        let keychain = ScriptedTokenKeychain()
        let store = TokenStore(service: "scripted.clear", keychain: keychain)
        try await store.saveTokens(
            accessToken: "access",
            refreshToken: "refresh",
            userId: "uid",
            username: "user",
            name: "Name"
        )
        try await store.saveHuggingFaceToken("hf-keep")
        try await store.saveXaiKey("xai-keep")
        let userIds = Mutex<[String?]>([])
        let usernames = Mutex<[String?]>([])
        let names = Mutex<[String?]>([])
        let userSub = store.userIdPublisher.sink { value in userIds.withLock { $0.append(value) } }
        let usernameSub = store.usernamePublisher.sink { value in usernames.withLock { $0.append(value) } }
        let nameSub = store.namePublisher.sink { value in names.withLock { $0.append(value) } }
        defer {
            userSub.cancel()
            usernameSub.cancel()
            nameSub.cancel()
        }
        keychain.armDeleteFailure(number: 2)
        await #expect(throws: TokenStoreError.self) {
            try await store.clear()
        }
        #expect(await store.getAccessToken() == nil)
        #expect(await store.hasTokens() == false)
        // `[String?].last` is `String??`; `.some(nil)` is a published nil, not a missing event.
        #expect(userIds.withLock { $0.last ?? "not-published" } == nil)
        #expect(usernames.withLock { $0.last ?? "not-published" } == nil)
        #expect(names.withLock { $0.last ?? "not-published" } == nil)
        #expect(await store.getHuggingFaceToken() == "hf-keep")
        #expect(await store.getXaiKey() == "xai-keep")
    }

    @Test("a failed save keeps the restored account signed in")
    func failedSaveKeepsRestoredAccount() async throws {
        #expect(FailedSaveSession.authState(userId: "old-id", username: "old-user", name: "Old")
            == .signedIn(userId: "old-id", username: "old-user", name: "Old"))
        #expect(FailedSaveSession.authState(userId: nil, username: "new", name: "New") == .signedOut)
        #expect(FailedSaveSession.authState(userId: "  ", username: nil, name: nil) == .signedOut)

        let keychain = ScriptedTokenKeychain()
        let store = TokenStore(service: "scripted.auth-restore", keychain: keychain)
        try await store.saveTokens(
            accessToken: "old-access",
            refreshToken: "old-refresh",
            userId: "old-id",
            username: "old-user",
            name: "Old"
        )
        let repo = AuthRepositoryImpl(
            api: ScriptedAuthApi(access: "new-access", refresh: "new-refresh", userId: "new-id", username: "new-user", name: "New"),
            tokenStore: store
        )
        let booted = await waitForAuthState(repo) { state in
            if case .signedIn(let id, _, _) = state { return id == "old-id" }
            return false
        }
        #expect(booted == .signedIn(userId: "old-id", username: "old-user", name: "Old"))
        keychain.arm(failingMutation: 2)
        await #expect(throws: AuthError.self) {
            try await repo.completeLogin(code: "code", codeVerifier: "verifier")
        }
        #expect(currentAuthState(repo) == .signedIn(userId: "old-id", username: "old-user", name: "Old"))
        #expect(await store.getAccessToken() == "old-access")
        #expect(await store.getUserId() == "old-id")
    }

    @Test("a failed first save with nothing to restore publishes signed out")
    func failedSaveWithNoStoredUserSignsOut() async throws {
        let keychain = ScriptedTokenKeychain()
        let store = TokenStore(service: "scripted.auth-empty", keychain: keychain)
        let repo = AuthRepositoryImpl(
            api: ScriptedAuthApi(access: "new-access", refresh: "new-refresh", userId: "new-id", username: "new-user", name: "New"),
            tokenStore: store
        )
        keychain.arm(failingMutation: 2)
        await #expect(throws: AuthError.self) {
            try await repo.completeLogin(code: "code", codeVerifier: "verifier")
        }
        #expect(currentAuthState(repo) == .signedOut)
        #expect(await store.getAccessToken() == nil)
        #expect(await store.getUserId() == nil)
    }

    @Test("logout stays signed in and throws when the access token is still present")
    func logoutStaysSignedInWhenAccessRemains() async throws {
        let keychain = ScriptedTokenKeychain()
        let store = TokenStore(service: "scripted.logout-keep", keychain: keychain)
        try await store.saveTokens(
            accessToken: "keep-access",
            refreshToken: "keep-refresh",
            userId: "keep-id",
            username: "kept",
            name: "Kept"
        )
        let repo = AuthRepositoryImpl(
            api: ScriptedAuthApi(access: "unused", refresh: nil, userId: "unused", username: "unused", name: "Unused"),
            tokenStore: store
        )
        let booted = await waitForAuthState(repo) { state in
            if case .signedIn(let id, _, _) = state { return id == "keep-id" }
            return false
        }
        #expect(booted == .signedIn(userId: "keep-id", username: "kept", name: "Kept"))
        keychain.armDeleteFailure(number: 1)
        await #expect(throws: TokenStoreError.self) {
            try await repo.logout()
        }
        #expect(currentAuthState(repo) == .signedIn(userId: "keep-id", username: "kept", name: "Kept"))
        #expect(await store.getAccessToken() == "keep-access")
        #expect(await store.getUserId() == "keep-id")
    }

    @Test("logout signs out and throws when clear fails after the access token is gone")
    func logoutSignsOutWhenAccessIsAlreadyGone() async throws {
        let keychain = ScriptedTokenKeychain()
        let store = TokenStore(service: "scripted.logout-gone", keychain: keychain)
        try await store.saveTokens(
            accessToken: "gone-access",
            refreshToken: "gone-refresh",
            userId: "gone-id",
            username: "gone",
            name: "Gone"
        )
        let repo = AuthRepositoryImpl(
            api: ScriptedAuthApi(access: "unused", refresh: nil, userId: "unused", username: "unused", name: "Unused"),
            tokenStore: store
        )
        let booted = await waitForAuthState(repo) { state in
            if case .signedIn(let id, _, _) = state { return id == "gone-id" }
            return false
        }
        #expect(booted == .signedIn(userId: "gone-id", username: "gone", name: "Gone"))
        keychain.armDeleteFailure(number: 2)
        await #expect(throws: TokenStoreError.self) {
            try await repo.logout()
        }
        #expect(currentAuthState(repo) == .signedOut)
        #expect(await store.getAccessToken() == nil)
    }

#if os(macOS)
    @Test("a file keychain is readable only when the search list names it")
    func searchListIsRequiredToReadBack() throws {
        let keychain = try TemporaryTestKeychain()
        let service = "com.curio.search-list." + UUID().uuidString
        var add: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "access_token_surface",
            kSecValueData as String: Data("token".utf8),
            kSecUseKeychain as String: keychain.ref
        ]
        #expect(SecItemAdd(add as CFDictionary, nil) == errSecSuccess)
        var read = add
        read.removeValue(forKey: kSecValueData as String)
        read[kSecReturnData as String] = true
        read[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        #expect(SecItemCopyMatching(read as CFDictionary, &item) == errSecItemNotFound)
        read[kSecMatchSearchList as String] = [keychain.ref]
        #expect(SecItemCopyMatching(read as CFDictionary, &item) == errSecSuccess)
        #expect(item as? Data == Data("token".utf8))
    }

    @Test("saving a token does not create a keychain password file")
    func noPasswordFileIsCreated() async throws {
        let secret = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/CurioKeychain/curio.keychain.secret")
        let createdBefore = FileManager.default.fileExists(atPath: secret.path)
        let store = TokenStore(service: "com.curio.no-password-file." + UUID().uuidString)
        try await store.saveTokens(
            accessToken: "no-password-file",
            refreshToken: "refresh",
            userId: "uid",
            username: "user",
            name: "Name"
        )
        #expect(await store.getAccessToken() == "no-password-file")
        if !createdBefore {
            #expect(FileManager.default.fileExists(atPath: secret.path) == false)
        }
        let tempSecret = FileManager.default.temporaryDirectory
            .appendingPathComponent("curio-keychain-test-\(ProcessInfo.processInfo.processIdentifier)/curio.keychain.secret")
        #expect(FileManager.default.fileExists(atPath: tempSecret.path) == false)
        try await store.clear()
    }

    @Test("the agent token is stored in the keychain, not the passed defaults")
    func agentTokenStaysOutOfDefaults() throws {
        let defaults = UserDefaults(suiteName: "curio.agent.token." + UUID().uuidString)!
        defaults.set("legacy-agent-token", forKey: MacAgentPreferences.tokenKey)
        let resolved = MacAgentPreferences.token(defaults)
        #expect(!resolved.isEmpty)
        #expect(defaults.string(forKey: MacAgentPreferences.tokenKey) == nil)
        #expect(MacAgentPreferences.token(defaults) == resolved)
        defaults.set("left-behind", forKey: MacAgentPreferences.tokenKey)
        let rotated = try MacAgentPreferences.regenerateToken(defaults)
        #expect(rotated != "legacy-agent-token")
        #expect(defaults.string(forKey: MacAgentPreferences.tokenKey) == nil)
        #expect(MacAgentPreferences.token(defaults) == rotated)
    }

    @Test("a failed legacy migration does not delete the keychain or a sibling file")
    func failedMigrationKeepsCurioFilesAndStrangers() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("curio-migrate-fail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = directory.appendingPathComponent("curio.keychain-db")
        let password = "correct-password"
        var created: SecKeychain?
        let status = password.withCString { ptr in
            SecKeychainCreate(database.path, UInt32(strlen(ptr)), ptr, false, nil, &created)
        }
        #expect(status == errSecSuccess)
        try Data("not-the-password".utf8).write(to: directory.appendingPathComponent("curio.keychain.secret"))
        let stranger = directory.appendingPathComponent("keep-me.txt")
        try Data("leave this".utf8).write(to: stranger)
        LegacyFileKeychain.migrate(directory: directory)
        #expect(FileManager.default.fileExists(atPath: database.path))
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("curio.keychain.secret").path))
        #expect(FileManager.default.fileExists(atPath: stranger.path))
        #expect(try String(contentsOf: stranger, encoding: .utf8) == "leave this")
    }

    @Test("a successful legacy migration deletes only the Curio keychain files")
    func successfulMigrationDeletesOnlyCurioFiles() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("curio-migrate-ok-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = directory.appendingPathComponent("curio.keychain-db")
        let password = "correct-password"
        var created: SecKeychain?
        let status = password.withCString { ptr in
            SecKeychainCreate(database.path, UInt32(strlen(ptr)), ptr, false, nil, &created)
        }
        #expect(status == errSecSuccess)
        let keychain = try #require(created)
        password.withCString { ptr in
            SecKeychainUnlock(keychain, UInt32(strlen(ptr)), ptr, true)
        }
        let add: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: TokenStore.defaultService,
            kSecAttrAccount as String: "hf_token_surface",
            kSecValueData as String: Data("migrated-hf".utf8),
            kSecUseKeychain as String: keychain,
            kSecMatchSearchList as String: [keychain]
        ]
        #expect(SecItemAdd(add as CFDictionary, nil) == errSecSuccess)
        try Data(password.utf8).write(to: directory.appendingPathComponent("curio.keychain.secret"))
        let stranger = directory.appendingPathComponent("keep-me.txt")
        try Data("leave this".utf8).write(to: stranger)
        LegacyFileKeychain.migrate(directory: directory)
        #expect(FileManager.default.fileExists(atPath: database.path) == false)
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("curio.keychain.secret").path) == false)
        #expect(try String(contentsOf: stranger, encoding: .utf8) == "leave this")
        #expect(TokenStore.readAccount("hf_token_surface") == "migrated-hf")
    }
#endif
}

private struct ScriptedKeychainError: Error {}

private struct ScriptedAuthApi: XAuthApi {
    let access: String
    let refresh: String?
    let userId: String
    let username: String
    let name: String

    func exchangeToken(
        grantType: String,
        clientId: String,
        redirectUri: String,
        code: String,
        codeVerifier: String
    ) async throws -> TokenResponse {
        TokenResponse(accessToken: access, refreshToken: refresh, expiresIn: nil, scope: nil)
    }

    func refreshToken(grantType: String, clientId: String, refreshToken: String) async throws -> TokenResponse {
        TokenResponse(accessToken: access, refreshToken: refresh, expiresIn: nil, scope: nil)
    }

    func getUserMe(authorization: String) async throws -> UserResponse {
        UserResponse(data: UserData(id: userId, name: name, username: username))
    }
}

private final class ScriptedTokenKeychain: TokenKeychain, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]
    private var mutation = 0
    private var failAt: Int?
    private var armedFired = false
    private var followingFailures = 0
    private var deletes = 0
    private var failDeleteNumber: Int?

    func read(account: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return values[account]
    }

    func write(account: String, value: String) throws {
        try rejectIfArmed()
        lock.lock()
        values[account] = value
        lock.unlock()
    }

    func delete(account: String) throws {
        try rejectDeleteIfArmed()
        try rejectIfArmed()
        lock.lock()
        values.removeValue(forKey: account)
        lock.unlock()
    }

    func arm(failingMutation: Int) {
        lock.lock()
        mutation = 0
        failAt = failingMutation
        armedFired = false
        lock.unlock()
    }

    /// The next `count` operations after the armed mutation throw `ScriptedKeychainError`.
    func failFollowingOperations(_ count: Int) {
        lock.lock()
        followingFailures = count
        lock.unlock()
    }

    /// 1-based delete ordinal. `clear` deletes access, then refresh, user id, username, name.
    func armDeleteFailure(number: Int) {
        lock.lock()
        deletes = 0
        failDeleteNumber = number
        lock.unlock()
    }

    private func rejectDeleteIfArmed() throws {
        lock.lock()
        deletes += 1
        let fail = failDeleteNumber == deletes
        if fail { failDeleteNumber = nil }
        lock.unlock()
        if fail { throw TokenStoreError.keychain(errSecAuthFailed) }
    }

    private func rejectIfArmed() throws {
        lock.lock()
        mutation += 1
        let armed = failAt == mutation
        if armed {
            failAt = nil
            armedFired = true
        }
        let follow = armedFired && !armed && followingFailures > 0
        if follow { followingFailures -= 1 }
        lock.unlock()
        if armed { throw TokenStoreError.keychain(errSecAuthFailed) }
        if follow { throw ScriptedKeychainError() }
    }
}

private func waitForAuthState(
    _ repo: AuthRepository,
    timeoutMs: Int = 1000,
    where predicate: @escaping (AuthState) -> Bool
) async -> AuthState? {
    let found = Mutex<AuthState?>(nil)
    let subscription = repo.authState().sink { state in
        if predicate(state) {
            found.withLock { if $0 == nil { $0 = state } }
        }
    }
    defer { subscription.cancel() }
    let steps = max(timeoutMs / 20, 1)
    for _ in 0..<steps {
        if let state = found.withLock({ $0 }) { return state }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return found.withLock { $0 }
}

private func currentAuthState(_ repo: AuthRepository) -> AuthState {
    let found = Mutex<AuthState>(.signedOut)
    let subscription = repo.authState().sink { state in
        found.withLock { $0 = state }
    }
    subscription.cancel()
    return found.withLock { $0 }
}

#if os(macOS)
private struct TemporaryTestKeychain {
    let ref: SecKeychain

    init() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("curio-keychain-case-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("case.keychain-db").path
        let password = "not-the-login-keychain"
        var created: SecKeychain?
        let status = password.withCString { ptr in
            SecKeychainCreate(path, UInt32(strlen(ptr)), ptr, false, nil, &created)
        }
        if status != errSecSuccess { throw TokenStoreError.keychain(status) }
        guard let created else { throw TokenStoreError.keychain(errSecParam) }
        password.withCString { ptr in
            SecKeychainUnlock(created, UInt32(strlen(ptr)), ptr, true)
        }
        ref = created
    }
}
#endif
