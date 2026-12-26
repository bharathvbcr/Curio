import Combine
import Foundation
import Synchronization
import Testing
@testable import Curio

@Suite("TokenStore rotation and profile retention", .serialized)
struct TokenRotationTests {

    private func makeStore() -> TokenStore {
        TokenStore(service: "com.curio.app.tokens.rotation." + UUID().uuidString)
    }

    private func signedIn(_ store: TokenStore) async throws {
        try await store.saveTokens(
            accessToken: "acc-1", refreshToken: "ref-1", userId: "uid-1", username: "ada", name: "Ada L"
        )
    }

    // MARK: D13 — nil profile fields

    @Test func savingWithNilProfileLeavesStoredProfileAlone() async throws {
        let store = makeStore()
        try await signedIn(store)

        try await store.saveTokens(accessToken: "acc-2", refreshToken: "ref-2", userId: "uid-1")

        #expect(await store.getUsername() == "ada")
        #expect(await store.getName() == "Ada L")
        #expect(await store.getAccessToken() == "acc-2")
        try await store.clear()
    }

    @Test func nilProfileSaveDoesNotEmitProfileSubjects() async throws {
        let store = makeStore()
        try await signedIn(store)
        let usernames = Mutex<[String?]>([])
        let names = Mutex<[String?]>([])
        let subs = [
            store.usernamePublisher.sink { v in usernames.withLock { $0.append(v) } },
            store.namePublisher.sink { v in names.withLock { $0.append(v) } },
        ]
        defer { subs.forEach { $0.cancel() } }

        try await store.saveTokens(accessToken: "acc-2", refreshToken: "ref-2", userId: "uid-1")

        #expect(usernames.withLock { $0 } == ["ada"], "no nil must be published for an unwritten profile field")
        #expect(names.withLock { $0 } == ["Ada L"])
        try await store.clear()
    }

    @Test func providedProfileOverwritesAndEmits() async throws {
        let store = makeStore()
        try await signedIn(store)
        try await store.saveTokens(accessToken: "a", refreshToken: "r", userId: "uid-1", username: "grace", name: "Grace H")
        #expect(await store.getUsername() == "grace")
        #expect(await store.getName() == "Grace H")
        try await store.clear()
    }

    @Test func onlyClearRemovesTheProfile() async throws {
        let store = makeStore()
        try await signedIn(store)
        try await store.clear()
        #expect(await store.getUsername() == nil)
        #expect(await store.getName() == nil)
        #expect(await store.getUserId() == nil)
        #expect(await store.hasTokens() == false)
    }

    // MARK: D19 — blank user id

    @Test func blankUserIdIsRejectedAndWritesNothing() async {
        let store = makeStore()
        for blank in ["", "   ", "\n\t"] {
            await #expect(throws: TokenStoreError.self) {
                try await store.saveTokens(accessToken: "acc", refreshToken: "ref", userId: blank)
            }
        }
        #expect(await store.hasTokens() == false)
        #expect(await store.getUserId() == nil)
        #expect(await store.getRefreshToken() == nil)
    }

    @Test func blankUserIdDoesNotDisturbAnExistingSession() async throws {
        let store = makeStore()
        try await signedIn(store)
        await #expect(throws: TokenStoreError.self) {
            try await store.saveTokens(accessToken: "evil", refreshToken: "evil", userId: " ")
        }
        #expect(await store.getAccessToken() == "acc-1")
        #expect(await store.getUserId() == "uid-1")
        try await store.clear()
    }

    // MARK: D19 — rotateTokens compare-and-set

    @Test func rotateWritesNewTokensAndKeepsIdentity() async throws {
        let store = makeStore()
        try await signedIn(store)

        let wrote = try await store.rotateTokens(consumedRefresh: "ref-1", access: "acc-2", refresh: "ref-2")

        #expect(wrote)
        #expect(await store.getAccessToken() == "acc-2")
        #expect(await store.getRefreshToken() == "ref-2")
        #expect(await store.getUserId() == "uid-1")
        #expect(await store.getUsername() == "ada")
        #expect(await store.getName() == "Ada L")
        try await store.clear()
    }

    @Test func rotateWithoutANewRefreshKeepsTheConsumedOne() async throws {
        let store = makeStore()
        try await signedIn(store)
        let wrote = try await store.rotateTokens(consumedRefresh: "ref-1", access: "acc-2", refresh: nil)
        #expect(wrote)
        #expect(await store.getAccessToken() == "acc-2")
        #expect(await store.getRefreshToken() == "ref-1")
        try await store.clear()
    }

    @Test func rotateAfterClearIsANoOpAndDoesNotResurrectTheSession() async throws {
        let store = makeStore()
        try await signedIn(store)
        try await store.clear()

        let wrote = try await store.rotateTokens(consumedRefresh: "ref-1", access: "acc-2", refresh: "ref-2")

        #expect(wrote == false)
        #expect(await store.hasTokens() == false)
        #expect(await store.getAccessToken() == nil)
        #expect(await store.getRefreshToken() == nil)
        #expect(await store.getUserId() == nil)
    }

    @Test func rotateWithAStaleConsumedRefreshIsANoOp() async throws {
        let store = makeStore()
        try await signedIn(store)
        _ = try await store.rotateTokens(consumedRefresh: "ref-1", access: "acc-2", refresh: "ref-2")

        let wrote = try await store.rotateTokens(consumedRefresh: "ref-1", access: "acc-STALE", refresh: "ref-STALE")

        #expect(wrote == false)
        #expect(await store.getAccessToken() == "acc-2")
        #expect(await store.getRefreshToken() == "ref-2")
        try await store.clear()
    }

    @Test func rotateNeverBindsTokensToADifferentAccount() async throws {
        let store = makeStore()
        try await signedIn(store)
        // Account B signs in while a refresh for account A is still in flight.
        try await store.saveTokens(accessToken: "acc-B", refreshToken: "ref-B", userId: "uid-B", username: "bob", name: "Bob")

        let wrote = try await store.rotateTokens(consumedRefresh: "ref-1", access: "acc-A2", refresh: "ref-A2")

        #expect(wrote == false)
        #expect(await store.getAccessToken() == "acc-B")
        #expect(await store.getUserId() == "uid-B")
        try await store.clear()
    }

    @Test func rotateWithNoSessionAtAllIsANoOp() async throws {
        let store = makeStore()
        #expect(try await store.rotateTokens(consumedRefresh: "ref-1", access: "a", refresh: "r") == false)
        #expect(await store.hasTokens() == false)
    }

    @Test func blankConsumedRefreshNeverMatches() async throws {
        let store = makeStore()
        try await store.saveTokens(accessToken: "acc", refreshToken: nil, userId: "uid-1")
        // A session stored without a refresh token reads back as nil; "" must not CAS-match it.
        #expect(try await store.rotateTokens(consumedRefresh: "", access: "a", refresh: "r") == false)
        #expect(await store.getAccessToken() == "acc")
        try await store.clear()
    }

    @Test func concurrentRotationsConsumeTheRefreshExactlyOnce() async throws {
        let store = makeStore()
        try await signedIn(store)

        let wins = await withTaskGroup(of: Bool.self) { group in
            for i in 0..<20 {
                group.addTask {
                    (try? await store.rotateTokens(consumedRefresh: "ref-1", access: "acc-new-\(i)", refresh: "ref-new-\(i)")) ?? false
                }
            }
            var total = 0
            for await won in group where won { total += 1 }
            return total
        }

        #expect(wins == 1)
        try await store.clear()
    }
}
