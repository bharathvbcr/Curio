import Foundation
import Synchronization
import Testing
@testable import Curio

/// A bulk resolve run has one time budget across all items and their retry sleeps, never reports
/// a cut-short run as complete, and stops promptly when cancelled.
@Suite struct LibraryPipelineBudgetTests {
    /// A clock whose time moves only when the code under test sleeps on it or the test advances it.
    private final class FakeClock: @unchecked Sendable {
        private let time = Mutex(Duration.zero)
        /// When true a sleep returns at once (the budget timer firing); otherwise it parks until cancelled.
        let timerFires: Bool

        init(timerFires: Bool) { self.timerFires = timerFires }

        func advance(_ amount: Duration) { time.withLock { $0 += amount } }

        var pipelineClock: PipelineClock {
            PipelineClock(
                now: { self.time.withLock { $0 } },
                sleep: { duration in
                    if self.timerFires {
                        self.advance(duration)
                        return
                    }
                    try await Task.sleep(for: .seconds(3600))
                }
            )
        }
    }

    private func linkedBookmarks(_ count: Int) -> [Bookmark] {
        (0..<count).map {
            Bookmark(id: "b\($0)", text: "link \($0)", createdAt: Int64($0), userId: "u", url: "https://example.com/\($0)")
        }
    }

    private func run(
        _ bookmarks: [Bookmark],
        budget: Duration,
        clock: PipelineClock,
        resolve: @escaping @Sendable (Bookmark) async -> SourceInfo?
    ) async -> LibraryPipelineReport {
        let repo = UndoSpaceRepository()
        repo.seed(bookmarks: bookmarks, spaces: [])
        return await LibraryPipeline.run(
            userId: "u", repository: repo, bookmarks: bookmarks,
            resolve: resolve, embed: { _ in nil },
            modelReady: false, cloudKeySet: false,
            limit: 200, resolveBudget: budget, clock: clock
        )
    }

    @Test func anExhaustedBudgetStopsStartingResolvesAndCountsTheRest() async {
        let clock = FakeClock(timerFires: false)
        let calls = Mutex(0)
        // Each resolve "spends" 50 s on retry sleeps; the 120 s budget allows three starts (0, 50, 100).
        let report = await run(linkedBookmarks(10), budget: .seconds(120), clock: clock.pipelineClock) { _ in
            calls.withLock { $0 += 1 }
            clock.advance(.seconds(50))
            return nil
        }
        #expect(calls.withLock { $0 } == 3)
        #expect(report.unprocessed == 7)
        #expect(report.budgetExhausted)
        #expect(report.subtitle.contains("7"))
        #expect(report.subtitle != "Library is up to date.")
    }

    @Test func aResolveStuckInRetrySleepsIsCutAtTheBudgetAndCounted() async {
        let clock = FakeClock(timerFires: true)
        let started = ContinuousClock.now
        let report = await run(linkedBookmarks(10), budget: .seconds(120), clock: clock.pipelineClock) { _ in
            // What SourceResolver does: a cancellable retry sleep whose cancellation yields nil.
            try? await Task.sleep(for: .seconds(90))
            return nil
        }
        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(report.budgetExhausted)
        #expect(report.unprocessed == 10)
        #expect(report.resolved == 0)
    }

    @Test func aRunInsideTheBudgetIsNotMarkedPartial() async {
        let clock = FakeClock(timerFires: false)
        let report = await run(linkedBookmarks(4), budget: .seconds(120), clock: clock.pipelineClock) { _ in
            clock.advance(.seconds(1))
            return nil
        }
        #expect(report.unprocessed == 0)
        #expect(report.budgetExhausted == false)
    }

