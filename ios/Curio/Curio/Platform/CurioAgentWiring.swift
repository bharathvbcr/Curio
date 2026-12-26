import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

actor ResearchCardFileStore {
    enum StoreError: Error, LocalizedError, Sendable, Equatable {
        case invalidIdentifier(String)

        var errorDescription: String? {
            switch self {
            case .invalidIdentifier:
                return "Invalid research card identifier"
            }
        }
    }

    private let directory: URL

    init(directory: URL) {
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// Ids are minted as `research_<UUID>`. Anything else, such as `../secret`, never names a file,
    /// because an id arrives from an agent through `curio://research/<id>`. Compared by UTF-8 bytes
    /// so a combining mark cannot ride along on an allowed character.
    nonisolated static func isValidId(_ id: String) -> Bool {
        let prefix = "research_"
        guard id.utf8.starts(with: prefix.utf8) else { return false }
        let tail = id.utf8.dropFirst(prefix.utf8.count)
        return tail.count == 36 && UUID(uuidString: String(decoding: tail, as: UTF8.self)) != nil
    }

    func save(_ card: ResearchCard) throws {
        guard let url = fileURL(for: card.id) else {
            throw StoreError.invalidIdentifier(card.id)
        }
        let data = try JSONEncoder().encode(card)
        try data.write(to: url, options: .atomic)
    }

    func load(id: String) -> ResearchCard? {
        guard let url = fileURL(for: id) else { return nil }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(ResearchCard.self, from: data)
    }

    /// Removes all saved research cards owned by `userId` (as well as legacy unowned cards whose
    /// `userId` is empty) so no residual cards remain on disk after logout.
    func deleteAll(forUser userId: String) {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ) else { return }
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let card = try? JSONDecoder().decode(ResearchCard.self, from: data) else { continue }
            if card.userId == userId || card.userId.isEmpty {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    private func fileURL(for id: String) -> URL? {
        guard Self.isValidId(id) else { return nil }
        let baseDirectory = directory.standardizedFileURL
        let candidate = baseDirectory
            .appendingPathComponent("\(id).json", isDirectory: false)
            .standardizedFileURL
        guard candidate.deletingLastPathComponent().path == baseDirectory.path else { return nil }
        if let type = (try? FileManager.default.attributesOfItem(atPath: candidate.path))?[.type] as? FileAttributeType,
           type == .typeSymbolicLink {
            return nil
        }
        let resolvedBase = baseDirectory.resolvingSymlinksInPath().standardizedFileURL
        let resolvedCandidate = candidate.resolvingSymlinksInPath().standardizedFileURL
        guard resolvedCandidate.deletingLastPathComponent().path == resolvedBase.path else { return nil }
        return resolvedCandidate
    }
}

struct CurioResearchSynthesizer: ResearchSynthesizer {
    let analyzer: XAiAnalyzer
    let availability: GenAiAvailability

    func brief(question: String, bookmarks: [Bookmark], privateMode: Bool, sources: [String]) async -> AgentToolResult {
        if privateMode {
            return await privateBrief(question: question, bookmarks: bookmarks)
        }
        let parts = Self.chatParts(question: question, bookmarks: bookmarks, sources: sources)
        let response = await analyzer.generateChatResponse(
            contextPrompt: parts.contextPrompt,
            systemInstruction: parts.systemInstruction,
            searchParameters: parts.searchParameters,
            reasoningEffort: nil
        )
        if response.text.hasPrefix("xAI API key is missing") {
            return .failure(.keyMissing)
        }
        let citationURLs = Self.mergedCitations(
            response.citations,
            bookmarks.compactMap { AgentLookup.citationURL($0) }
        )
        let brief = ResearchBrief(
            answer: response.text,
            claimBookmarkIds: bookmarks.map(\.id),
            caveats: "",
            readingList: bookmarks.compactMap { $0.title ?? $0.sourceTitle },
            citationURLs: citationURLs,
            tier: "grok"
        )
        return .success(brief.jsonText(), tier: brief.tier)
    }

    /// Live sources other than the library become xAI Live Search parameters.
    static func chatParts(question: String, bookmarks: [Bookmark], sources: [String]) -> ChatPromptBuilder.Parts {
        let live = AgentLookup.liveSources(sources)
        return ChatPromptBuilder.build(
            userQuery: question,
            contextItems: bookmarks,
            useLibrary: true,
            liveSourceApiTypes: live,
            liveLabels: live.joined(separator: ", ")
        )
    }

    static func mergedCitations(_ primary: [String], _ secondary: [String]) -> [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        for url in primary + secondary where !url.isEmpty && seen.insert(url).inserted {
            ordered.append(url)
        }
        return ordered
    }

    private func privateBrief(question: String, bookmarks: [Bookmark]) async -> AgentToolResult {
        #if canImport(FoundationModels)
        if availability.isNanoUsable() {
            let lines = bookmarks.map { bookmark in
                "- \(bookmark.id): \(bookmark.title ?? bookmark.sourceTitle ?? "Untitled") — \(bookmark.summary ?? String(bookmark.text.prefix(180)))"
            }.joined(separator: "\n")
            let instructions = """
            You are Curio's on-device research librarian. Answer only from the bookmarks listed. \
            Return a JSON object with keys answer, claimBookmarkIds, caveats, readingList. \
            claimBookmarkIds must be ids from the list. Do not invent ids.
            """
            let session = LanguageModelSession(instructions: instructions)
            do {
                let response = try await session.respond(to: "Question: \(question)\n\nBookmarks:\n\(lines)")
                let text = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
                if var brief = ResearchBrief(json: Self.jsonObject(in: text)) {
                    brief.tier = "apple-intelligence"
                    brief.citationURLs = bookmarks.compactMap { AgentLookup.citationURL($0) }
                    return .success(brief.jsonText(), tier: brief.tier)
                }
                let brief = ResearchBrief(
                    answer: text,
                    claimBookmarkIds: bookmarks.map(\.id),
                    caveats: "",
                    readingList: [],
                    citationURLs: bookmarks.compactMap { AgentLookup.citationURL($0) },
                    tier: "apple-intelligence"
                )
                return .success(brief.jsonText(), tier: brief.tier)
            } catch {
                return .failure(.modelUnavailable, payload: error.localizedDescription)
            }
        }
        #endif
        return .failure(.modelUnavailable)
    }

    private static func jsonObject(in text: String) -> String {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}") else { return text }
        return String(text[start...end])
    }
}

final class RepositoryAgentLibrary: AgentLibrary, @unchecked Sendable {
    private let repository: any BookmarkRepository
    private let spaceStore: SpaceStore
    private let embedder: any EmbeddingProvider
    private let modelInstalled: @Sendable () -> Bool
    private let tokenStore: TokenStore
    private let keyConfigured: @Sendable () -> Bool
    private let writes: @Sendable () async -> Bool
    private let cards: ResearchCardFileStore

    init(
        repository: any BookmarkRepository,
        spaceStore: SpaceStore,
        embedder: any EmbeddingProvider,
        embeddingModelInstalled: @escaping @Sendable () -> Bool,
        tokenStore: TokenStore,
        keyConfigured: @escaping @Sendable () -> Bool,
        writes: @escaping @Sendable () async -> Bool,
        cards: ResearchCardFileStore
    ) {
        self.repository = repository
        self.spaceStore = spaceStore
        self.embedder = embedder
        self.modelInstalled = embeddingModelInstalled
        self.tokenStore = tokenStore
        self.keyConfigured = keyConfigured
        self.writes = writes
        self.cards = cards
    }

    /// Read on every call: the model can be downloaded or deleted while the app runs.
    var embeddingModelInstalled: Bool { modelInstalled() }

    func currentUserId() async -> String? { await tokenStore.getUserId() }

    func allBookmarks(userId: String) async -> [Bookmark] {
        await repository.searchBookmarks(userId: userId, query: "")
    }

    func bookmark(id: String) async -> Bookmark? { await repository.getBookmarkById(id: id) }

    func embeddings(userId: String) async -> [(String, Data)] {
        await repository.getBookmarksWithEmbeddings(userId: userId)
    }

    func embedQuery(_ query: String) async -> [Float]? { await embedder.embedQuery(query) }

    func spaces(userId: String) async -> [Space] { await spaceStore.getSpaces(userId: userId) }

    func writesAllowed() async -> Bool { await writes() }

    func xaiConfigured() async -> Bool { keyConfigured() }

    func secrets() async -> [String] {
        var values: [String] = []
        if let key = await tokenStore.getXaiKey(), !key.isEmpty { values.append(key) }
        if let token = await tokenStore.getHuggingFaceToken(), !token.isEmpty { values.append(token) }
        if let access = await tokenStore.getAccessToken(), !access.isEmpty { values.append(access) }
        if let refresh = await tokenStore.getRefreshToken(), !refresh.isEmpty { values.append(refresh) }
        #if os(macOS)
        let agentToken = MacAgentPreferences.token()
        if !agentToken.isEmpty { values.append(agentToken) }
        #endif
        return values
    }

    func addBookmark(userId: String, text: String) async throws -> Bookmark {
        try await repository.addBookmark(userId: userId, text: text)
    }

    func updateNotes(id: String, notes: String?) async {
        await repository.updateNotes(id: id, notes: notes)
    }

    func setFavorite(id: String, isFavorite: Bool) async {
        await repository.setFavorite(id: id, isFavorite: isFavorite)
    }

    func assignToSpace(ids: [String], spaceId: String?) async {
        await repository.assignToSpace(ids: ids, spaceId: spaceId)
    }

    func setSavedForLater(id: String, isSavedForLater: Bool) async {
        await repository.setSavedForLater(id: id, isSavedForLater: isSavedForLater)
    }

    func saveResearch(_ card: ResearchCard) async throws { try await cards.save(card) }

    func researchCard(id: String) async -> ResearchCard? { await cards.load(id: id) }
}
