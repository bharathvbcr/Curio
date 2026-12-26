import Foundation
import Synchronization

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
                    outcome = try await resolveWithin(remaining, bookmark: bookmark, clock: clock, resolve: resolve)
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

    /// Races one resolve against what is left of the run's budget. The lookup is not joined: when
    /// the budget wins it is cancelled and the run continues without waiting. A lookup that ignores
    /// cancellation cannot hold the run, and a result that arrives later is discarded, so the item
    /// stays unprocessed instead of being read as "no source". The clock sleep losing is the lookup
    /// finishing, not budget exhaustion. A cancelled caller throws and does not finish the run.
    private static func resolveWithin(
        _ remaining: Duration,
        bookmark: Bookmark,
        clock: PipelineClock,
        resolve: @escaping @Sendable (Bookmark) async -> SourceInfo?
    ) async throws -> ResolveOutcome {
        switch try await firstToDeadline(remaining: remaining, clock: clock, operation: {
            await resolve(bookmark)
        }) {
        case .expired:
            return .outOfTime
        case .failed:
            return .finished(nil)
        case let .finished(info):
            return .finished(info)
        }
    }

    private enum EmbedOutcome: Sendable {
        case finished([Float]?)
        case failed
        case outOfTime
    }

    /// Races one embed against the embed budget. Same non-joining deadline as `resolveWithin`:
    /// the clock sleep losing is the embed finishing, not the budget running out. A budget win
    /// cancels the embed and returns without waiting, and a vector that arrives afterwards is discarded.
    private static func embedWithin(
        _ remaining: Duration,
        bookmark: Bookmark,
        clock: PipelineClock,
        embed: @escaping @Sendable (Bookmark) async throws -> [Float]?
    ) async throws -> EmbedOutcome {
        switch try await firstToDeadline(remaining: remaining, clock: clock, operation: {
            try await embed(bookmark)
        }) {
        case .expired:
            return .outOfTime
        case .failed:
            return .failed
        case let .finished(vector):
            return .finished(vector)
        }
    }

    private enum DeadlineResult<Value: Sendable>: Sendable {
        case finished(Value)
        case failed
        case expired
    }

    /// First of `operation` or the clock. The operation is not a child of this task, so leaving
    /// this function does not wait for it. `timerStopped` is the clock sleep ending because the
    /// operation already won; that path does not publish `.expired`. A budget win cancels the
    /// operation and returns while it is still suspended. A later resume runs on the resumer, so
    /// effects inside the closure still happen, and `DeadlineGate` drops the value those effects
    /// return.
    private static func firstToDeadline<Value: Sendable>(
        remaining: Duration,
        clock: PipelineClock,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> DeadlineResult<Value> {
        let gate = DeadlineGate<Value>()
        let sleepTask = Task {
            do {
                try await clock.sleep(remaining)
            } catch {
                return
            }
            gate.publish(.expired)
        }
        let executor = DeadlineExecutor()
        let work = Task(executorPreference: executor) { [executor] in
            withExtendedLifetime(executor) {}
            defer { sleepTask.cancel() }
            do {
                gate.publish(.finished(try await operation()))
            } catch is CancellationError where Task.isCancelled {
                return
            } catch {
                gate.publish(.failed)
            }
        }
        // The pipeline returns without joining `work`. The handle has to stay alive until the
        // operation finishes, or a later resume enqueues onto a freed executor.
        RunningOperations.shared.keep(work)
        do {
            let result = try await gate.wait()
            switch result {
            case .expired:
                work.cancel()
                return .expired
            case .finished, .failed:
                sleepTask.cancel()
                _ = await sleepTask.value
                return result
            }
        } catch {
            work.cancel()
            sleepTask.cancel()
            throw error
        }
    }

    /// Runs the deadline's operation off the pipeline task, then runs whatever resumes it on the
    /// resumer's stack. The pipeline can return while the operation is parked; the resumer still
    /// sees side effects that happen after the park before its own next line.
    private final class DeadlineExecutor: TaskExecutor, @unchecked Sendable {
        private let lock = NSLock()
        private var started = false
        private var draining = false
        private var pending: [UnownedJob] = []

        func enqueue(_ job: UnownedJob) {
            lock.lock()
            if !started {
                started = true
                lock.unlock()
                Task.detached { [self] in
                    self.drain(job)
                }
                return
            }
            lock.unlock()
            drain(job)
        }

        private func drain(_ job: UnownedJob) {
            // The operation can finish inside this drain and drop the executor. This local keeps
            // `self` alive through the rest of the drain.
            let keepalive = self
            lock.lock()
            if draining {
                pending.append(job)
                lock.unlock()
                return
            }
            draining = true
            lock.unlock()
            var next: UnownedJob? = job
            let executor = asUnownedTaskExecutor()
            while let current = next {
                current.runSynchronously(on: executor)
                lock.lock()
                if pending.isEmpty {
                    draining = false
                    lock.unlock()
                    return
                }
                next = pending.removeFirst()
                lock.unlock()
            }
            withExtendedLifetime(keepalive) {}
        }
    }

    /// Holds deadline operations after the run that started them has returned.
    private final class RunningOperations: @unchecked Sendable {
        static let shared = RunningOperations()
        private let tasks = Mutex<[UUID: Task<Void, Never>]>([:])

        func keep(_ task: Task<Void, Never>) {
            let id = UUID()
            tasks.withLock { $0[id] = task }
            Task.detached { [self] in
                _ = await task.value
                self.tasks.withLock { $0[id] = nil }
            }
        }
    }

    /// One waiter. The first publish or a caller cancellation resumes it; anything later is dropped.
    private final class DeadlineGate<Value: Sendable>: @unchecked Sendable {
        private final class Box: @unchecked Sendable {
            var continuation: CheckedContinuation<DeadlineResult<Value>, Error>?
            var decision: Result<DeadlineResult<Value>, Error>?
        }

        private let box = Mutex(Box())

        func publish(_ result: DeadlineResult<Value>) {
            let continuation = box.withLock { box -> CheckedContinuation<DeadlineResult<Value>, Error>? in
                guard box.decision == nil else { return nil }
                box.decision = .success(result)
                let continuation = box.continuation
                box.continuation = nil
                return continuation
            }
            continuation?.resume(returning: result)
        }

        func wait() async throws -> DeadlineResult<Value> {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<DeadlineResult<Value>, Error>) in
                    let immediate = box.withLock { box -> Result<DeadlineResult<Value>, Error>? in
                        if let decision = box.decision { return decision }
                        box.continuation = continuation
                        return nil
                    }
                    if let immediate {
                        continuation.resume(with: immediate)
                    }
                }
            } onCancel: {
                let continuation = self.box.withLock { box -> CheckedContinuation<DeadlineResult<Value>, Error>? in
                    guard box.decision == nil else { return nil }
                    box.decision = .failure(CancellationError())
                    let continuation = box.continuation
                    box.continuation = nil
                    return continuation
                }
                continuation?.resume(throwing: CancellationError())
            }
        }
    }

    private static func nonempty(_ value: String?) -> Bool {
        guard let value else { return false }
        return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