    @Test func cancellingMidRetrySleepReturnsPromptly() async {
        let clock = FakeClock(timerFires: false)
        let repo = UndoSpaceRepository()
        let marks = linkedBookmarks(10)
        repo.seed(bookmarks: marks, spaces: [])
        let started = ContinuousClock.now
        let task = Task {
            await LibraryPipeline.run(
                userId: "u", repository: repo, bookmarks: marks,
                resolve: { _ in
                    try? await Task.sleep(for: .seconds(90))
                    return nil
                },
                embed: { _ in nil }, modelReady: false, cloudKeySet: false,
                limit: 200, resolveBudget: .seconds(600), clock: clock.pipelineClock
            )
        }
        try? await Task.sleep(for: .milliseconds(200))
        task.cancel()
        let report = await task.value
        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(report.cancelled)
    }

    @Test func aStuckEmbedIsUnfinishedAndLaterStagesStillRun() async {
        let clock = FakeClock(timerFires: true)
        let marks = linkedBookmarks(3)
        let repo = PipelineStageRepository(pending: marks)
        let calls = Mutex(0)
        let started = ContinuousClock.now
        let report = await LibraryPipeline.run(
            userId: "u", repository: repo, bookmarks: [],
            resolve: { _ in nil },
            embed: { _ in
                calls.withLock { $0 += 1 }
                try await Task.sleep(for: .seconds(90))
                return [1]
            },
            modelReady: true, cloudKeySet: false,
            limit: 25, resolveBudget: .seconds(120), embedBudget: .seconds(120),
            clock: clock.pipelineClock
        )
        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(calls.withLock { $0 } == 1)
        #expect(report.embedded == 0)
        #expect(report.cancelled == false)
        #expect(report.unprocessed == 0)
        #expect(report.subtitle.contains("source") == false)
        #expect(repo.stages.withLock { $0 } == ["rules", "organize", "dedupe"])
    }

    @Test func cancellingDuringEmbedSleepSkipsDedupe() async {
        let clock = FakeClock(timerFires: false)
        let repo = PipelineStageRepository(pending: linkedBookmarks(2))
        let started = ContinuousClock.now
        let task = Task {
            await LibraryPipeline.run(
                userId: "u", repository: repo, bookmarks: [],
                resolve: { _ in nil },
                embed: { _ in
                    try await Task.sleep(for: .seconds(90))
                    return [1]
                },
                modelReady: true, cloudKeySet: false,
                limit: 25, resolveBudget: .seconds(600), embedBudget: .seconds(600),
                clock: clock.pipelineClock
            )
        }
        try? await Task.sleep(for: .milliseconds(200))
        task.cancel()
        let report = await task.value
        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(report.cancelled)
        #expect(report.embedded == 0)
        #expect(repo.stages.withLock { $0 }.contains("dedupe") == false)
    }

    @Test func aZeroEmbedBudgetStartsNoEmbedAndStillFinishes() async {
        let clock = FakeClock(timerFires: false)
        let repo = PipelineStageRepository(pending: linkedBookmarks(3))
        let calls = Mutex(0)
        let report = await LibraryPipeline.run(
            userId: "u", repository: repo, bookmarks: [],
            resolve: { _ in nil },
            embed: { _ in
                calls.withLock { $0 += 1 }
                return [1]
            },
            modelReady: true, cloudKeySet: false,
            limit: 25, embedBudget: .zero, clock: clock.pipelineClock
        )
        #expect(calls.withLock { $0 } == 0)
        #expect(report.embedded == 0)
        #expect(report.cancelled == false)
        #expect(repo.stages.withLock { $0 } == ["rules", "organize", "dedupe"])
    }

    @Test func anEmbedThrowThatIsNotCancellationFailsThatItemAndContinues() async {
        let clock = FakeClock(timerFires: false)
        let marks = linkedBookmarks(2)
        let repo = PipelineStageRepository(pending: marks)
        let report = await LibraryPipeline.run(
            userId: "u", repository: repo, bookmarks: [],
            resolve: { _ in nil },
            embed: { bookmark in
                if bookmark.id == "b0" { throw PipelineEmbedRejected() }
                return [1]
            },
            modelReady: true, cloudKeySet: false,
            limit: 25, clock: clock.pipelineClock
        )
        #expect(report.cancelled == false)
        #expect(report.failures == 1)
        #expect(report.embedded == 1)
        #expect(repo.stages.withLock { $0 } == ["rules", "organize", "dedupe"])
    }

