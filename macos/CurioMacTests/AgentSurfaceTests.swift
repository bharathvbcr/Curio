import Foundation
import SwiftData
import Synchronization
import Testing
@testable import Curio

/// Narrowing of the agent surface: research-card ids, the embedding-model flag, the id-list cap,
/// and the bound on a tool call that never returns.
@Suite struct AgentSurfaceTests {
    // MARK: research cards

    private func sampleCard(id: String) -> ResearchCard {
        let brief = ResearchBrief(answer: "a", claimBookmarkIds: [], caveats: "", readingList: [], citationURLs: [], tier: "saved")
        return ResearchCard(id: id, question: "q", brief: brief, createdAt: 1)
    }

    private func scratch() throws -> (root: URL, cards: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("surface-\(UUID().uuidString)", isDirectory: true)
        let cards = root.appendingPathComponent("cards", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (root, cards)
    }

    @Test func aMintedCardIdRoundTrips() async throws {
        let (root, cards) = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ResearchCardFileStore(directory: cards)
        let id = "research_\(UUID().uuidString)"
        try await store.save(sampleCard(id: id))
        let loaded = await store.load(id: id)
        #expect(loaded?.id == id)
    }

    @Test func idsThatEscapeTheCardDirectoryAreRefused() async throws {
        let (root, cards) = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ResearchCardFileStore(directory: cards)
        let planted = try JSONEncoder().encode(sampleCard(id: "research_planted"))
        try planted.write(to: root.appendingPathComponent("secret.json"))
        let uuid = UUID().uuidString
        let hostile = [
            "../secret", "..", "../../etc/passwd", "research_", "research_not-a-uuid",
            "research_\(uuid)/../../secret", "research_\(uuid).json", "research_\(uuid) ",
            "\(uuid)", "RESEARCH_\(uuid)", "", "research_\(uuid)\u{0}"
        ]
        for id in hostile {
            #expect(await store.load(id: id) == nil, "loaded \(id.debugDescription)")
        }
    }

    @Test func savingACardWithAHostileIdThrowsAndWritesNothing() async throws {
        let (root, cards) = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ResearchCardFileStore(directory: cards)
        await #expect(throws: (any Error).self) { try await store.save(sampleCard(id: "../escaped")) }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("escaped.json").path))
    }

    // MARK: embedding model flag

    @Test func theEmbeddingModelFlagIsReadOnEveryCall() throws {
        let installed = Mutex(false)
        let library = try repositoryLibrary(installed: { installed.withLock { $0 } })
        #expect(library.embeddingModelInstalled == false)
        installed.withLock { $0 = true }
        #expect(library.embeddingModelInstalled == true)
        installed.withLock { $0 = false }
        #expect(library.embeddingModelInstalled == false)
    }

    private func repositoryLibrary(installed: @escaping @Sendable () -> Bool) throws -> RepositoryAgentLibrary {
        let container = try ModelContainer(
            for: Schema([BookmarkModel.self, SpaceModel.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let tokens = TokenStore(service: "com.curio.agent-surface." + UUID().uuidString)
        let repository = BookmarkRepositoryImpl(
            api: IdleBookmarksAPI(),
            store: BookmarkStore(modelContainer: container),
            spaceStore: SpaceStore(modelContainer: container),
            tokenStore: tokens,
            firebaseSyncManager: NoOpBookmarkCloudMirror(),
            authApi: IdleAuthAPI()
        )
        return RepositoryAgentLibrary(
            repository: repository,
            spaceStore: SpaceStore(modelContainer: container),
            embedder: NoEmbedder(),
            embeddingModelInstalled: installed,
            tokenStore: tokens,
            keyConfigured: { false },
            writes: { false },
            cards: ResearchCardFileStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("surface-cards-\(UUID().uuidString)"))
        )
    }

    // MARK: id-list cap

    @Test func exportCitationsRefusesMoreIdsThanOneCallMayCarry() async throws {
        let api = ListenerRig.makeAPI(HardeningLibrary())
        func call(_ count: Int) async -> String {
            let ids = (0..<count).map { "\"id\($0)\"" }.joined(separator: ",")
            return await api.call(tool: "export_citations", argumentsJSON: "{\"ids\":[\(ids)]}")
        }
        let over = await call(AgentLimits.maxIdsPerCall + 1)
        #expect(over.contains("invalid_arguments"))
        let atCap = await call(AgentLimits.maxIdsPerCall)
        #expect(atCap.contains("\"ok\":true"))
        let everything = await api.call(tool: "export_citations", argumentsJSON: "{}")
        #expect(everything.contains("\"ok\":true"))
    }

    // MARK: a tool call that never returns

    @Test func aStalledToolCallGetsATimeoutReplyAndFreesItsSlot() async throws {
        let library = HardeningLibrary()
        library.stallSeconds = 30
        let rig = try ListenerRig(library: library, toolTimeout: 1)
        defer { rig.tearDown() }
        let started = ContinuousClock.now
        let reply = await ListenerRig.onThread { try? rig.call(tool: "library_overview") }
        let elapsed = ContinuousClock.now - started
        let text = try #require(reply)
        #expect(text.contains("app_unavailable"))
        #expect(text.contains("timeout"))
        // Writes are not cooperative, so the client must be told the call may still land.
        #expect(text.contains("may still complete"))
        #expect(elapsed < .seconds(8))
        for _ in 0..<50 where rig.listener.activeConnections > 0 {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(rig.listener.activeConnections == 0)
        #expect(rig.listener.auditLog.recent(limit: 10).contains {
            $0.tool == "library_overview" && $0.outcome == "timeout"
        })
    }

    @Test func liveResearchGetsItsLongerBudgetAndNothingElseDoes() {
        let budget = AgentSocketListener.budget
        #expect(budget("research_topic", 120, 280) == 280)
        #expect(budget("research_topic", 300, 280) == 300)
        #expect(budget("save_bookmark", 120, 280) == 120)
        #expect(budget(nil, 120, 280) == 120)
        #expect(AgentSocketListener.researchToolTimeout < 300)
    }

    @Test func aQuickToolCallIsUnaffectedByTheBound() async throws {
        let rig = try ListenerRig(library: HardeningLibrary(), toolTimeout: 5)
        defer { rig.tearDown() }
        let reply = await ListenerRig.onThread { try? rig.call(tool: "library_overview") }
        #expect(try #require(reply).contains("\"ok\":true"))
    }
}

private struct NoEmbedder: EmbeddingProvider {
    func embedDocument(_ bookmark: Bookmark) async -> [Float]? { nil }
    func embedQuery(_ query: String) async -> [Float]? { nil }
    func isOnDevice() -> Bool { false }
}

private struct IdleBookmarksAPI: XBookmarksApi {
    func getBookmarks(
        authHeader: String, userId: String, maxResults: Int, paginationToken: String?
    ) async throws -> BookmarksResponse {
        throw CancellationError()
    }
}

private struct IdleAuthAPI: XAuthApi {
    func exchangeToken(
        grantType: String, clientId: String, redirectUri: String, code: String, codeVerifier: String
    ) async throws -> TokenResponse { throw CancellationError() }

    func refreshToken(
        grantType: String, clientId: String, refreshToken: String
    ) async throws -> TokenResponse { throw CancellationError() }

    func getUserMe(authorization: String) async throws -> UserResponse { throw CancellationError() }
}
