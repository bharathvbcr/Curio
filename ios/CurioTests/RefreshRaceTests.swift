import Foundation
import Testing
@testable import Curio

/// The OAuth refresh runs for seconds between reading the stored refresh token and persisting the
/// result. A sign-out or account switch in that window must win: the late result is dropped.
@Suite("Token refresh vs sign-out / account switch", .serialized)
struct RefreshRaceTests {

    private actor Gate {
        private(set) var entered = false
        private var continuation: CheckedContinuation<Void, Never>?

        func wait() async {
            entered = true
            await withCheckedContinuation { continuation = $0 }
        }

        func release() {
            continuation?.resume()
            continuation = nil
        }
    }

    /// First page request answers 401; once refreshed the retry would answer an empty page.
    private struct ExpiredThenEmptyAPI: XBookmarksApi {
        let calls: CallCounter
        func getBookmarks(
            authHeader: String, userId: String, maxResults: Int, paginationToken: String?
        ) async throws -> BookmarksResponse {
            if await calls.next() == 1 { throw APIError.http(status: 401, headers: [:], body: Data()) }
            return BookmarksResponse(data: [], includes: nil, meta: nil)
        }
    }

    private actor CallCounter {
        private var count = 0
        func next() -> Int { count += 1; return count }
    }

    private struct GatedAuthAPI: XAuthApi {
        let gate: Gate
        func exchangeToken(
            grantType: String, clientId: String, redirectUri: String, code: String, codeVerifier: String
        ) async throws -> TokenResponse { throw CancellationError() }

        func refreshToken(
            grantType: String, clientId: String, refreshToken: String
        ) async throws -> TokenResponse {
            await gate.wait()
            return TokenResponse(accessToken: "acc-NEW", refreshToken: "ref-NEW", expiresIn: 7200, scope: nil)
        }

        func getUserMe(authorization: String) async throws -> UserResponse { throw CancellationError() }
    }

    @Test func signOutDuringRefreshIsNotResurrected() async throws {
        let gate = Gate()
        let fx = try RepoFixture(api: ExpiredThenEmptyAPI(calls: CallCounter()), authApi: GatedAuthAPI(gate: gate))
        try await fx.tokens.saveTokens(accessToken: "acc-A", refreshToken: "ref-A", userId: "uid-A", username: "a", name: "A")

        let sync = Task { try? await fx.repo.syncBookmarks(userId: "uid-A", fetchNextPage: false) }
        #expect(await waitUntil { await gate.entered }, "the refresh request must be in flight")

        try await fx.tokens.clear()
        await gate.release()
        _ = await sync.value

        #expect(await fx.tokens.hasTokens() == false)
        #expect(await fx.tokens.getAccessToken() == nil)
        #expect(await fx.tokens.getRefreshToken() == nil)
        #expect(await fx.tokens.getUserId() == nil)
    }

    @Test func accountSwitchDuringRefreshKeepsTheNewAccountsTokens() async throws {
        let gate = Gate()
        let fx = try RepoFixture(api: ExpiredThenEmptyAPI(calls: CallCounter()), authApi: GatedAuthAPI(gate: gate))
        try await fx.tokens.saveTokens(accessToken: "acc-A", refreshToken: "ref-A", userId: "uid-A", username: "a", name: "A")

        let sync = Task { try? await fx.repo.syncBookmarks(userId: "uid-A", fetchNextPage: false) }
        #expect(await waitUntil { await gate.entered })

        try await fx.tokens.saveTokens(accessToken: "acc-B", refreshToken: "ref-B", userId: "uid-B", username: "b", name: "B")
        await gate.release()
        _ = await sync.value

        #expect(await fx.tokens.getAccessToken() == "acc-B")
        #expect(await fx.tokens.getRefreshToken() == "ref-B")
        #expect(await fx.tokens.getUserId() == "uid-B")
        try await fx.tokens.clear()
    }

    @Test func undisturbedRefreshRotatesTokensAndKeepsTheProfile() async throws {
        let gate = Gate()
        let fx = try RepoFixture(api: ExpiredThenEmptyAPI(calls: CallCounter()), authApi: GatedAuthAPI(gate: gate))
        try await fx.tokens.saveTokens(accessToken: "acc-A", refreshToken: "ref-A", userId: "uid-A", username: "a", name: "A")

        let sync = Task { try? await fx.repo.syncBookmarks(userId: "uid-A", fetchNextPage: false) }
        #expect(await waitUntil { await gate.entered })
        await gate.release()
        _ = await sync.value

        #expect(await fx.tokens.getAccessToken() == "acc-NEW")
        #expect(await fx.tokens.getRefreshToken() == "ref-NEW")
        #expect(await fx.tokens.getUserId() == "uid-A")
        #expect(await fx.tokens.getUsername() == "a", "a background refresh must not erase the account handle")
        #expect(await fx.tokens.getName() == "A")
        try await fx.tokens.clear()
    }
}
