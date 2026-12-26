import Darwin
import Foundation
import Testing
@testable import Curio

private final class FakeAgentLibrary: AgentLibrary, @unchecked Sendable {
    var userId: String? = "user"
    var bookmarks: [Bookmark] = []
    var vectors: [(String, Data)] = []
    var queryVector: [Float]? = [1, 0]
    var modelInstalled = true
    var spacesList: [Space] = []
    var allowWrites = false
    var keyOn = false
    var secretValues: [String] = []
    var saved: [ResearchCard] = []
    var researchCardLookups = 0
    var added = 0

    func currentUserId() async -> String? { userId }
    func allBookmarks(userId: String) async -> [Bookmark] { bookmarks.filter { $0.userId == userId } }
    func bookmark(id: String) async -> Bookmark? { bookmarks.first { $0.id == id } }
    func embeddings(userId: String) async -> [(String, Data)] { vectors }
    func embedQuery(_ query: String) async -> [Float]? { queryVector }
    var embeddingModelInstalled: Bool { modelInstalled }
    func spaces(userId: String) async -> [Space] { spacesList }
    func writesAllowed() async -> Bool { allowWrites }
    func xaiConfigured() async -> Bool { keyOn }
    func secrets() async -> [String] { secretValues }
    func addBookmark(userId: String, text: String) async throws -> Bookmark {
        added += 1
        let bookmark = Bookmark(id: "manual_new", text: text, createdAt: 0, userId: userId)
        bookmarks.append(bookmark)
        return bookmark
    }
    func updateNotes(id: String, notes: String?) async {}
    func setFavorite(id: String, isFavorite: Bool) async {}
    func assignToSpace(ids: [String], spaceId: String?) async {}
    func saveResearch(_ card: ResearchCard) async throws { saved.append(card) }
    func researchCard(id: String) async -> ResearchCard? {
        researchCardLookups += 1
        return saved.first { $0.id == id }
    }
}

private struct ScriptedSynthesizer: ResearchSynthesizer {
    var briefToReturn: ResearchBrief
    func brief(question: String, bookmarks: [Bookmark], privateMode: Bool, sources: [String]) async -> AgentToolResult {
        .success(briefToReturn.jsonText(), tier: briefToReturn.tier)
    }
}

private final class RecordingTransport: AgentTransport, @unchecked Sendable {
    var calls = 0
    var lastTool = ""
    var lastArguments = ""
    func perform(tool: String, argumentsJSON: String) async -> String {
        calls += 1
        lastTool = tool
        lastArguments = argumentsJSON
        return AgentToolResult.success("{\"id\":\"ok\"}").jsonText()
    }
}

private final class RecordingSynthesizer: ResearchSynthesizer, @unchecked Sendable {
    var calls = 0
    var sources: [String] = []
    func brief(question: String, bookmarks: [Bookmark], privateMode: Bool, sources: [String]) async -> AgentToolResult {
        calls += 1
        self.sources = sources
        let brief = ResearchBrief(
            answer: "from the web",
            claimBookmarkIds: [],
            caveats: "",
            readingList: [],
            citationURLs: ["https://example.com"],
            tier: "grok"
        )
        return .success(brief.jsonText(), tier: brief.tier)
    }
}

@Suite("Curio agent API")
struct AgentAPITests {

    private func bookmark(_ id: String, text: String, tags: [String] = [], notes: String? = nil) -> Bookmark {
        Bookmark(id: id, text: text, createdAt: 1, userId: "user", title: id, tags: tags, notes: notes)
    }

    private func makeAPI(_ library: FakeAgentLibrary) -> LibraryAgentAPI {
        LibraryAgentAPI(
            library: library,
            synthesizer: ScriptedSynthesizer(briefToReturn: ResearchBrief(answer: "", claimBookmarkIds: [], caveats: "", readingList: [], citationURLs: [], tier: "")),
            privateContextBudget: 1_500
        )
    }

    private func toolReply(_ text: String) throws -> (ok: Bool, code: String, payload: String) {
        let object = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        return (
            ok: object["ok"] as? Bool ?? false,
            code: object["code"] as? String ?? "",
            payload: object["payload"] as? String ?? ""
        )
    }

    private func researchCard(id: String, answer: String, userId: String = "") -> ResearchCard {
        ResearchCard(
            id: id,
            question: "owned-question",
            brief: ResearchBrief(answer: answer, claimBookmarkIds: [], caveats: "", readingList: [], citationURLs: [], tier: "saved"),
            createdAt: 1,
            userId: userId
        )
    }

    private func sealedResearchCard(
        id: String,
        answer: String,
        question: String,
        briefToken: String,
        userId: String
    ) -> ResearchCard {
        ResearchCard(
            id: id,
            question: question,
            brief: ResearchBrief(
                answer: answer,
                claimBookmarkIds: [],
                caveats: briefToken,
                readingList: [briefToken],
                citationURLs: [],
                tier: "saved"
            ),
            createdAt: 1,
            userId: userId
        )
    }

    private func readResource(
        _ api: LibraryAgentAPI,
        uri: String
    ) async throws -> (ok: Bool, code: String, payload: String, raw: String) {
        let arguments = try JSONSerialization.data(withJSONObject: ["uri": uri])
        let json = try #require(String(data: arguments, encoding: .utf8))
        let raw = await api.call(tool: "read_resource", argumentsJSON: json)
        let reply = try toolReply(raw)
        return (reply.ok, reply.code, reply.payload, raw)
    }

    private func callSaveResearch(
        _ api: LibraryAgentAPI,
        fields: [String: Any]
    ) async throws -> (ok: Bool, code: String, payload: String, raw: String) {
        let arguments = try JSONSerialization.data(withJSONObject: fields)
        let json = try #require(String(data: arguments, encoding: .utf8))
        let raw = await api.call(tool: "save_research", argumentsJSON: json)
        let reply = try toolReply(raw)
        return (reply.ok, reply.code, reply.payload, raw)
    }

    private func expectSecretsAbsent(payload: String, raw: String, secrets: [String]) {
        for secret in secrets where secret.isEmpty == false {
            #expect(payload.contains(secret) == false)
            #expect(raw.contains(secret) == false)
        }
    }

    @Test("availability probe is injectable")
    func availabilityProbe() {
        let gate = GenAiAvailability(probe: { .AVAILABLE })
        #expect(gate.status() == .AVAILABLE)
        #expect(gate.isNanoUsable())
        let off = GenAiAvailability(probe: { .UNAVAILABLE })
        #expect(off.isNanoUsable() == false)
    }

    @Test("semantic search with no vectors is index_empty")
    func emptyIndex() async {
        let library = FakeAgentLibrary()
        library.bookmarks = [bookmark("a", text: "diffusion")]
        library.vectors = []
        let api = LibraryAgentAPI(library: library, synthesizer: ScriptedSynthesizer(briefToReturn: ResearchBrief(answer: "", claimBookmarkIds: [], caveats: "", readingList: [], citationURLs: [], tier: "")), privateContextBudget: 1_500)
        let result = await api.semantic(query: "diffusion", limit: 5, anchorId: nil)
        #expect(result.ok == false)
        #expect(result.code == AgentFailure.indexEmpty.rawValue)
    }

    @Test("keyword search matches tags and notes")
    func keywordTags() async {
        let library = FakeAgentLibrary()
        library.bookmarks = [bookmark("a", text: "unrelated", tags: ["RLHF"], notes: nil)]
        let api = LibraryAgentAPI(library: library, synthesizer: ScriptedSynthesizer(briefToReturn: ResearchBrief(answer: "", claimBookmarkIds: [], caveats: "", readingList: [], citationURLs: [], tier: "")), privateContextBudget: 1_500)
        let result = await api.search(query: "rlhf", limit: 10)
        #expect(result.payload.contains("\"a\""))
    }

