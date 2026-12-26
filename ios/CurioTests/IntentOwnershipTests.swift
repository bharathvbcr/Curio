import Foundation
import SwiftData
import Testing
@testable import Curio

/// The App Intents surface must only read or write the SIGNED-IN user's bookmarks. Another account's
/// rows can share the local store and `getBookmarkById` looks up by id alone, so every intent and
/// entity query resolves bookmarks through `CurioIntentAccess` (signed-in gate + owner check).
///
/// The intents themselves take their dependencies through `@Dependency`, which only resolves inside
/// the App Intents runtime (a direct `perform()` traps), so the shared access layer they all call is
/// what is exercised here.
@Suite("IntentOwnership", .serialized)
struct IntentOwnershipTests {

    private struct Fixture {
        let store: BookmarkStore
        let repo: BookmarkRepositoryImpl
        let tokens: TokenStore
    }

    private func makeFixture(signedInAs userId: String?) async throws -> Fixture {
        let schema = Schema([BookmarkModel.self, SpaceModel.self])
        let container = try ModelContainer(
            for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let store = BookmarkStore(modelContainer: container)
        let spaces = SpaceStore(modelContainer: container)
        let tokens = TokenStore(service: "com.curio.intent-ownership." + UUID().uuidString)
        if let userId {
            try await tokens.saveTokens(accessToken: "acc", refreshToken: "ref", userId: userId)
        }
        let repo = BookmarkRepositoryImpl(
            api: IntentIdleBookmarksAPI(),
            store: store,
            spaceStore: spaces,
            tokenStore: tokens,
            firebaseSyncManager: NoOpBookmarkCloudMirror(),
            authApi: IntentIdleAuthAPI()
        )
        try await store.insertBookmarks([
            Bookmark(id: "mine", text: "my text", createdAt: 10, userId: "u1"),
            Bookmark(
                id: "theirs", text: "their private text", createdAt: 20, userId: "u2",
                sourceType: .ARXIV, sourceId: "2401.00001", sourceTitle: "Secret Paper",
                notes: "their note"
            ),
        ])
        return Fixture(store: store, repo: repo, tokens: tokens)
    }

    @Test("the repository alone is not an owner gate (why the access layer exists)")
    func repositoryLooksUpByIdAlone() async throws {
        let f = try await makeFixture(signedInAs: "u1")
        #expect(await f.repo.getBookmarkById(id: "theirs") != nil)
    }

    @Test("another account's bookmark answers exactly like a missing one")
    func foreignBookmarkIsNotFound() async throws {
        let f = try await makeFixture(signedInAs: "u1")
        let foreign = try await CurioIntentAccess.ownedBookmark(id: "theirs", repository: f.repo, tokenStore: f.tokens)
        #expect(foreign == nil)
        for id in ["nope", "", "   "] {
            let missing = try await CurioIntentAccess.ownedBookmark(id: id, repository: f.repo, tokenStore: f.tokens)
            #expect(missing == nil)
        }
        let mine = try await CurioIntentAccess.ownedBookmark(id: " mine ", repository: f.repo, tokenStore: f.tokens)
        #expect(mine?.id == "mine")
    }

    @Test("signed out: the gate throws notSignedIn before any lookup")
    func signedOutThrows() async throws {
        let f = try await makeFixture(signedInAs: nil)
        do {
            _ = try await CurioIntentAccess.ownedBookmark(id: "mine", repository: f.repo, tokenStore: f.tokens)
            Issue.record("expected the not-signed-in denial")
        } catch let error as CurioIntentError {
            guard case .notSignedIn = error else { Issue.record("expected notSignedIn, got \(error)"); return }
        }
        #expect(await CurioIntentAccess.ownedBookmarks(ids: ["mine"], repository: f.repo, tokenStore: f.tokens).isEmpty)
    }

    @Test("entity resolution returns only the signed-in user's bookmarks, in request order")
    func entityResolutionIsScoped() async throws {
        let f = try await makeFixture(signedInAs: "u1")
        let resolved = await CurioIntentAccess.ownedBookmarks(
            ids: ["theirs", "mine", "nope", "  "], repository: f.repo, tokenStore: f.tokens
        )
        #expect(resolved.map(\.id) == ["mine"])
    }

    @Test("addBookmark text: blank and oversized are rejected, trimmed text at the cap is accepted")
    func bookmarkTextLimits() throws {
        for bad in ["", "  \n ", String(repeating: "x", count: AgentLimits.maxBookmarkCharacters + 1)] {
            do {
                _ = try CurioIntentAccess.validatedBookmarkText(bad)
                Issue.record("expected invalidArgument for length \(bad.count)")
            } catch let error as CurioIntentError {
                guard case .invalidArgument = error else { Issue.record("wrong error \(error)"); continue }
            }
        }
        let atCap = String(repeating: "y", count: AgentLimits.maxBookmarkCharacters)
        #expect(try CurioIntentAccess.validatedBookmarkText("  \(atCap) \n").count == AgentLimits.maxBookmarkCharacters)
    }

    @Test("note: oversized is rejected, at the cap is accepted, blank is accepted (clears)")
    func noteLimits() throws {
        do {
            try CurioIntentAccess.validateNote(String(repeating: "n", count: AgentLimits.maxNoteCharacters + 1))
            Issue.record("expected invalidArgument")
        } catch let error as CurioIntentError {
            guard case .invalidArgument = error else { Issue.record("wrong error \(error)"); return }
        }
        try CurioIntentAccess.validateNote(String(repeating: "n", count: AgentLimits.maxNoteCharacters))
        try CurioIntentAccess.validateNote("   ")
        try CurioIntentAccess.validateNote("")
    }
}

private struct IntentIdleBookmarksAPI: XBookmarksApi {
    func getBookmarks(
        authHeader: String, userId: String, maxResults: Int, paginationToken: String?
    ) async throws -> BookmarksResponse { throw CancellationError() }
}

private struct IntentIdleAuthAPI: XAuthApi {
    func exchangeToken(
        grantType: String, clientId: String, redirectUri: String, code: String, codeVerifier: String
    ) async throws -> TokenResponse { throw CancellationError() }

    func refreshToken(
        grantType: String, clientId: String, refreshToken: String
    ) async throws -> TokenResponse { throw CancellationError() }

    func getUserMe(authorization: String) async throws -> UserResponse { throw CancellationError() }
}
