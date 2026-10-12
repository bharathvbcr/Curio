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