    @Test("private research rejects a claim id that was not retrieved")
    func citationGuard() async {
        let library = FakeAgentLibrary()
        library.bookmarks = [bookmark("a", text: "diffusion models")]
        library.vectors = [("a", VectorSearch.floatArrayToData([1, 0]))]
        library.queryVector = [1, 0]
        let brief = ResearchBrief(answer: "see nope", claimBookmarkIds: ["a", "nope"], caveats: "", readingList: [], citationURLs: [], tier: "test")
        let api = LibraryAgentAPI(library: library, synthesizer: ScriptedSynthesizer(briefToReturn: brief), privateContextBudget: 1_500)
        let result = await api.research(question: "diffusion", privateMode: true, sources: [], limit: 5)
        #expect(result.code == AgentFailure.citationRejected.rawValue)
        #expect(result.payload.contains("nope"))
    }

    @Test("private research reports context_exceeded with the bookmark ids")
    func contextBudget() async {
        let library = FakeAgentLibrary()
        library.bookmarks = [bookmark("a", text: String(repeating: "word ", count: 400))]
        library.vectors = [("a", VectorSearch.floatArrayToData([1, 0]))]
        library.queryVector = [1, 0]
        let api = LibraryAgentAPI(library: library, synthesizer: ScriptedSynthesizer(briefToReturn: ResearchBrief(answer: "x", claimBookmarkIds: ["a"], caveats: "", readingList: [], citationURLs: [], tier: "t")), privateContextBudget: 5)
        let result = await api.research(question: "word", privateMode: true, sources: [], limit: 5)
        #expect(result.code == AgentFailure.contextExceeded.rawValue)
        #expect(result.payload.contains("a"))
    }

    @Test("write tools fail while the write switch is off")
    func writesOff() async {
        let library = FakeAgentLibrary()
        library.allowWrites = false
        let api = LibraryAgentAPI(library: library, synthesizer: ScriptedSynthesizer(briefToReturn: ResearchBrief(answer: "", claimBookmarkIds: [], caveats: "", readingList: [], citationURLs: [], tier: "")), privateContextBudget: 1_500)
        let result = await api.call(tool: "save_bookmark", argumentsJSON: "{\"text\":\"hello\"}")
        #expect(result.contains("writes_disabled"))
        #expect(library.added == 0)
    }

    @Test("redactor strips a key that leaked into a tool payload")
    func redactsSecrets() async {
        let library = FakeAgentLibrary()
        library.secretValues = ["sk-test-secret-value"]
        library.bookmarks = [bookmark("a", text: "the key is sk-test-secret-value")]
        let api = LibraryAgentAPI(library: library, synthesizer: ScriptedSynthesizer(briefToReturn: ResearchBrief(answer: "", claimBookmarkIds: [], caveats: "", readingList: [], citationURLs: [], tier: "")), privateContextBudget: 1_500)
        let result = await api.call(tool: "get_bookmark", argumentsJSON: "{\"id\":\"a\"}")
        #expect(result.contains("[redacted]"))
        #expect(!result.contains("sk-test-secret-value"))
    }

