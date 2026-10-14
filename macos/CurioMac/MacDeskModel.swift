import Foundation
import Observation

enum DeskDensity: String, Codable, Sendable {
    case compact
    case comfortable
}

struct DeskToast: Equatable, Sendable {
    var message: String
    var offersUndo: Bool
}

@MainActor
struct DeskHooks {
    var currentUserId: () async -> String? = { nil }
    var research: (String, Bool) async -> (ok: Bool, code: String?, payload: String) = { _, _ in (false, nil, "") }
    var pipeline: ([Bookmark], String) async -> LibraryPipelineReport = { _, _ in LibraryPipelineReport() }
    var embeddings: (String) async -> [(String, Data)] = { _ in [] }
    var title: (String) async -> String? = { _ in nil }
    var copy: (String) -> Bool = { _ in false }
    var open: (URL) -> Bool = { _ in false }
    var save: (String, Data) throws -> Void = { _, _ in }
    var liveResearch: () -> Bool = { false }
    var loadSpaces: (String) async -> [Space] = { _ in [] }
    var defaults: UserDefaults = .standard
}

@MainActor
@Observable
final class MacDeskModel {
    private let repository: BookmarkRepository
    var hooks: DeskHooks
    private weak var undoManager: UndoManager?

    var bookmarks: [Bookmark] = []
    var spaces: [Space] = []
    var selection: Set<String> = []
    var scope: DeskScope = .library
    var query = ""
    var sort: DeskSort = .added
    var direction: DeskSortDirection = .descending
    var density: DeskDensity = .comfortable
    var notesDraft = ""
    var statusNote: String?
    var statusIsError = false
    var toast: DeskToast?
    var isSyncing = false
    var isResearching = false
    var pipelineNote: String?
    var signedInId = ""
    var researchQuestion = ""
    var researchResult: DeskResearchPresentation?
    var duplicateReport = DuplicateReport(clusters: [], examinedPairs: 0, totalPairs: 0, cutShort: false)
    var suggestions: [SpaceSuggestion] = []
    private(set) var visibleBookmarks: [Bookmark] = []
    private(set) var counts: [String: Int] = [:]
    private(set) var embeddedIds: Set<String> = []

    var health: MacDeskLibrary.LibraryHealthCounts {
        MacDeskLibrary.healthCounts(
            bookmarks: bookmarks,
            duplicateGroups: duplicateReport.clusters.count,
            embeddedIds: embeddedIds
        )
    }

    private var syncTask: Task<Void, Never>?
    private var researchTask: Task<Void, Never>?
    private var pipelineTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    private var saveTasks: [UUID: Task<Void, Never>] = [:]
    /// Normalized URL (or text) → session generation that claimed it, so a second save of the same
    /// link cannot insert before the first await returns. A later session does not inherit the claim.
    private var inFlightSaves: [String: UInt] = [:]
    private var sessionGeneration: UInt = 0
    private var undoStack: [(@MainActor () async -> Void)] = []
    private var undoing = false

    init(repository: BookmarkRepository, hooks: DeskHooks = DeskHooks()) {
        self.repository = repository
        self.hooks = hooks
        if let raw = hooks.defaults.string(forKey: Self.densityKey), let density = DeskDensity(rawValue: raw) {
            self.density = density
        }
        restoreSort(for: .library)
        rebuild()
    }

    func bind(undoManager: UndoManager?) { self.undoManager = undoManager }

    var orderedSpaces: [Space] { MacDeskLibrary.orderedSpaces(spaces) }
    var selectedBookmarks: [Bookmark] {
        guard !selection.isEmpty else { return [] }
        return MacDeskLibrary.sorted(bookmarks.filter { selection.contains($0.id) }, by: sort, direction: direction)
    }
    var selected: Bookmark? {
        guard selection.count == 1, let id = selection.first else { return nil }
        return bookmarks.first { $0.id == id }
    }
    var sections: [DeskSection] {
        MacDeskLibrary.sections(visibleBookmarks, sort: sort)
    }

    func count(_ scope: DeskScope) -> Int {
        if case .duplicates = scope { return duplicateReport.clusters.count }
        return counts[Self.key(scope), default: 0]
    }

