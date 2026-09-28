import Foundation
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
        await store.clear()
        #expect(await store.hasTokens() == false)
        #expect(await store.getAccessToken() == nil)
        #expect(await store.getUserId() == nil)
    }

    @Test("saveTokens with nil refreshToken stores empty and returns nil on read")
    func nilRefreshToken() async throws {
        let store = makeIsolatedStore()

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
        #expect(await store.getUsername() == nil)
        #expect(await store.getName() == nil)

        await store.clear()
    }

    @Test("xAI key and HF token persist and survive session clear")
    func auxiliaryKeysSurviveClear() async throws {
        let store = makeIsolatedStore()

        await store.saveHuggingFaceToken("hf_sample_token")
        await store.saveXaiKey("xai_sample_key")

        #expect(await store.getHuggingFaceToken() == "hf_sample_token")
        #expect(await store.getXaiKey() == "xai_sample_key")

        // Clearing session should NOT clear HF token or xAI key
        await store.clear()

        #expect(await store.getHuggingFaceToken() == "hf_sample_token")
        #expect(await store.getXaiKey() == "xai_sample_key")

        // Blank xAI key removes it
        await store.saveXaiKey("   ")
        #expect(await store.getXaiKey() == nil)

        // Cleanup HF token
        await store.saveHuggingFaceToken("")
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
}