    @Test func aNilEmbedIsAFailureNotAHang() async {
        let clock = FakeClock(timerFires: false)
        let repo = PipelineStageRepository(pending: linkedBookmarks(3))
        let started = ContinuousClock.now
        let report = await LibraryPipeline.run(
            userId: "u", repository: repo, bookmarks: [],
            resolve: { _ in nil },
            embed: { _ in nil },
            modelReady: true, cloudKeySet: false,
            limit: 25, clock: clock.pipelineClock
        )
        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(report.embedded == 0)
        #expect(report.failures == 3)
        #expect(report.budgetExhausted == false)
        #expect(repo.stages.withLock { $0 }.contains("dedupe"))
    }

    @Test func embedBudgetDoesNotShareTheResolveWindow() async {
        let clock = FakeClock(timerFires: false)
        let repo = PipelineStageRepository(pending: linkedBookmarks(1))
        let embeds = Mutex(0)
        let report = await LibraryPipeline.run(
            userId: "u", repository: repo, bookmarks: linkedBookmarks(4),
            resolve: { _ in
                clock.advance(.seconds(50))
                return nil
            },
            embed: { _ in
                embeds.withLock { $0 += 1 }
                return [1]
            },
            modelReady: true, cloudKeySet: false,
            limit: 25, resolveBudget: .seconds(50), embedBudget: .seconds(10),
            clock: clock.pipelineClock
        )
        #expect(report.budgetExhausted)
        #expect(report.unprocessed == 3)
        #expect(embeds.withLock { $0 } == 1)
        #expect(report.embedded == 1)
    }

    @Test func limitZeroEmbedsNothingAndStillDedupes() async {
        let clock = FakeClock(timerFires: false)
        let repo = PipelineStageRepository(pending: linkedBookmarks(3))
        let calls = Mutex(0)
        _ = await LibraryPipeline.run(
            userId: "u", repository: repo, bookmarks: [],
            resolve: { _ in nil },
            embed: { _ in
                calls.withLock { $0 += 1 }
                return [1]
            },
            modelReady: true, cloudKeySet: false,
            limit: 0, clock: clock.pipelineClock
        )
        #expect(calls.withLock { $0 } == 0)
        #expect(repo.stages.withLock { $0 }.contains("dedupe"))
    }

    @Test func aFinishedEmbedCancellingTheClockIsNotBudgetExhaustion() async {
        let clock = FakeClock(timerFires: false)
        let repo = PipelineStageRepository(pending: linkedBookmarks(2))
        let report = await LibraryPipeline.run(
            userId: "u", repository: repo, bookmarks: [],
            resolve: { _ in nil },
            embed: { _ in [1] },
            modelReady: true, cloudKeySet: false,
            limit: 25, embedBudget: .seconds(30), clock: clock.pipelineClock
        )
        #expect(report.embedded == 2)
        #expect(report.budgetExhausted == false)
        #expect(report.failures == 0)
        #expect(repo.stages.withLock { $0 }.contains("dedupe"))
    }
}

private struct PipelineEmbedRejected: Error {}

/// Records the stages after embedding so a cut-short embed can be told from a run that stopped.
private final class PipelineStageRepository: UndoSpaceRepository, @unchecked Sendable {
    let stages = Mutex<[String]>([])
    let pending: [Bookmark]

    init(pending: [Bookmark]) {
        self.pending = pending
    }

    override func getAllUnembedded(userId: String) async -> [Bookmark] { pending }

    override func applyRulesToLibrary(userId: String) async -> Int {
        stages.withLock { $0.append("rules") }
        return 0
    }

    override func organizeByEmbedding(userId: String) async -> OrganizeResult {
        stages.withLock { $0.append("organize") }
        return .empty
    }

    override func deduplicateBySource(userId: String) async {
        stages.withLock { $0.append("dedupe") }
    }
}
