import Foundation

struct LibraryPipelineReport: Equatable, Sendable {
    var resolved: Int = 0
    var embedded: Int = 0
    var filed: Int = 0
    var cancelled: Bool = false
    var modelMissing: Bool = false
    var keyMissing: Bool = false
    var failures: Int = 0
    var stage: String = ""
    /// Source lookups the run did not get to (or cut short) because the time budget ran out.
    var unprocessed: Int = 0
    var budgetExhausted: Bool = false

    var subtitle: String {
        if cancelled { return "Library update cancelled." }
        var parts: [String] = []
        if resolved > 0 { parts.append("\(resolved) sources") }
        if embedded > 0 { parts.append("\(embedded) embeddings") }
        if filed > 0 { parts.append("\(filed) filed") }
        if unprocessed > 0 { parts.append("\(unprocessed) sources not checked, out of time") }
        if parts.isEmpty { return stage.isEmpty ? "Library is up to date." : stage }
        return parts.joined(separator: " · ")
    }
}

/// The time source a bulk run measures its budget with. Tests supply their own.
struct PipelineClock: Sendable {
    /// Monotonic time since an arbitrary origin.
    var now: @Sendable () -> Duration
    /// Sleeps for `duration`, throwing `CancellationError` when cancelled.
    var sleep: @Sendable (Duration) async throws -> Void

    static let system = PipelineClock(
        now: { .seconds(ProcessInfo.processInfo.systemUptime) },
        sleep: { try await Task.sleep(for: $0) }
    )
}

/// One owner for the work that used to live only inside the iOS bookmark view model:
/// resolve sources, embed what is missing, apply smart-space rules, organize, and exact-source merge.
enum LibraryPipeline {
    /// Total time a run may spend resolving sources, retry sleeps included.
    static let defaultResolveBudget: Duration = .seconds(120)
    /// Total time a run may spend embedding. Independent of `defaultResolveBudget`.
    static let defaultEmbedBudget: Duration = .seconds(120)

    static func run(
        userId: String,
        repository: BookmarkRepository,
        bookmarks: [Bookmark],
        resolve: @escaping @Sendable (Bookmark) async -> SourceInfo?,
        embed: @escaping @Sendable (Bookmark) async throws -> [Float]?,
        modelReady: Bool,
        cloudKeySet: Bool,
        limit: Int = 25,
        resolveBudget: Duration = defaultResolveBudget,
        embedBudget: Duration = defaultEmbedBudget,
        clock: PipelineClock = .system,
        onStage: (@Sendable (String) -> Void)? = nil
    ) async -> LibraryPipelineReport {
        var report = LibraryPipelineReport()
        var live = bookmarks
        let cap = max(0, limit)
        do {
            try Task.checkCancellation()
            onStage?("Resolving sources")
            report.stage = "Resolving sources"
            let unresolved = live.filter { $0.sourceType == nil && nonempty($0.url) }
            let queue = Array(unresolved.prefix(cap))
            let started = clock.now()
            resolveLoop: for (index, bookmark) in queue.enumerated() {
                try Task.checkCancellation()
                let remaining = resolveBudget - (clock.now() - started)
                var outcome = ResolveOutcome.outOfTime
                if remaining > .zero {
                    outcome = await resolveWithin(remaining, bookmark: bookmark, clock: clock, resolve: resolve)
                }
                let found: SourceInfo?
                switch outcome {
                case .outOfTime:
                    report.unprocessed = queue.count - index
                    report.budgetExhausted = true
                    break resolveLoop
                case let .finished(info):
                    found = info
                }
                guard let info = found else { continue }
                if let existing = live.first(where: { $0.id != bookmark.id && $0.sourceId == info.sourceId }) {
                    _ = await repository.mergeDuplicates(keeperId: existing.id, duplicateIds: [bookmark.id])
                    live.removeAll { $0.id == bookmark.id }
                } else {
                    await repository.updateSourceInfo(
                        id: bookmark.id,
                        sourceType: info.sourceType,
                        sourceId: info.sourceId,
                        sourceTitle: info.sourceTitle,
                        sourceAuthors: info.sourceAuthors,
                        sourceAbstract: info.sourceAbstract,
                        sourceExtra: info.sourceExtra
                    )
                }
                report.resolved += 1
            }

            try Task.checkCancellation()
            if !modelReady && !cloudKeySet {
                report.modelMissing = !modelReady
                report.keyMissing = !cloudKeySet
                report.stage = "On-device model is not installed"
            } else {
                onStage?("Embedding")
                report.stage = "Embedding"
                let pending = await repository.getAllUnembedded(userId: userId)
                let embedStarted = clock.now()
                embedLoop: for bookmark in pending.prefix(cap) {
                    try Task.checkCancellation()
                    let remaining = embedBudget - (clock.now() - embedStarted)
                    let outcome: EmbedOutcome
                    if remaining > .zero {
                        outcome = try await embedWithin(remaining, bookmark: bookmark, clock: clock, embed: embed)
                    } else {
                        break
                    }
                    switch outcome {
                    case .outOfTime:
                        // Unfinished embeds are not source lookups, so they must not bump `unprocessed`.
                        break embedLoop
                    case .failed:
                        report.failures += 1
                    case let .finished(vector):
                        guard let vector else {
                            report.failures += 1
                            continue
                        }
                        await repository.updateEmbedding(id: bookmark.id, embedding: VectorSearch.floatArrayToData(vector))
                        report.embedded += 1
                    }
                }
            }

            try Task.checkCancellation()
            onStage?("Applying space rules")
            report.stage = "Applying space rules"
            report.filed = await repository.applyRulesToLibrary(userId: userId)
            try Task.checkCancellation()
            onStage?("Organizing")
            _ = await repository.organizeByEmbedding(userId: userId)
            try Task.checkCancellation()
            onStage?("Merging exact sources")
            await repository.deduplicateBySource(userId: userId)
            report.stage = report.subtitle
        } catch is CancellationError {
            report.cancelled = true
        } catch {
            report.failures += 1
            report.stage = "Library update stopped"
        }
        return report
    }