    /// Window subtitle. The filtered number is `visibleBookmarks.count` from the last rebuild.
    func deskSubtitle() -> String {
        if isSyncing { return "Syncing from X…" }
        if isResearching { return "Researching…" }
        if let statusNote { return statusNote }
        if selection.count > 1 { return "\(selection.count) selected" }
        let total = MacDeskLibrary.count(bookmarks, scope: scope)
        if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "\(visibleBookmarks.count) of \(total)"
        }
        return MacDeskLibrary.counted(total, "bookmark")
    }

    func setScope(_ next: DeskScope) {
        scope = next
        restoreSort(for: next)
        rebuild()
    }

    func setQuery(_ next: String) {
        query = next
        rebuild()
    }

    func setSort(_ next: DeskSort) {
        sort = next
        persistSort()
        rebuild()
    }

    func toggleDirection() {
        direction = direction.toggled
        persistSort()
        rebuild()
    }

    func setDensity(_ next: DeskDensity) {
        density = next
        hooks.defaults.set(next.rawValue, forKey: Self.densityKey)
    }

    func start(userId: String) {
        let userId = userId.trimmingCharacters(in: .whitespacesAndNewlines)
        sessionGeneration &+= 1
        let generation = sessionGeneration
        loadTask?.cancel()
        guard !userId.isEmpty else {
            signedInId = ""
            bookmarks = []
            spaces = []
            selection = []
            suggestions = []
            duplicateReport = DuplicateReport(clusters: [], examinedPairs: 0, totalPairs: 0, cutShort: false)
            rebuild()
            return
        }
        signedInId = userId
        loadTask = Task { [weak self] in
            guard let self else { return }
            await self.reload()
            guard !Task.isCancelled, self.sessionUserId == userId, self.sessionGeneration == generation else { return }
            await self.refreshDuplicates()
        }
    }

    func acceptBookmarkStream(_ next: [Bookmark]) {
        let userId = sessionUserId
        guard !userId.isEmpty, next.allSatisfy({ $0.userId == userId }) else { return }
        let previous = bookmarks
        bookmarks = next
        reconcileSelection()
        rebuild()
        if previous != next { Task { await refreshDuplicates() } }
    }

    func acceptSpaceStream(_ next: [Space]) {
        let userId = sessionUserId
        guard !userId.isEmpty, next.allSatisfy({ $0.userId == userId }) else { return }
        spaces = next
        if case let .space(id) = scope, !next.contains(where: { $0.id == id }) {
            setScope(.library)
        }
        rebuild()
    }

    func signOut() async {
        if let bookmark = selected, MacDeskLibrary.notesChanged(draft: notesDraft, saved: bookmark.notes) {
            await repository.updateNotes(id: bookmark.id, notes: blankToNil(notesDraft))
        }
        sessionGeneration &+= 1
        syncTask?.cancel()
        researchTask?.cancel()
        pipelineTask?.cancel()
        loadTask?.cancel()
        for task in saveTasks.values { task.cancel() }
        saveTasks.removeAll()
        syncTask = nil
        researchTask = nil
        pipelineTask = nil
        loadTask = nil
        isSyncing = false
        isResearching = false
        signedInId = ""
        bookmarks = []
        spaces = []
        selection = []
        scope = .library
        query = ""
        researchQuestion = ""
        researchResult = nil
        notesDraft = ""
        statusNote = nil
        statusIsError = false
        toast = nil
        suggestions = []
        duplicateReport = DuplicateReport(clusters: [], examinedPairs: 0, totalPairs: 0, cutShort: false)
        rebuild()
    }

    func sync(older: Bool) {
        guard syncTask == nil else { return }
        syncTask = Task { [weak self] in
            guard let self else { return }
            defer { self.syncTask = nil }
            guard let userId = await self.hooks.currentUserId(), !userId.isEmpty else {
                self.setStatus("Sign in with X before syncing. This Mac does not see the phone's library.", error: true)
                return
            }
            let before = self.bookmarks.count
            self.isSyncing = true
            self.statusNote = nil
            self.statusIsError = false
            defer { if !Task.isCancelled { self.isSyncing = false } }
            do {
                try await self.repository.syncBookmarks(userId: userId, fetchNextPage: older)
                guard !Task.isCancelled else { return }
                await self.reload()
                let added = max(0, self.bookmarks.count - before)
                self.setStatus(added > 0
                    ? "Added \(MacDeskLibrary.counted(added, "bookmark")) from X."
                    : (older ? "No older bookmarks on X." : "Up to date with X."))
                self.runPipeline()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                let message = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
                self.setStatus(message.isEmpty ? "Sync failed." : message, error: true)
            }
        }
    }

    func runPipeline() {
        let previous = pipelineTask
        previous?.cancel()
        guard !signedInId.isEmpty else { return }
        let userId = signedInId
        let snapshot = bookmarks
        // The cancelled run may still be inside mergeDuplicates. Wait for it to return before
        // starting another, and do not clear pipelineTask while that run is still stopping.
        pipelineTask = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            guard !Task.isCancelled, self.signedInId == userId else { return }
            let report = await self.hooks.pipeline(snapshot, userId)
            guard !Task.isCancelled, self.signedInId == userId else { return }
            self.pipelineNote = report.subtitle
            self.suggestions = await self.suggestionsFromOrganize()
            await self.reload()
            await self.refreshDuplicates()
        }
    }

    func research() {
        let question = researchQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else {
            setStatus("Ask a question first.", error: true)
            return
        }
        guard question.count <= AgentLimits.maxQuestionCharacters else {
            setStatus("That question is too long. Keep it under \(AgentLimits.maxQuestionCharacters) characters.", error: true)
            return
        }
        guard researchTask == nil else { return }
        researchTask = Task { [weak self] in
            guard let self else { return }
            defer { self.researchTask = nil }
            self.isResearching = true
            self.researchResult = nil
            defer { if !Task.isCancelled { self.isResearching = false } }
            let result = await self.hooks.research(question, self.hooks.liveResearch())
            guard !Task.isCancelled else { return }
            let presented = DeskResearchPresentation.from(ok: result.ok, code: result.code, payload: result.payload)
            self.researchResult = presented
            if let failure = presented.failure { self.setStatus(failure, error: true) }
        }
    }

    func setFavorite(_ targets: [Bookmark], next: Bool) async {
        let live = known(targets)
        guard !live.isEmpty else { return }
        let ids = live.map(\.id)
        let previous = live
        await repository.setFavorite(ids: ids, isFavorite: next)
        await reload()
        pushUndo(next ? "Star" : "Unstar") { [repository] in
            for bookmark in previous where bookmark.isFavorite != next {
                await repository.setFavorite(id: bookmark.id, isFavorite: bookmark.isFavorite)
            }
        }
        toast = DeskToast(message: next ? "Starred \(ids.count)." : "Unstarred \(ids.count).", offersUndo: true)
    }

    func setLater(_ targets: [Bookmark], next: Bool) async {
        let live = known(targets)
        guard !live.isEmpty else { return }
        let previous = live
        await repository.setSavedForLater(ids: live.map(\.id), isSavedForLater: next)
        await reload()
        pushUndo(next ? "Read Later" : "Remove Read Later") { [repository] in
            for bookmark in previous where bookmark.isSavedForLater != next {
                await repository.setSavedForLater(id: bookmark.id, isSavedForLater: bookmark.isSavedForLater)
            }
        }
        toast = DeskToast(message: next ? "Saved to read later." : "Removed from read later.", offersUndo: true)
    }

    func file(_ targets: [Bookmark], into spaceId: String?) async {
        let live = known(targets)
        guard !live.isEmpty else { return }
        if let spaceId, !spaces.contains(where: { $0.id == spaceId }) {
            setStatus("That space no longer exists.", error: true)
            return
        }
        let previous = live
        await repository.assignToSpace(ids: live.map(\.id), spaceId: spaceId)
        await reload()
        pushUndo("File") { [repository] in
            for bookmark in previous {
                await repository.assignToSpace(ids: [bookmark.id], spaceId: bookmark.spaceId)
            }
        }
        toast = DeskToast(message: "Filed \(live.count).", offersUndo: true)
    }

    func deleteBookmarks(_ targets: [Bookmark]) async {
        let live = known(targets)
        guard !live.isEmpty else { return }
        var embeddings: [String: Data] = [:]
        for bookmark in live {
            if let bytes = await repository.embedding(for: bookmark.id) { embeddings[bookmark.id] = bytes }
        }
        selection.subtract(live.map(\.id))
        await repository.deleteBookmarks(ids: live.map(\.id))
        await reload()
        pushUndo("Delete") { [repository] in
            await repository.restoreBookmarks(live, embeddings: embeddings)
        }
        toast = DeskToast(
            message: live.count > 1 ? "Deleted \(live.count) bookmarks." : "Deleted bookmark.",
            offersUndo: true
        )
    }

    func persistNote(_ draft: String, for id: String) async {
        guard bookmarks.contains(where: { $0.id == id }) else { return }
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= AgentLimits.maxNoteCharacters else {
            setStatus("That note is too long to save. Keep it under \(AgentLimits.maxNoteCharacters) characters.", error: true)
            return
        }
        let previous = bookmarks.first { $0.id == id }?.notes
        let next = blankToNil(trimmed)
        guard previous != next else { return }
        await repository.updateNotes(id: id, notes: next)
        await reload()
        pushUndo("Note") { [repository] in
            await repository.updateNotes(id: id, notes: previous)
        }
        if selected?.id == id { notesDraft = trimmed }
    }

    /// Clipboard and the new-bookmark sheet must use this, not an unstructured `Task`, so sign-out
    /// can cancel a title fetch that has not inserted yet.
    @discardableResult
    func beginSave(_ raw: String) -> Task<Void, Never> {
        let id = UUID()
        let task = Task { [weak self] in
            await self?.addBookmark(raw)
            self?.saveTasks[id] = nil
        }
        saveTasks[id] = task
        return task
    }

    func addBookmark(_ raw: String) async {
        guard let text = MacDeskLibrary.normalizedNewBookmark(raw) else {
            setStatus("Write something or paste a link to save.", error: true)
            return
        }
        let userId = sessionUserId
        guard !userId.isEmpty else { return }
        if let existing = MacDeskLibrary.existingBookmark(forText: text, in: bookmarks) {
            selection = [existing.id]
            setStatus("That link is already saved.")
            return
        }
        let key = inFlightSaveKey(text)
        let generation = sessionGeneration
        if inFlightSaves[key] == generation { return }
        inFlightSaves[key] = generation
        defer {
            if inFlightSaves[key] == generation { inFlightSaves[key] = nil }
        }
        var body = text
        if let url = MacDeskLibrary.firstURL(in: text), url.hasPrefix("https://") {
            let title = await hooks.title(url)
            guard !Task.isCancelled, sessionUserId == userId else { return }
            if let title {
                body = MacDeskLibrary.bodyWithTitle(body, title: title)
            }
        }
        guard !Task.isCancelled, sessionUserId == userId else { return }
        do {
            let saved = try await repository.addBookmark(userId: userId, text: body)
            // The repository has already stored the row. A sign-out or account switch inside that
            // await must remove it; cancellation does not unwind the insert.
            guard !Task.isCancelled, sessionUserId == userId else {
                await repository.deleteBookmarks(ids: [saved.id])
                return
            }
            if case let .space(id) = scope {
                await repository.assignToSpace(ids: [saved.id], spaceId: id)
                guard !Task.isCancelled, sessionUserId == userId else { return }
            }
            await reload()
            guard !Task.isCancelled, sessionUserId == userId else { return }
            query = ""
            selection = [saved.id]
            setStatus("Saved.")
            runPipeline()
        } catch {
            guard !Task.isCancelled, sessionUserId == userId else { return }
            let message = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            setStatus(message.isEmpty ? "Couldn’t save the bookmark." : message, error: true)
        }
    }

    func saveClipboard(_ raw: String) async {
        await addBookmark(raw)
    }

    func reorder(spaceIds: [String]) async {
        let before = orderedSpaces.map(\.id)
        await repository.reorderSpaces(ids: spaceIds)
        await reloadSpaces()
        pushUndo("Reorder Spaces") { [repository] in
            await repository.reorderSpaces(ids: before)
        }
        toast = DeskToast(message: "Reordered spaces.", offersUndo: true)
    }

    func moveSelectionToSpace(index: Int) async {
        let movable = orderedSpaces.filter { !$0.isPinned }
        guard movable.indices.contains(index) else { return }
        await file(selectedBookmarks, into: movable[index].id)
    }

    func deleteSpace(_ space: Space) async {
        let members = bookmarks.filter { $0.spaceId == space.id }
        if case .space(space.id) = scope { setScope(.library) }
        await repository.deleteSpace(id: space.id)
        await reload()
        pushUndo("Delete Space") { [repository] in
            let restored = await repository.createSpace(
                userId: space.userId, name: space.name, color: space.color, icon: space.icon,
                description: space.description, rules: space.rules, isPinned: space.isPinned
            )
            if !members.isEmpty {
                await repository.assignToSpace(ids: members.map(\.id), spaceId: restored.id)
            }
        }
        toast = DeskToast(message: "Deleted “\(space.name)”. Bookmarks are unfiled.", offersUndo: true)
    }

    func mergeSpaces(source: Space, into destination: Space) async {
        let members = bookmarks.filter { $0.spaceId == source.id }
        await repository.assignToSpace(ids: members.map(\.id), spaceId: destination.id)
        await repository.deleteSpace(id: source.id)
        if case .space(source.id) = scope { setScope(.space(destination.id)) }
        await reload()
        pushUndo("Merge Spaces") { [repository] in
            let restored = await repository.createSpace(
                userId: source.userId, name: source.name, color: source.color, icon: source.icon,
                description: source.description, rules: source.rules, isPinned: source.isPinned
            )
            await repository.assignToSpace(ids: members.map(\.id), spaceId: restored.id)
        }
        toast = DeskToast(message: "Merged “\(source.name)” into “\(destination.name)”.", offersUndo: true)
    }

    func applyRules(space: Space) async {
        let count = await repository.applySpaceRules(spaceId: space.id)
        await reload()
        setStatus(count == 0 ? "No new matches for “\(space.name)”." : "Filed \(count) into “\(space.name)”.")
    }

    func acceptSuggestion(_ suggestion: SpaceSuggestion) async {
        guard bookmarks.contains(where: { $0.id == suggestion.bookmarkId }) else { return }
        await repository.assignToSpace(ids: [suggestion.bookmarkId], spaceId: suggestion.spaceId)
        suggestions.removeAll { $0.bookmarkId == suggestion.bookmarkId }
        await reload()
        toast = DeskToast(message: "Filed into \(suggestion.spaceName).", offersUndo: false)
    }

    func mergeCluster(_ cluster: DuplicateCluster, keeperId: String) async {
        let ids = cluster.memberIds.filter { $0 != keeperId }
        guard bookmarks.contains(where: { $0.id == keeperId }) else { return }
        let snapshot = bookmarks.filter { cluster.memberIds.contains($0.id) }
        var embeddings: [String: Data] = [:]
        for bookmark in snapshot {
            if let bytes = await repository.embedding(for: bookmark.id) { embeddings[bookmark.id] = bytes }
        }
        guard let merged = await repository.mergeDuplicates(keeperId: keeperId, duplicateIds: ids) else {
            setStatus("That bookmark is no longer here.", error: true)
            return
        }
        _ = merged
        await reload()
        await refreshDuplicates()
        pushUndo("Merge Duplicates") { [repository] in
            await repository.deleteBookmarks(ids: [keeperId])
            await repository.restoreBookmarks(snapshot, embeddings: embeddings)
        }
        toast = DeskToast(message: "Merged \(snapshot.count) bookmarks.", offersUndo: true)
    }

    func mergeAllExact() async {
        let exact = duplicateReport.clusters.filter(\.isExact)
        guard !exact.isEmpty else { return }
        var snapshots: [[Bookmark]] = []
        var embeddings: [String: Data] = [:]
        for cluster in exact {
            let members = bookmarks.filter { cluster.memberIds.contains($0.id) }
            guard let keeper = DuplicateDetector.keeperId(in: members) else { continue }
            for bookmark in members {
                if let bytes = await repository.embedding(for: bookmark.id) { embeddings[bookmark.id] = bytes }
            }
            _ = await repository.mergeDuplicates(keeperId: keeper, duplicateIds: cluster.memberIds.filter { $0 != keeper })
            snapshots.append(members)
        }
        guard !snapshots.isEmpty else { return }
        let saved = snapshots
        let bytes = embeddings
        pushUndo("Merge Exact") { [repository] in
            for members in saved {
                await repository.restoreBookmarks(members, embeddings: bytes)
            }
        }
        await reload()
        await refreshDuplicates()
        toast = DeskToast(message: "Merged \(saved.count) exact groups.", offersUndo: true)
    }

    func dismissCluster(_ cluster: DuplicateCluster) {
        var stored = Set(hooks.defaults.stringArray(forKey: Self.dismissedKey) ?? [])
        for pair in pairs(cluster.memberIds) { stored.insert(pair) }
        hooks.defaults.set(Array(stored), forKey: Self.dismissedKey)
        Task { await refreshDuplicates() }
    }

    func related(to bookmark: Bookmark) async -> [Bookmark] {
        guard !signedInId.isEmpty else { return [] }
        let rows = await hooks.embeddings(signedInId)
        guard let own = rows.first(where: { $0.0 == bookmark.id }) else { return [] }
        let query = VectorSearch.dataToFloatArray(own.1)
        let others = rows.filter { $0.0 != bookmark.id }.map { ($0.0, VectorSearch.dataToFloatArray($0.1)) }
        let ids = VectorSearch.topK(query: query, candidates: others, k: 5, minSimilarity: 0.3)
        return ids.compactMap { id in bookmarks.first { $0.id == id } }
    }

    func exportText(format: DeskExportFormat) -> String {
        let targets = selection.isEmpty ? visibleBookmarks : selectedBookmarks
        return MacDeskLibrary.exportText(targets, format: format, spaces: spaces)
    }

    func performUndo() async {
        guard let step = undoStack.popLast() else { return }
        undoing = true
        await step()
        undoing = false
        await reload()
        toast = nil
    }

    func requestUndo() {
        if let undoManager, undoManager.canUndo {
            undoManager.undo()
        } else {
            Task { await performUndo() }
        }
    }

    func refreshDuplicates() async {
        let stored = Set(hooks.defaults.stringArray(forKey: Self.dismissedKey) ?? [])
        let rows = signedInId.isEmpty ? [] : await hooks.embeddings(signedInId)
        let byId = Dictionary(uniqueKeysWithValues: rows.map { ($0.0, VectorSearch.dataToFloatArray($0.1)) })
        embeddedIds = Set(rows.map(\.0))
        let items = bookmarks.map { DuplicateItem(bookmark: $0, embedding: byId[$0.id]) }
        var options = DuplicateDetector.Options()
        options.suppressedPairs = stored
        duplicateReport = DuplicateDetector.detect(items, options: options)
        rebuild()
    }

    func reload() async {
        let userId = sessionUserId
        let generation = sessionGeneration
        guard !userId.isEmpty else {
            bookmarks = []
            spaces = []
            selection = []
            rebuild()
            return
        }
        let rows = await repository.searchBookmarks(userId: userId, query: "")
        guard !Task.isCancelled, sessionUserId == userId, sessionGeneration == generation else { return }
        bookmarks = rows
        await reloadSpaces()
        guard !Task.isCancelled, sessionUserId == userId, sessionGeneration == generation else { return }
        reconcileSelection()
        rebuild()
    }

    private func reloadSpaces() async {
        let userId = sessionUserId
        let generation = sessionGeneration
        guard !userId.isEmpty else {
            spaces = []
            rebuild()
            return
        }
        let next = await hooks.loadSpaces(userId)
        guard !Task.isCancelled, sessionUserId == userId, sessionGeneration == generation else { return }
        spaces = next
        rebuild()
    }

    private func rebuild() {
        visibleBookmarks = MacDeskLibrary.visible(
            bookmarks, scope: scope, query: query, spaces: spaces, sort: sort, direction: direction
        )
        var next: [String: Int] = [:]
        for item in DeskScope.sidebar {
            next[Self.key(item)] = MacDeskLibrary.count(bookmarks, scope: item)
        }
        for space in spaces {
            next[Self.key(.space(space.id))] = MacDeskLibrary.count(bookmarks, scope: .space(space.id))
        }
        counts = next
    }

    private func reconcileSelection() {
        let kept = MacDeskLibrary.reconciledSelection(selection, visibleIds: visibleBookmarks.map(\.id))
        if kept != selection { selection = kept }
    }

    private func known(_ targets: [Bookmark]) -> [Bookmark] {
        let ids = Set(bookmarks.map(\.id))
        return targets.filter { ids.contains($0.id) }
    }

    private func pushUndo(_ name: String, _ inverse: @escaping @MainActor () async -> Void) {
        guard !undoing else { return }
        undoStack.append(inverse)
        undoManager?.registerUndo(withTarget: self) { model in
            Task { await model.performUndo() }
        }
        undoManager?.setActionName(name)
    }

    private func suggestionsFromOrganize() async -> [SpaceSuggestion] {
        guard !signedInId.isEmpty else { return [] }
        let result = await repository.organizeByEmbedding(userId: signedInId)
        return result.suggestions
    }

    private func setStatus(_ note: String, error: Bool = false) {
        statusNote = note
        statusIsError = error
        if !error { toast = DeskToast(message: note, offersUndo: false) }
    }

    private func persistSort() {
        var map = sortMap()
        map[Self.key(scope)] = StoredSort(sort: sort, direction: direction)
        if let data = try? JSONEncoder().encode(map) {
            hooks.defaults.set(data, forKey: Self.sortMapKey)
        }
    }

    private func restoreSort(for scope: DeskScope) {
        let map = sortMap()
        if let stored = map[Self.key(scope)] {
            sort = stored.sort
            direction = stored.direction
            return
        }
        if let legacy = hooks.defaults.string(forKey: Self.legacySortKey), let mapped = DeskSort.legacy(legacy), map.isEmpty {
            sort = mapped.0
            direction = mapped.1
            return
        }
        sort = .added
        direction = .descending
    }

    private func sortMap() -> [String: StoredSort] {
        guard let data = hooks.defaults.data(forKey: Self.sortMapKey),
              let map = try? JSONDecoder().decode([String: StoredSort].self, from: data) else { return [:] }
        return map
    }

    private func pairs(_ ids: [String]) -> [String] {
        let sorted = ids.sorted()
        var out: [String] = []
        for i in 0..<sorted.count {
            for j in (i + 1)..<sorted.count {
                out.append(sorted[i] + "\u{1f}" + sorted[j])
            }
        }
        return out
    }

    private var sessionUserId: String {
        signedInId.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func inFlightSaveKey(_ text: String) -> String {
        if let link = MacDeskLibrary.firstURL(in: text), let normalized = DuplicateDetector.normalizedURL(link) {
            return "url\u{1f}" + normalized
        }
        return "text\u{1f}" + text
    }

    private func blankToNil(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func key(_ scope: DeskScope) -> String {
        switch scope {
        case .library: return "library"
        case .favorites: return "favorites"
        case .later: return "later"
        case .unfiled: return "unfiled"
        case .annotated: return "annotated"
        case .duplicates: return "duplicates"
        case .space(let id): return "space:" + id
        }
    }

    private static let sortMapKey = "mac_desk_sort_by_scope"
    private static let legacySortKey = "mac_desk_sort"
    private static let densityKey = "mac_desk_density"
    private static let dismissedKey = "mac_desk_not_duplicates"
}

private struct StoredSort: Codable {
    var sort: DeskSort
    var direction: DeskSortDirection
}