    @Test("a refused token never reaches the transport")
    func refusedToken() async {
        let transport = RecordingTransport()
        let dispatcher = MCPDispatcher(gate: { false }, transport: transport)
        let line = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"search_bookmarks","arguments":{"query":"a"}}}"#
        let response = await dispatcher.handle(line)
        #expect(transport.calls == 0)
        #expect(response?.contains("bad_token") == true)
    }

    @Test("initialize and an admitted tools/call complete")
    func mcpRoundTrip() async {
        let transport = RecordingTransport()
        let dispatcher = MCPDispatcher(gate: { true }, transport: transport)
        let initLine = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#
        let initialized = await dispatcher.handle(initLine)
        #expect(initialized?.contains("2025-11-25") == true)
        let call = #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"search_bookmarks","arguments":{"query":"a"}}}"#
        let response = await dispatcher.handle(call)
        #expect(transport.calls == 1)
        #expect(response?.contains("\"isError\":false") == true || response?.contains("\"isError\": false") == true)
    }

    @Test("mac agent access defaults off and enabling mints a token")
    func macAccessDefault() throws {
        let defaults = UserDefaults(suiteName: "curio.agent.tests.\(UUID().uuidString)")!
        #expect(MacAgentPreferences.accessEnabled(defaults) == false)
        #expect(MacAgentPreferences.writesAllowed(defaults) == false)
        let token = try MacAgentPreferences.enableAccess(defaults)
        #expect(MacAgentPreferences.accessEnabled(defaults))
        #expect(AgentRequestGate.admit(presented: token, expected: token, accessEnabled: true))
        #expect(AgentRequestGate.admit(presented: "nope", expected: token, accessEnabled: true) == false)
        #expect(AgentRequestGate.admit(presented: token, expected: token, accessEnabled: false) == false)
        #expect(AgentRequestGate.admit(presented: "short", expected: token, accessEnabled: true) == false)
        #expect(AgentRequestGate.admit(presented: "", expected: token, accessEnabled: true) == false)
    }

    @Test("private research still requires the embedding index")
    func privateRequiresIndex() async {
        let library = FakeAgentLibrary()
        library.modelInstalled = false
        let api = LibraryAgentAPI(library: library, synthesizer: ScriptedSynthesizer(briefToReturn: ResearchBrief(answer: "", claimBookmarkIds: [], caveats: "", readingList: [], citationURLs: [], tier: "")), privateContextBudget: 1_500)
        let result = await api.research(question: "diffusion", privateMode: true, sources: [], limit: 5)
        #expect(result.code == AgentFailure.embeddingModelMissing.rawValue)
    }

    @Test("private mode rejects a live source before searching")
    func privateRejectsWeb() async {
        let library = FakeAgentLibrary()
        library.modelInstalled = false
        let api = LibraryAgentAPI(library: library, synthesizer: ScriptedSynthesizer(briefToReturn: ResearchBrief(answer: "", claimBookmarkIds: [], caveats: "", readingList: [], citationURLs: [], tier: "")), privateContextBudget: 1_500)
        let result = await api.research(question: "diffusion", privateMode: true, sources: ["web"], limit: 5)
        #expect(result.code == AgentFailure.privateMode.rawValue)
    }

    @Test("live web research proceeds when the embedding index is missing")
    func liveWithoutIndex() async {
        let library = FakeAgentLibrary()
        library.modelInstalled = false
        library.keyOn = true
        let synth = RecordingSynthesizer()
        let api = LibraryAgentAPI(library: library, synthesizer: synth, privateContextBudget: 1_500, liveAllowed: { true })
        let result = await api.research(question: "diffusion", privateMode: false, sources: ["web"], limit: 5)
        #expect(synth.calls == 1)
        #expect(synth.sources == ["web"])
        #expect(result.code != AgentFailure.embeddingModelMissing.rawValue)
        #expect(result.ok)
    }

    @Test("live web research stays off until the Mac switch is on")
    func liveBlockedWhenSwitchOff() async {
        let library = FakeAgentLibrary()
        library.modelInstalled = true
        library.keyOn = true
        library.vectors = [("a", VectorSearch.floatArrayToData([1, 0]))]
        library.queryVector = [1, 0]
        library.bookmarks = [bookmark("a", text: "diffusion models")]
        let synth = RecordingSynthesizer()
        let api = LibraryAgentAPI(library: library, synthesizer: synth, privateContextBudget: 1_500, liveAllowed: { false })
        let result = await api.research(question: "diffusion", privateMode: false, sources: ["web"], limit: 5)
        #expect(synth.calls == 0)
        #expect(result.code == AgentFailure.privateMode.rawValue)
        #expect(result.payload.contains("live_research_disabled"))
    }

    @Test("live web research reports a missing xAI key instead of an empty index")
    func liveReportsMissingKey() async {
        let library = FakeAgentLibrary()
        library.modelInstalled = true
        library.vectors = []
        library.keyOn = false
        let synth = RecordingSynthesizer()
        let api = LibraryAgentAPI(library: library, synthesizer: synth, privateContextBudget: 1_500, liveAllowed: { true })
        let result = await api.research(question: "diffusion", privateMode: false, sources: ["web"], limit: 5)
        #expect(synth.calls == 0)
        #expect(result.code == AgentFailure.keyMissing.rawValue)
    }

    @Test("resource uris that contain quotes stay valid JSON")
    func quotedResourceURI() async throws {
        let transport = RecordingTransport()
        let dispatcher = MCPDispatcher(gate: { true }, transport: transport)
        let uri = "curio://bookmark/a\"b"
        let message: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 3,
            "method": "resources/read",
            "params": ["uri": uri]
        ]
        let line = String(data: try JSONSerialization.data(withJSONObject: message), encoding: .utf8)!
        _ = await dispatcher.handle(line)
        let data = try #require(transport.lastArguments.data(using: .utf8))
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["uri"] as? String == uri)
    }

    @Test("tool errors that contain quotes stay valid JSON")
    func errorContentEscapes() throws {
        let content = MCPCatalog.errorContent(code: "bad_token", detail: "say \"hi\"")
        let text = try #require((content["content"] as? [[String: Any]])?.first?["text"] as? String)
        let object = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(object["ok"] as? Bool == false)
        #expect(object["code"] as? String == "bad_token")
        #expect(object["payload"] as? String == "say \"hi\"")
    }

    @Test("advertised prompts are not an unknown tool")
    func promptTool() async {
        let library = FakeAgentLibrary()
        let api = LibraryAgentAPI(library: library, synthesizer: ScriptedSynthesizer(briefToReturn: ResearchBrief(answer: "", claimBookmarkIds: [], caveats: "", readingList: [], citationURLs: [], tier: "")), privateContextBudget: 1_500)
        let result = await api.call(tool: "get_prompt", argumentsJSON: "{\"name\":\"research-brief\"}")
        #expect(result.contains("unknown_tool") == false)
        #expect(result.contains("research"))
    }

    @Test("saved research cards are scoped to the signed-in user")
    func researchCardOwnership() async throws {
        let library = FakeAgentLibrary()
        library.userId = "userA"
        library.allowWrites = true
        let api = LibraryAgentAPI(
            library: library,
            synthesizer: ScriptedSynthesizer(briefToReturn: ResearchBrief(answer: "", claimBookmarkIds: [], caveats: "", readingList: [], citationURLs: [], tier: "")),
            privateContextBudget: 1_500
        )
        let saved = await api.call(
            tool: "save_research",
            argumentsJSON: #"{"question":"Private Brief","answer":"Secret synthesis","ids":["b1"]}"#
        )
        #expect(saved.contains("\"ok\":true") || saved.contains("\"ok\": true"))
        let card = try #require(library.saved.first)
        #expect(card.userId == "userA")

        let ownRead = await api.call(
            tool: "read_resource",
            argumentsJSON: "{\"uri\":\"curio://research/\(card.id)\"}"
        )
        #expect(ownRead.contains("\"ok\":true") || ownRead.contains("\"ok\": true"))
        #expect(ownRead.contains("Secret synthesis"))

        library.userId = "userB"
        let crossUserRead = await api.call(
            tool: "read_resource",
            argumentsJSON: "{\"uri\":\"curio://research/\(card.id)\"}"
        )
        #expect(crossUserRead.contains(AgentFailure.notFound.rawValue))
        #expect(!crossUserRead.contains("Secret synthesis"))

        library.userId = nil
        let signedOutRead = await api.call(
            tool: "read_resource",
            argumentsJSON: "{\"uri\":\"curio://research/\(card.id)\"}"
        )
        #expect(signedOutRead.contains(AgentFailure.notSignedIn.rawValue))
        #expect(!signedOutRead.contains("Secret synthesis"))

        // Legacy saved JSON without userId decodes safely with an empty userId and is never exposed.
        library.userId = "userA"
        let legacyJSON = #"{"id":"research_11111111-1111-4111-8111-1111111111e1","question":"Legacy?","brief":{"answer":"Old answer","claimBookmarkIds":[],"caveats":"","readingList":[],"citationURLs":[],"tier":"saved"},"createdAt":1}"#
        let legacyCard = try JSONDecoder().decode(ResearchCard.self, from: Data(legacyJSON.utf8))
        #expect(legacyCard.userId == "")
        library.saved.append(legacyCard)
        let legacyRead = await api.call(
            tool: "read_resource",
            argumentsJSON: #"{"uri":"curio://research/research_11111111-1111-4111-8111-1111111111e1"}"#
        )
        #expect(legacyRead.contains(AgentFailure.notFound.rawValue))
        #expect(!legacyRead.contains("Old answer"))
    }

    @Test("research card file store wipes outgoing user cards and legacy unowned cards")
    func researchCardStoreDeleteForUser() async throws {
        let dir = URL(fileURLWithPath: "/tmp/curio-cards-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ResearchCardFileStore(directory: dir)
        let briefA = ResearchBrief(answer: "Body A", claimBookmarkIds: [], caveats: "", readingList: [], citationURLs: [], tier: "saved")
        let briefB = ResearchBrief(answer: "Body B", claimBookmarkIds: [], caveats: "", readingList: [], citationURLs: [], tier: "saved")
        let briefL = ResearchBrief(answer: "Legacy", claimBookmarkIds: [], caveats: "", readingList: [], citationURLs: [], tier: "saved")
        let idA = "research_\(UUID().uuidString)"
        let idB = "research_\(UUID().uuidString)"
        let idLegacy = "research_\(UUID().uuidString)"
        let cardA = ResearchCard(id: idA, question: "A", brief: briefA, createdAt: 1, userId: "userA")
        let cardB = ResearchCard(id: idB, question: "B", brief: briefB, createdAt: 2, userId: "userB")
        let legacy = ResearchCard(id: idLegacy, question: "L", brief: briefL, createdAt: 3)
        try await store.save(cardA)
        try await store.save(cardB)
        try await store.save(legacy)

        await store.deleteAll(forUser: "userA")
        #expect(await store.load(id: idA) == nil)
        #expect(await store.load(id: idLegacy) == nil)
        #expect(await store.load(id: idB)?.brief.answer == "Body B")
        #expect(await store.load(id: "../\(idB)") == nil)
    }

    @Test("research card store saves and loads valid identifiers")
    func researchCardStoreRoundTrip() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("curio-cards-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = ResearchCardFileStore(directory: root)
        let card = ResearchCard(
            id: "research_\(UUID().uuidString)",
            question: "What are diffusion models?",
            brief: ResearchBrief(
                answer: "Generative models.",
                claimBookmarkIds: ["a"],
                caveats: "",
                readingList: ["Paper A"],
                citationURLs: ["https://example.com/a"],
                tier: "saved"
            ),
            createdAt: 1_700_000_000_000
        )

        try await store.save(card)
        let loaded = await store.load(id: card.id)
        #expect(loaded == card)
    }

    @Test("research card store rejects path traversal, invalid ids, and symlinks")
    func researchCardStoreRejectsTraversal() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("curio-cards-sec-\(UUID().uuidString)", isDirectory: true)
        let cardsDir = root.appendingPathComponent("research-cards", isDirectory: true)
        let nestedDir = cardsDir.appendingPathComponent("sub", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        let brief = ResearchBrief(answer: "secret", claimBookmarkIds: [], caveats: "", readingList: [], citationURLs: [], tier: "saved")
        let decoyCard = ResearchCard(id: "other", question: "q", brief: brief, createdAt: 1)
        let decoyData = try JSONEncoder().encode(decoyCard)
        let outsideFile = root.appendingPathComponent("other.json")
        try decoyData.write(to: outsideFile)
        try decoyData.write(to: nestedDir.appendingPathComponent("card.json"))

        let symlinkFile = cardsDir.appendingPathComponent("research_link.json")
        try FileManager.default.createSymbolicLink(at: symlinkFile, withDestinationURL: outsideFile)

        let store = ResearchCardFileStore(directory: cardsDir)

        for invalidID in ["../other", "sub/card", "..\\other", "", ".", "..", "%2e%2e%2fother", "research_link"] {
            #expect(await store.load(id: invalidID) == nil)
        }

        for invalidID in ["../escape", "sub/escape", "..\\escape", "", ".", "..", "%2e%2e%2fescape", "research_link"] {
            let badCard = ResearchCard(id: invalidID, question: "q", brief: brief, createdAt: 2)
            await #expect(throws: ResearchCardFileStore.StoreError.self) {
                try await store.save(badCard)
            }
        }

        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("escape.json").path) == false)
        #expect(FileManager.default.fileExists(atPath: nestedDir.appendingPathComponent("escape.json").path) == false)
        #expect(try Data(contentsOf: outsideFile) == decoyData)
    }

    @Test("read_resource rejects malformed research uris before hitting storage")
    func readResourceRejectsMalformedResearchURI() async throws {
        let library = FakeAgentLibrary()
        let brief = ResearchBrief(answer: "grounded", claimBookmarkIds: [], caveats: "", readingList: [], citationURLs: [], tier: "saved")
        let validCard = ResearchCard(id: "research_\(UUID().uuidString)", question: "q", brief: brief, createdAt: 1, userId: "user")
        library.saved = [validCard]
        let api = LibraryAgentAPI(
            library: library,
            synthesizer: ScriptedSynthesizer(briefToReturn: brief),
            privateContextBudget: 1_500
        )

        for uri in [
            "curio://research/",
            "curio://research/../other",
            "curio://research/sub/card",
            "curio://research/..\\other",
            "curio://research/%2e%2e%2fother"
        ] {
            let argsData = try JSONSerialization.data(withJSONObject: ["uri": uri])
            let argsJSON = try #require(String(data: argsData, encoding: .utf8))
            let raw = await api.call(tool: "read_resource", argumentsJSON: argsJSON)
            let object = try #require(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
            #expect(object["ok"] as? Bool == false)
            #expect(object["code"] as? String == AgentFailure.notFound.rawValue)
        }
        #expect(library.researchCardLookups == 0)

        let validArgsData = try JSONSerialization.data(withJSONObject: ["uri": "curio://research/\(validCard.id)"])
        let validArgsJSON = try #require(String(data: validArgsData, encoding: .utf8))
        let validRaw = await api.call(tool: "read_resource", argumentsJSON: validArgsJSON)
        let validObject = try #require(JSONSerialization.jsonObject(with: Data(validRaw.utf8)) as? [String: Any])
        #expect(validObject["ok"] as? Bool == true)
        #expect((validObject["payload"] as? String)?.contains(validCard.id) == true)
        #expect(library.researchCardLookups == 1)
    }

    @Test("live sources turn on xAI web search")
    func liveSourcesEnableSearch() {
        let on = CurioResearchSynthesizer.chatParts(question: "diffusion", bookmarks: [], sources: ["library", "web"])
        #expect(on.searchParameters != nil)
        let off = CurioResearchSynthesizer.chatParts(question: "diffusion", bookmarks: [], sources: ["library"])
        #expect(off.searchParameters == nil)
        #expect(CurioResearchSynthesizer.mergedCitations(["https://a.test"], ["https://a.test", "https://b.test"]) == ["https://a.test", "https://b.test"])
    }

    @Test("mcp configuration points at whichever embedded helper exists")
    func helperPath() throws {
        let root = URL(fileURLWithPath: "/tmp/cb-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let resources = root.appendingPathComponent("Contents/Resources", isDirectory: true)
        let macos = root.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let resourceBinary = resources.appendingPathComponent("curio-mcp")
        try Data([0x00]).write(to: resourceBinary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: resourceBinary.path)
        let found = try #require(MacAgentInstall.helperURL(bundleURL: root))
        #expect(found.path == resourceBinary.path)

        try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
        let macosBinary = macos.appendingPathComponent("curio-mcp")
        try Data([0x00]).write(to: macosBinary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: macosBinary.path)
        let preferred = try #require(MacAgentInstall.helperURL(bundleURL: root))
        #expect(preferred.path == macosBinary.path)

        let snippet = MacAgentInstall.configuration(bundleURL: root, token: "tok\"en")
        let object = try #require(JSONSerialization.jsonObject(with: Data(snippet.utf8)) as? [String: Any])
        let servers = try #require(object["mcpServers"] as? [String: Any])
        let curio = try #require(servers["curio"] as? [String: Any])
        #expect(curio["command"] as? String == macosBinary.path)
        let env = try #require(curio["env"] as? [String: Any])
        #expect(env["CURIO_AGENT_TOKEN"] as? String == "tok\"en")
    }

    @Test("signed-out read of a research card is not signed in")
    func signedOutResearchRead() async throws {
        let library = FakeAgentLibrary()
        library.userId = nil
        library.allowWrites = true
        let id = "research_11111111-1111-1111-1111-111111111111"
        library.saved = [researchCard(id: id, answer: "owned-answer-token", userId: "account-a")]
        let api = makeAPI(library)
        let reply = try toolReply(await api.call(tool: "read_resource", argumentsJSON: "{\"uri\":\"curio://research/\(id)\"}"))
        #expect(reply.ok == false)
        #expect(reply.code == AgentFailure.notSignedIn.rawValue)
        #expect(reply.payload.contains("owned-answer-token") == false)
        let save = try toolReply(await api.call(tool: "save_research", argumentsJSON: "{\"question\":\"q\",\"answer\":\"should-not-save\",\"ids\":[]}"))
        #expect(save.ok == false)
        #expect(save.code == AgentFailure.notSignedIn.rawValue)
        #expect(library.saved.count == 1)
        #expect(library.saved.contains { $0.brief.answer == "should-not-save" } == false)
    }

    @Test("a research card is visible only to the account that saved it")
    func researchCardIsAccountScoped() async throws {
        let library = FakeAgentLibrary()
        library.userId = "account-a"
        library.allowWrites = true
        let api = makeAPI(library)
        let saved = try toolReply(await api.call(tool: "save_research", argumentsJSON: "{\"question\":\"owned-question\",\"answer\":\"owned-answer-token\",\"ids\":[]}"))
        #expect(saved.ok)
        let card = try #require(JSONSerialization.jsonObject(with: Data(saved.payload.utf8)) as? [String: Any])
        let id = try #require(card["id"] as? String)
        #expect(card["userId"] as? String == "account-a")
        #expect(library.saved.count == 1)
        #expect(library.saved.first?.userId == "account-a")

        let owner = try toolReply(await api.call(tool: "read_resource", argumentsJSON: "{\"uri\":\"curio://research/\(id)\"}"))
        #expect(owner.ok)
        #expect(owner.payload.contains("owned-answer-token"))

        library.userId = "account-b"
        let other = try toolReply(await api.call(tool: "read_resource", argumentsJSON: "{\"uri\":\"curio://research/\(id)\"}"))
        #expect(other.ok == false)
        #expect(other.code == AgentFailure.notFound.rawValue)
        #expect(other.payload == "not_found")
        #expect(other.payload.contains("owned-answer-token") == false)
        #expect(library.saved.count == 1)
    }

    @Test("a research card with no owner is not returned")
    func legacyResearchCardIsHidden() async throws {
        let library = FakeAgentLibrary()
        library.userId = "account-a"
        let id = "research_22222222-2222-2222-2222-222222222222"
        library.saved = [researchCard(id: id, answer: "legacy-answer-token", userId: "")]
        let api = makeAPI(library)
        let reply = try toolReply(await api.call(tool: "read_resource", argumentsJSON: "{\"uri\":\"curio://research/\(id)\"}"))
        #expect(reply.ok == false)
        #expect(reply.code == AgentFailure.notFound.rawValue)
        #expect(reply.payload == "not_found")
        #expect(reply.payload.contains("legacy-answer-token") == false)
        #expect(library.saved.count == 1)
    }

    @Test("a research card file without userId decodes as unowned")
    func legacyResearchCardJSON() throws {
        let json = """
        {"id":"research_x","question":"q","createdAt":1,"brief":{"answer":"legacy-answer-token","caveats":"","citationURLs":[],"claimBookmarkIds":[],"readingList":[],"tier":"saved"}}
        """
        let card = try JSONDecoder().decode(ResearchCard.self, from: Data(json.utf8))
        #expect(card.userId == "")
        #expect(card.question == "q")
        #expect(card.brief.answer == "legacy-answer-token")
        let again = try JSONDecoder().decode(ResearchCard.self, from: JSONEncoder().encode(card))
        #expect(again == card)
    }

    @Test("get_bookmark rejects another account and a signed-out caller")
    func bookmarkOwnerGate() async throws {
        let library = FakeAgentLibrary()
        library.bookmarks = [bookmark("a", text: "secret-bookmark-body")]
        let api = makeAPI(library)

        library.userId = "other"
        let other = try toolReply(await api.call(tool: "get_bookmark", argumentsJSON: "{\"id\":\"a\"}"))
        #expect(other.ok == false)
        #expect(other.code == AgentFailure.notFound.rawValue)
        #expect(other.payload == "not_found")
        #expect(other.payload.contains("secret-bookmark-body") == false)

        library.userId = nil
        let signedOut = try toolReply(await api.call(tool: "get_bookmark", argumentsJSON: "{\"id\":\"a\"}"))
        #expect(signedOut.ok == false)
        #expect(signedOut.code == AgentFailure.notSignedIn.rawValue)
        #expect(signedOut.payload.contains("secret-bookmark-body") == false)
    }

    @Test("signed-out research read hides the card and leaves it stored")
    func signedOutResearchReadHidesBody() async throws {
        let library = FakeAgentLibrary()
        library.userId = nil
        library.allowWrites = true
        let id = "research_11111111-1111-4111-8111-111111111101"
        let answer = "signedout-answer-token"
        let question = "signedout-question-token"
        let brief = "signedout-brief-token"
        let card = sealedResearchCard(id: id, answer: answer, question: question, briefToken: brief, userId: "account-a")
        library.saved = [card]
        let api = makeAPI(library)
        let reply = try await readResource(api, uri: "curio://research/\(id)")
        #expect(reply.ok == false)
        #expect(reply.code == AgentFailure.notSignedIn.rawValue)
        expectSecretsAbsent(payload: reply.payload, raw: reply.raw, secrets: [answer, question, brief, id])
        #expect(library.saved.count == 1)
        #expect(await library.researchCard(id: id) == card)
    }

    @Test("cross-account and missing research ids share one not-found result")
    func crossAccountResearchMatchesMissingId() async throws {
        let library = FakeAgentLibrary()
        library.userId = "account-b"
        let id = "research_11111111-1111-4111-8111-111111111102"
        let missing = "research_11111111-1111-4111-8111-111111111103"
        let answer = "cross-account-answer-token"
        let question = "cross-account-question-token"
        let brief = "cross-account-brief-token"
        let card = sealedResearchCard(id: id, answer: answer, question: question, briefToken: brief, userId: "account-a")
        library.saved = [card]
        let api = makeAPI(library)
        let other = try await readResource(api, uri: "curio://research/\(id)")
        let absent = try await readResource(api, uri: "curio://research/\(missing)")
        #expect(other.ok == false)
        #expect(absent.ok == false)
        #expect(other.code == AgentFailure.notFound.rawValue)
        #expect(absent.code == other.code)
        #expect(other.payload == "not_found")
        #expect(absent.payload == other.payload)
        expectSecretsAbsent(payload: other.payload, raw: other.raw, secrets: [answer, question, brief])
        expectSecretsAbsent(payload: absent.payload, raw: absent.raw, secrets: [answer, question, brief])
        #expect(library.saved.count == 1)
        #expect(await library.researchCard(id: id) == card)
        #expect(await library.researchCard(id: missing) == nil)
    }

    @Test("blank, null, missing, and numeric userId values are not owners")
    func unownedUserIdFormsStayUnreadable() async throws {
        let library = FakeAgentLibrary()
        library.userId = "account-a"
        let api = makeAPI(library)
        let forms: [(id: String, userId: Any?)] = [
            ("research_11111111-1111-4111-8111-111111111104", ""),
            ("research_11111111-1111-4111-8111-111111111105", NSNull()),
            ("research_11111111-1111-4111-8111-111111111106", nil)
        ]
        for form in forms {
            let answer = "unowned-answer-\(form.id.suffix(4))"
            let question = "unowned-question-\(form.id.suffix(4))"
            let brief = "unowned-brief-\(form.id.suffix(4))"
            var object: [String: Any] = [
                "id": form.id,
                "question": question,
                "createdAt": 1,
                "brief": [
                    "answer": answer,
                    "claimBookmarkIds": [String](),
                    "caveats": brief,
                    "readingList": [brief],
                    "citationURLs": [String](),
                    "tier": "saved"
                ] as [String: Any]
            ]
            if let userId = form.userId {
                object["userId"] = userId
            }
            let data = try JSONSerialization.data(withJSONObject: object)
            let card = try JSONDecoder().decode(ResearchCard.self, from: data)
            #expect(card.userId == "")
            library.saved = [card]
            let reply = try await readResource(api, uri: "curio://research/\(form.id)")
            #expect(reply.ok == false)
            #expect(reply.code == AgentFailure.notFound.rawValue)
            #expect(reply.payload == "not_found")
            expectSecretsAbsent(payload: reply.payload, raw: reply.raw, secrets: [answer, question, brief])
            #expect(library.saved.count == 1)
            #expect(await library.researchCard(id: form.id) == card)
        }

        let numericId = "research_11111111-1111-4111-8111-111111111107"
        let numericAnswer = "numeric-userid-answer-token"
        let numericQuestion = "numeric-userid-question-token"
        let numericBrief = "numeric-userid-brief-token"
        let numeric = try JSONSerialization.data(withJSONObject: [
            "id": numericId,
            "question": numericQuestion,
            "createdAt": 1,
            "userId": 42,
            "brief": [
                "answer": numericAnswer,
                "claimBookmarkIds": [String](),
                "caveats": numericBrief,
                "readingList": [numericBrief],
                "citationURLs": [String](),
                "tier": "saved"
            ] as [String: Any]
        ])
        do {
            let card = try JSONDecoder().decode(ResearchCard.self, from: numeric)
            #expect(card.userId.isEmpty)
            library.userId = "42"
            library.saved = [card]
            let reply = try await readResource(api, uri: "curio://research/\(numericId)")
            #expect(reply.ok == false)
            #expect(reply.code == AgentFailure.notFound.rawValue)
            #expect(reply.payload == "not_found")
            expectSecretsAbsent(payload: reply.payload, raw: reply.raw, secrets: [numericAnswer, numericQuestion, numericBrief])
            #expect(await library.researchCard(id: numericId) == card)
        } catch {
            #expect(error is DecodingError)
            #expect(await library.researchCard(id: numericId) == nil)
        }

        let stringId = "research_11111111-1111-4111-8111-111111111108"
        let stringAnswer = "string-userid-42-answer-token"
        let stringCard = sealedResearchCard(
            id: stringId,
            answer: stringAnswer,
            question: "string-userid-42-question",
            briefToken: "string-userid-42-brief",
            userId: "42"
        )
        library.userId = "42"
        library.saved = [stringCard]
        let ownedNumber = try await readResource(api, uri: "curio://research/\(stringId)")
        #expect(ownedNumber.ok)
        #expect(ownedNumber.payload.contains(stringAnswer))
    }

    @Test("research ownership is an exact user id match")
    func researchOwnerMatchIsExact() async throws {
        let library = FakeAgentLibrary()
        let owner = "account-a"
        let id = "research_11111111-1111-4111-8111-111111111109"
        let answer = "exact-owner-answer-token"
        let question = "exact-owner-question-token"
        let brief = "exact-owner-brief-token"
        let card = sealedResearchCard(id: id, answer: answer, question: question, briefToken: brief, userId: owner)
        library.saved = [card]
        library.userId = owner
        let api = makeAPI(library)
        let allowed = try await readResource(api, uri: "curio://research/\(id)")
        #expect(allowed.ok)
        #expect(allowed.payload.contains(answer))

        let cyrillic = "\u{0430}ccount-a"
        #expect(cyrillic.unicodeScalars.first == Unicode.Scalar(0x0430))
        #expect(cyrillic != owner)
        let variants = ["Account-A", "account-a ", " account-a", cyrillic, "   "]
        for (offset, variant) in variants.enumerated() {
            #expect(variant != owner)
            library.userId = variant
            let denied = try await readResource(api, uri: "curio://research/\(id)")
            #expect(denied.ok == false)
            #expect(denied.code == AgentFailure.notFound.rawValue)
            #expect(denied.payload == "not_found")
            expectSecretsAbsent(payload: denied.payload, raw: denied.raw, secrets: [answer, question, brief])
            #expect(await library.researchCard(id: id) == card)

            let variantId = "research_11111111-1111-4111-8111-11111111111\(offset)"
            let variantAnswer = "exact-variant-answer-\(offset)"
            let variantQuestion = "exact-variant-question-\(offset)"
            let variantBrief = "exact-variant-brief-\(offset)"
            let variantCard = sealedResearchCard(
                id: variantId,
                answer: variantAnswer,
                question: variantQuestion,
                briefToken: variantBrief,
                userId: variant
            )
            library.saved.append(variantCard)
            library.userId = owner
            let cross = try await readResource(api, uri: "curio://research/\(variantId)")
            #expect(cross.ok == false)
            #expect(cross.code == AgentFailure.notFound.rawValue)
            #expect(cross.payload == "not_found")
            expectSecretsAbsent(payload: cross.payload, raw: cross.raw, secrets: [variantAnswer, variantQuestion, variantBrief])
            #expect(await library.researchCard(id: variantId) == variantCard)
        }
        #expect(await library.researchCard(id: id) == card)
    }

    @Test("save_research stamps the signed-in user and ignores a userId argument")
    func saveResearchIgnoresCallerUserId() async throws {
        let library = FakeAgentLibrary()
        library.allowWrites = true
        let victimId = "research_11111111-1111-4111-8111-111111111115"
        let victimAnswer = "victim-stored-answer-token"
        let victim = sealedResearchCard(
            id: victimId,
            answer: victimAnswer,
            question: "victim-stored-question",
            briefToken: "victim-stored-brief",
            userId: "victim"
        )
        library.saved = [victim]
        library.userId = "attacker"
        let api = makeAPI(library)
        let saved = try await callSaveResearch(api, fields: [
            "question": "attacker-question-token",
            "answer": "attacker-answer-token",
            "ids": [String](),
            "userId": "victim",
            "id": victimId
        ])
        #expect(saved.ok)
        let body = try #require(JSONSerialization.jsonObject(with: Data(saved.payload.utf8)) as? [String: Any])
        #expect(body["userId"] as? String == "attacker")
        #expect(body["id"] as? String != victimId)
        #expect(saved.payload.contains(victimAnswer) == false)
        #expect(library.saved.count == 2)
        #expect(await library.researchCard(id: victimId) == victim)
        let created = try #require(library.saved.first { $0.id != victimId })
        #expect(created.userId == "attacker")
        #expect(created.userId != "victim")
        #expect(created.brief.answer == "attacker-answer-token")

        library.userId = nil
        let before = library.saved
        let refused = try await callSaveResearch(api, fields: [
            "question": "signedout-save-question",
            "answer": "signedout-save-answer-token",
            "ids": [String](),
            "userId": "victim"
        ])
        #expect(refused.ok == false)
        #expect(refused.code == AgentFailure.notSignedIn.rawValue)
        #expect(refused.payload.contains("signedout-save-answer-token") == false)
        #expect(library.saved.count == before.count)
        #expect(library.saved.contains { $0.brief.answer == "signedout-save-answer-token" } == false)
        #expect(await library.researchCard(id: victimId) == victim)
    }

    @Test("research uri edges do not reveal another account's card")
    func researchURIEdgesDoNotRevealForeignCards() async throws {
        let library = FakeAgentLibrary()
        let owner = "account-a"
        let other = "account-b"
        let id = "research_11111111-1111-4111-8111-111111111116"
        let answer = "uri-edge-answer-token"
        let question = "uri-edge-question-token"
        let brief = "uri-edge-brief-token"
        let card = sealedResearchCard(id: id, answer: answer, question: question, briefToken: brief, userId: owner)
        let unicodeId = "λ-書籍"
        let unicodeAnswer = "uri-unicode-answer-token"
        let unicodeQuestion = "uri-unicode-question-token"
        let unicodeBrief = "uri-unicode-brief-token"
        let unicodeCard = sealedResearchCard(
            id: unicodeId,
            answer: unicodeAnswer,
            question: unicodeQuestion,
            briefToken: unicodeBrief,
            userId: owner
        )
        let percentId = "pct%2Fadv-11111111-1111-4111-8111-11111111111c"
        let percentAnswer = "uri-percent-answer-token"
        let percentQuestion = "uri-percent-question-token"
        let percentBrief = "uri-percent-brief-token"
        let percentCard = sealedResearchCard(
            id: percentId,
            answer: percentAnswer,
            question: percentQuestion,
            briefToken: percentBrief,
            userId: owner
        )
        library.saved = [card, unicodeCard, percentCard]
        let api = makeAPI(library)
        let secrets = [answer, question, brief, unicodeAnswer, unicodeQuestion, unicodeBrief, percentAnswer, percentQuestion, percentBrief]

        library.userId = owner
        let owned = try await readResource(api, uri: "curio://research/\(id)")
        #expect(owned.ok)
        #expect(owned.payload.contains(answer))
        // Ids that are not `research_<UUID>` are refused before storage, even for the owner.
        let lookups = library.researchCardLookups
        for uri in ["curio://research/\(unicodeId)", "curio://research/\(percentId)"] {
            let malformed = try await readResource(api, uri: uri)
            #expect(malformed.ok == false)
            #expect(malformed.code == AgentFailure.notFound.rawValue)
            #expect(malformed.payload == "not_found")
            expectSecretsAbsent(payload: malformed.payload, raw: malformed.raw, secrets: secrets)
        }
        #expect(library.researchCardLookups == lookups)

        let encodedUnicode = "curio://research/%CE%BB-%E6%9B%B8%E7%B1%8D"
        let encodedUnicodeFull = "curio://research/%CE%BB%2D%E6%9B%B8%E7%B1%8D"
        let edges = [
            "curio://research/",
            "curio://research/\(id)?x=1",
            "curio://research/\(id)#frag",
            "curio://research/\(id)/extra",
            "curio://research/\(id.replacingOccurrences(of: "_", with: "%5F"))",
            encodedUnicode,
            encodedUnicodeFull
        ]
        for principal in [owner, other] {
            library.userId = principal
            for uri in edges {
                let reply = try await readResource(api, uri: uri)
                #expect(reply.ok == false)
                #expect(reply.code == AgentFailure.notFound.rawValue)
                #expect(reply.payload == "not_found")
                expectSecretsAbsent(payload: reply.payload, raw: reply.raw, secrets: secrets)
            }
        }

        library.userId = other
        for uri in ["curio://research/\(id)", "curio://research/\(unicodeId)", "curio://research/\(percentId)"] {
            let reply = try await readResource(api, uri: uri)
            #expect(reply.ok == false)
            #expect(reply.code == AgentFailure.notFound.rawValue)
            #expect(reply.payload == "not_found")
            expectSecretsAbsent(payload: reply.payload, raw: reply.raw, secrets: secrets)
        }

        let nonPrefix = [
            "curio://research",
            "curio://bookmark/\(id)",
            "curio://bookmark/\(unicodeId)",
            "curio://bookmark/\(percentId)"
        ]
        for principal in [owner, other] {
            library.userId = principal
            for uri in nonPrefix {
                let reply = try await readResource(api, uri: uri)
                #expect(reply.ok == false)
                expectSecretsAbsent(payload: reply.payload, raw: reply.raw, secrets: secrets)
            }
        }

        #expect(library.saved.count == 3)
        #expect(await library.researchCard(id: id) == card)
        #expect(await library.researchCard(id: unicodeId) == unicodeCard)
        #expect(await library.researchCard(id: percentId) == percentCard)
        library.userId = owner
        let still = try await readResource(api, uri: "curio://research/\(id)")
        #expect(still.ok)
        #expect(still.payload.contains(answer))
    }

    @Test("research failures omit the answer and the owner read keeps it")
    func researchFailurePayloadsOmitAnswer() async throws {
        let library = FakeAgentLibrary()
        let id = "research_11111111-1111-4111-8111-111111111118"
        let answer = "failure-payload-answer-token"
        let question = "failure-payload-question-token"
        let brief = "failure-payload-brief-token"
        let card = sealedResearchCard(id: id, answer: answer, question: question, briefToken: brief, userId: "account-a")
        library.saved = [card]
        let api = makeAPI(library)

        library.userId = "account-a"
        let owner = try await readResource(api, uri: "curio://research/\(id)")
        #expect(owner.ok)
        #expect(owner.payload.contains(answer))
        #expect(owner.payload.contains(question))
        #expect(owner.payload.contains(brief))

        library.userId = "account-b"
        let missing = try await readResource(api, uri: "curio://research/\(id)")
        #expect(missing.ok == false)
        #expect(missing.code == AgentFailure.notFound.rawValue)
        #expect(missing.payload == "not_found")
        expectSecretsAbsent(payload: missing.payload, raw: missing.raw, secrets: [answer, question, brief])

        library.userId = nil
        let signedOut = try await readResource(api, uri: "curio://research/\(id)")
        #expect(signedOut.ok == false)
        #expect(signedOut.code == AgentFailure.notSignedIn.rawValue)
        expectSecretsAbsent(payload: signedOut.payload, raw: signedOut.raw, secrets: [answer, question, brief])
        #expect(await library.researchCard(id: id) == card)
    }

    @Test("a later account does not observe an earlier account's research answer")
    func sequentialAccountFlipHidesResearchAnswer() async throws {
        // FakeAgentLibrary.userId is an unsynchronized plain var, so the flip waits for the prior read.
        let library = FakeAgentLibrary()
        let id = "research_11111111-1111-4111-8111-111111111119"
        let answer = "flip-answer-token"
        let question = "flip-question-token"
        let brief = "flip-brief-token"
        let card = sealedResearchCard(id: id, answer: answer, question: question, briefToken: brief, userId: "account-a")
        library.saved = [card]
        library.userId = "account-a"
        let api = makeAPI(library)
        let arguments = try #require(String(
            data: try JSONSerialization.data(withJSONObject: ["uri": "curio://research/\(id)"]),
            encoding: .utf8
        ))

        async let ownerCall = api.call(tool: "read_resource", argumentsJSON: arguments)
        let owner = try toolReply(await ownerCall)
        #expect(owner.ok)
        #expect(owner.payload.contains(answer))

        library.userId = "account-b"
        async let otherCall = api.call(tool: "read_resource", argumentsJSON: arguments)
        let otherRaw = await otherCall
        let other = try toolReply(otherRaw)
        #expect(other.ok == false)
        #expect(other.code == AgentFailure.notFound.rawValue)
        #expect(other.payload == "not_found")
        expectSecretsAbsent(payload: other.payload, raw: otherRaw, secrets: [answer, question, brief])
        #expect(await library.researchCard(id: id) == card)

        library.userId = "account-a"
        let restored = try await readResource(api, uri: "curio://research/\(id)")
        #expect(restored.ok)
        #expect(restored.payload.contains(answer))
    }

    @Test("research card userId survives encoding")
    func researchCardUserIdRoundTrip() throws {
        let owned = sealedResearchCard(
            id: "research_11111111-1111-4111-8111-11111111111a",
            answer: "roundtrip-answer-token",
            question: "roundtrip-question-token",
            briefToken: "roundtrip-brief-token",
            userId: "account-a"
        )
        let ownedData = try JSONEncoder().encode(owned)
        let ownedObject = try #require(JSONSerialization.jsonObject(with: ownedData) as? [String: Any])
        #expect(ownedObject["userId"] as? String == "account-a")
        let ownedAgain = try JSONDecoder().decode(ResearchCard.self, from: ownedData)
        #expect(ownedAgain == owned)

        let legacy = sealedResearchCard(
            id: "research_11111111-1111-4111-8111-11111111111b",
            answer: "legacy-roundtrip-answer-token",
            question: "legacy-roundtrip-question-token",
            briefToken: "legacy-roundtrip-brief-token",
            userId: ""
        )
        let legacyData = try JSONEncoder().encode(legacy)
        let legacyObject = try #require(JSONSerialization.jsonObject(with: legacyData) as? [String: Any])
        #expect(legacyObject["userId"] as? String == "")
        let legacyAgain = try JSONDecoder().decode(ResearchCard.self, from: legacyData)
        #expect(legacyAgain == legacy)
        #expect(legacyAgain.userId == "")
    }

    @Test("the helper finds the app bundle from either embed location")
    func appBundleLocator() {
        let resources = URL(fileURLWithPath: "/tmp/Curio.app/Contents/Resources/curio-mcp")
        let macos = URL(fileURLWithPath: "/tmp/Curio.app/Contents/MacOS/curio-mcp")
        #expect(AgentAppLocator.appBundle(containing: resources)?.lastPathComponent == "Curio.app")
        #expect(AgentAppLocator.appBundle(containing: macos)?.lastPathComponent == "Curio.app")
        #expect(AgentAppLocator.appBundle(containing: URL(fileURLWithPath: "/tmp/curio-mcp")) == nil)
    }

    @Test("a closed peer does not kill the writer")
    func closedPeerWrite() throws {
        let (server, url) = try openTempServer()
        defer { close(server); unlink(url.path) }
        let client = AgentSocketIO.openClient(at: url)
        #expect(client >= 0)
        let accepted = accept(server, nil, nil)
        #expect(accepted >= 0)
        var sendBuffer: Int32 = 1024
        _ = setsockopt(accepted, SOL_SOCKET, SO_SNDBUF, &sendBuffer, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(accepted, F_GETFL)
        if flags >= 0 { _ = fcntl(accepted, F_SETFL, flags | O_NONBLOCK) }
        close(client)
        let payload = String(repeating: "x", count: 200_000)
        let first = AgentSocketIO.writeLine(payload, fd: accepted)
        let second = AgentSocketIO.writeLine(payload, fd: accepted)
        #expect(first == false || second == false)
        close(accepted)
    }

    @Test("an oversized line does not desynchronize the next message")
    func oversizedLine() throws {
        let (server, url) = try openTempServer()
        defer { close(server); unlink(url.path) }
        let client = AgentSocketIO.openClient(at: url)
        let accepted = accept(server, nil, nil)
        defer { close(client); close(accepted) }
        var bytes = Array(repeating: UInt8(ascii: "a"), count: 40)
        bytes.append(10)
        bytes.append(contentsOf: Array("{\"ok\":true}\n".utf8))
        var offset = 0
        while offset < bytes.count {
            let wrote = bytes.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.write(client, base.advanced(by: offset), bytes.count - offset)
            }
            if wrote <= 0 { break }
            offset += wrote
        }
        #expect(AgentSocketIO.readLine(fd: accepted, maxBytes: 16) == nil)
        #expect(AgentSocketIO.readLine(fd: accepted, maxBytes: 16) == "{\"ok\":true}")
    }

    @Test("concurrent clients round-trip full lines")
    func concurrentClients() async throws {
        let (server, url) = try openTempServer()
        defer { close(server); unlink(url.path) }
        let echo = Task.detached {
            for _ in 0..<8 {
                let client = accept(server, nil, nil)
                if client < 0 { continue }
                if let line = AgentSocketIO.readLine(fd: client) {
                    _ = AgentSocketIO.writeLine(line, fd: client)
                }
                close(client)
            }
        }
        let results = await withTaskGroup(of: Bool.self) { group in
            for index in 0..<8 {
                group.addTask {
                    let fd = AgentSocketIO.openClient(at: url)
                    guard fd >= 0 else { return false }
                    defer { close(fd) }
                    let body = "id=\(index)-" + String(repeating: "q", count: 64_000)
                    guard AgentSocketIO.writeLine(body, fd: fd) else { return false }
                    return AgentSocketIO.readLine(fd: fd) == body
                }
            }
            var ok = 0
            for await value in group where value { ok += 1 }
            return ok
        }
        #expect(results == 8)
        await echo.value
    }