    private enum ResolveOutcome: Sendable {
        case finished(SourceInfo?)
        case outOfTime
    }

    private enum Raced: Sendable {
        case resolved(SourceInfo?)
        case expired
        case timerStopped
    }

    /// Races one resolve against what is left of the run's budget. The resolver's retry sleeps are
    /// cancellable, so when the budget wins the lookup is cancelled and ends promptly; the item is
    /// then reported as unprocessed instead of being read as "no source". A cancelled caller falls
    /// out as a `nil` resolve and is caught by the next `Task.checkCancellation()`.
    private static func resolveWithin(
        _ remaining: Duration,
        bookmark: Bookmark,
        clock: PipelineClock,
        resolve: @escaping @Sendable (Bookmark) async -> SourceInfo?
    ) async -> ResolveOutcome {
        await withTaskGroup(of: Raced.self) { group in
            group.addTask { .resolved(await resolve(bookmark)) }
            group.addTask {
                do {
                    try await clock.sleep(remaining)
                    return .expired
                } catch {
                    return .timerStopped
                }
            }
            var outcome = ResolveOutcome.finished(nil)
            while let next = await group.next() {
                switch next {
                case let .resolved(info):
                    outcome = .finished(info)
                case .expired:
                    outcome = .outOfTime
                case .timerStopped:
                    continue
                }
                group.cancelAll()
                break
            }
            return outcome
        }
    }

    private enum EmbedOutcome: Sendable {
        case finished([Float]?)
        case failed
        case outOfTime
    }

    private enum EmbedRaced: Sendable {
        case embedded([Float]?)
        case failed
        case expired
        case timerStopped
        case cancelled
    }

    /// Races one embed against the embed budget the same way `resolveWithin` races a resolve.
    /// The clock sleep losing (`timerStopped`) is the embed finishing, not the budget running out.
    /// Cancelling the embed child because the budget won is unfinished work, not a caller cancel.
    private static func embedWithin(
        _ remaining: Duration,
        bookmark: Bookmark,
        clock: PipelineClock,
        embed: @escaping @Sendable (Bookmark) async throws -> [Float]?
    ) async throws -> EmbedOutcome {
        try await withThrowingTaskGroup(of: EmbedRaced.self) { group in
            group.addTask {
                do {
                    return .embedded(try await embed(bookmark))
                } catch is CancellationError {
                    return .cancelled
                } catch {
                    return .failed
                }
            }
            group.addTask {
                do {
                    try await clock.sleep(remaining)
                    return .expired
                } catch {
                    return .timerStopped
                }
            }
            var outcome = EmbedOutcome.finished(nil)
            while let next = try await group.next() {
                switch next {
                case let .embedded(vector):
                    outcome = .finished(vector)
                case .failed:
                    outcome = .failed
                case .expired:
                    outcome = .outOfTime
                case .timerStopped:
                    continue
                case .cancelled:
                    try Task.checkCancellation()
                    outcome = .failed
                }
                group.cancelAll()
                break
            }
            try Task.checkCancellation()
            return outcome
        }
    }

    private static func nonempty(_ value: String?) -> Bool {
        guard let value else { return false }
        return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