#if os(macOS)
    @Test("the listener retries a failed bind and then serves a tool")
    func listenerRetriesThenServes() async throws {
        let root = URL(fileURLWithPath: "/tmp/cl-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let sock = root.appendingPathComponent("n", isDirectory: true).appendingPathComponent("a.sock")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = FakeAgentLibrary()
        library.bookmarks = [bookmark("a", text: "diffusion models")]
        let api = LibraryAgentAPI(library: library, synthesizer: ScriptedSynthesizer(briefToReturn: ResearchBrief(answer: "", claimBookmarkIds: [], caveats: "", readingList: [], citationURLs: [], tier: "")), privateContextBudget: 1_500)
        let listener = AgentSocketListener(api: api, socketURL: sock, accessEnabled: { true }, token: { "secret" })
        #expect(listener.start() == false)
        try FileManager.default.createDirectory(at: sock.deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(listener.start() == true)
        defer { listener.stop() }

        let denied = try roundTrip(sock: sock, token: "nope", tool: "search_bookmarks", arguments: "{\"query\":\"diffusion\"}")
        #expect(denied.contains("bad_token"))
        #expect(denied.contains("diffusion") == false)

        let malformed = try rawRoundTrip(sock: sock, line: "not-json")
        #expect(malformed.contains("malformed"))

        let allowed = try roundTrip(sock: sock, token: "secret", tool: "search_bookmarks", arguments: "{\"query\":\"diffusion\"}")
        let allowedObject = try #require(JSONSerialization.jsonObject(with: Data(allowed.utf8)) as? [String: Any])
        #expect(allowedObject["ok"] as? Bool == true)
        #expect((allowedObject["payload"] as? String)?.contains("diffusion models") == true)
    }

    @Test("eight clients can query the listener at once")
    func listenerStress() async throws {
        let root = URL(fileURLWithPath: "/tmp/cs-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let sock = root.appendingPathComponent("agent.sock")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = FakeAgentLibrary()
        library.bookmarks = [bookmark("a", text: "diffusion models")]
        let api = LibraryAgentAPI(library: library, synthesizer: ScriptedSynthesizer(briefToReturn: ResearchBrief(answer: "", claimBookmarkIds: [], caveats: "", readingList: [], citationURLs: [], tier: "")), privateContextBudget: 1_500)
        let listener = AgentSocketListener(api: api, socketURL: sock, accessEnabled: { true }, token: { "secret" })
        #expect(listener.start() == true)
        defer { listener.stop() }
        let hits = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    guard let line = try? roundTrip(sock: sock, token: "secret", tool: "get_bookmark", arguments: "{\"id\":\"a\"}"),
                          let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                          object["ok"] as? Bool == true,
                          let payload = object["payload"] as? String else { return false }
                    return payload.contains("diffusion models")
                }
            }
            var ok = 0
            for await value in group where value { ok += 1 }
            return ok
        }
        #expect(hits == 8)
    }
#endif

    private func openTempServer() throws -> (Int32, URL) {
        let url = URL(fileURLWithPath: "/tmp/curio-\(UUID().uuidString.prefix(8)).sock")
        let server = AgentSocketIO.openServer(at: url)
        try #require(server >= 0)
        return (server, url)
    }

#if os(macOS)
    private func roundTrip(sock: URL, token: String, tool: String, arguments: String) throws -> String {
        let line = AgentLine.request(token: token, tool: tool, argumentsJSON: arguments)
        return try rawRoundTrip(sock: sock, line: line)
    }

    private func rawRoundTrip(sock: URL, line: String) throws -> String {
        let fd = AgentSocketIO.openClient(at: sock)
        try #require(fd >= 0)
        defer { close(fd) }
        try #require(AgentSocketIO.writeLine(line, fd: fd))
        return try #require(AgentSocketIO.readLine(fd: fd))
    }
#endif
}
