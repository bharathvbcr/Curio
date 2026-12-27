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
        // An immediate clock may cancel the unstructured embed before its body starts.
        #expect([0, 1].contains(calls.withLock { $0 }))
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

    @Test func defaultsAreSeparateOneHundredTwentySecondBudgets() {
        #expect(LibraryPipeline.defaultEmbedBudget == .seconds(120))
        #expect(LibraryPipeline.defaultResolveBudget == .seconds(120))
    }

    /// A zero embed budget must not enter `embed` at all, even when that embed would park forever.
    @Test func aZeroEmbedBudgetDoesNotStartAHangingEmbed() async {
        let park = PipelinePark()
        defer { park.resume() }
        let calls = Mutex(0)
        let clock = FakeClock(timerFires: false)
        let repo = PipelineStageRepository(pending: linkedBookmarks(3))
        let finished = ReportSlot()
        let task = Task {
            let report = await LibraryPipeline.run(
                userId: "u", repository: repo, bookmarks: linkedBookmarks(2),
                resolve: { _ in nil },
                embed: { _ in
                    calls.withLock { $0 += 1 }
                    await park.park()
                    return [1]
                },
                modelReady: true, cloudKeySet: false,
                limit: 25, embedBudget: .zero, clock: clock.pipelineClock
            )
            finished.store(report)
            return report
        }
        let report = await waitForReport(finished, within: .seconds(2))
        print("zero-embed-budget \(describe(report))")
        #expect(calls.withLock { $0 } == 0)
        #expect(report != nil)
        #expect(report?.embedded == 0)
        #expect(report?.cancelled == false)
        #expect(report?.budgetExhausted == false)
        #expect(report?.failures == 0)
        #expect(repo.stages.withLock { $0 } == ["rules", "organize", "dedupe"])
        park.resume()
        _ = await task.value
    }

    /// Negative and huge budgets must return. The printed lines are the report fields.
    @Test func negativeAndHugeBudgetsReturnInsteadOfTrapping() async {
        let pending = linkedBookmarks(3)
        let links = linkedBookmarks(4)

        let negativeEmbedClock = FakeClock(timerFires: false)
        let negativeEmbedRepo = PipelineStageRepository(pending: pending)
        let negativeEmbedCalls = Mutex(0)
        let negativeEmbed = await LibraryPipeline.run(
            userId: "u", repository: negativeEmbedRepo, bookmarks: [],
            resolve: { _ in nil },
            embed: { _ in
                negativeEmbedCalls.withLock { $0 += 1 }
                return [1]
            },
            modelReady: true, cloudKeySet: false,
            limit: 25, embedBudget: .seconds(Int64.min), clock: negativeEmbedClock.pipelineClock
        )
        print("negative-embed-budget \(describe(negativeEmbed))")
        #expect(negativeEmbedCalls.withLock { $0 } == 0)
        #expect(negativeEmbed.embedded == 0)
        #expect(negativeEmbed.cancelled == false)
        #expect(negativeEmbed.budgetExhausted == false)
        #expect(negativeEmbed.failures == 0)
        #expect(negativeEmbed.unprocessed == 0)
        #expect(negativeEmbedRepo.stages.withLock { $0 } == ["rules", "organize", "dedupe"])

        let negativeResolveClock = FakeClock(timerFires: false)
        let negativeResolveRepo = PipelineStageRepository(pending: [pending[0]])
        let negativeResolveEmbeds = Mutex(0)
        let negativeResolve = await LibraryPipeline.run(
            userId: "u", repository: negativeResolveRepo, bookmarks: links,
            resolve: { _ in
                SourceInfo(sourceType: .ARXIV, sourceId: "neg", sourceTitle: "n", sourceAuthors: nil, sourceAbstract: nil, sourceExtra: nil)
            },
            embed: { _ in
                negativeResolveEmbeds.withLock { $0 += 1 }
                return [1]
            },
            modelReady: true, cloudKeySet: false,
            limit: 25, resolveBudget: .seconds(Int64.min), embedBudget: .seconds(10),
            clock: negativeResolveClock.pipelineClock
        )
        print("negative-resolve-budget \(describe(negativeResolve))")
        #expect(negativeResolve.resolved == 0)
        #expect(negativeResolve.unprocessed == links.count)
        #expect(negativeResolve.budgetExhausted)
        #expect(negativeResolve.cancelled == false)
        #expect(negativeResolveEmbeds.withLock { $0 } == 1)
        #expect(negativeResolve.embedded == 1)
        #expect(negativeResolve.subtitle.contains("out of time"))

        let hugeClock = FakeClock(timerFires: false)
        let hugeRepo = PipelineStageRepository(pending: pending)
        let started = ContinuousClock.now
        let huge = await LibraryPipeline.run(
            userId: "u", repository: hugeRepo, bookmarks: links,
            resolve: { bookmark in
                SourceInfo(sourceType: .ARXIV, sourceId: "huge-\(bookmark.id)", sourceTitle: "h", sourceAuthors: nil, sourceAbstract: nil, sourceExtra: nil)
            },
            embed: { bookmark in
                if bookmark.id == "b0" { hugeClock.advance(.seconds(Int64.max)) }
                return [1]
            },
            modelReady: true, cloudKeySet: false,
            limit: 25, resolveBudget: .seconds(Int64.max), embedBudget: .seconds(Int64.max),
            clock: hugeClock.pipelineClock
        )
        print("huge-budget \(describe(huge))")
        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(huge.cancelled == false)
        #expect(huge.failures == 0)
        #expect(huge.resolved == links.count)
        #expect(huge.unprocessed == 0)
        #expect(huge.budgetExhausted == false)
        #expect(huge.embedded == 1)
        #expect(hugeRepo.stages.withLock { $0 }.contains("dedupe"))
    }

    /// Spending the resolve window must not eat the embed window, and an embed cut off by its own
    /// budget must leave the resolve count already recorded.
    @Test func resolveAndEmbedBudgetsDoNotShareOneWindow() async {
        let resolveClock = FakeClock(timerFires: false)
        let resolveRepo = PipelineStageRepository(pending: linkedBookmarks(1))
        let freshEmbeds = Mutex(0)
        let afterResolve = await LibraryPipeline.run(
            userId: "u", repository: resolveRepo, bookmarks: linkedBookmarks(4),
            resolve: { bookmark in
                resolveClock.advance(.seconds(20))
                return SourceInfo(
                    sourceType: .ARXIV, sourceId: "r-\(bookmark.id)", sourceTitle: "t",
                    sourceAuthors: nil, sourceAbstract: nil, sourceExtra: nil
                )
            },
            embed: { _ in
                freshEmbeds.withLock { $0 += 1 }
                resolveClock.advance(.seconds(1))
                return [1]
            },
            modelReady: true, cloudKeySet: false,
            limit: 25, resolveBudget: .seconds(30), embedBudget: .seconds(10),
            clock: resolveClock.pipelineClock
        )
        #expect(afterResolve.resolved == 2)
        #expect(afterResolve.unprocessed == 2)
        #expect(afterResolve.budgetExhausted)
        #expect(freshEmbeds.withLock { $0 } == 1)
        #expect(afterResolve.embedded == 1)
        #expect(afterResolve.cancelled == false)
        #expect(resolveRepo.stages.withLock { $0 } == ["rules", "organize", "dedupe"])

        // Two resolve sleeps park until the lookup returns. The next sleep is the embed budget. It fires
        // once the embed is running, so the budget always cuts off an embed that has started.
        let embedStarted = Flag()
        let cutClock = CutAfterClock(parkFirst: 2, fireAfter: embedStarted)
        let cutRepo = PipelineStageRepository(pending: linkedBookmarks(3))
        let cutEmbeds = Mutex(0)
        let cut = await LibraryPipeline.run(
            userId: "u", repository: cutRepo, bookmarks: linkedBookmarks(2),
            resolve: { bookmark in
                cutClock.advance(.seconds(1))
                return SourceInfo(
                    sourceType: .ARXIV, sourceId: "c-\(bookmark.id)", sourceTitle: "t",
                    sourceAuthors: nil, sourceAbstract: nil, sourceExtra: nil
                )
            },
            embed: { _ in
                cutEmbeds.withLock { $0 += 1 }
                embedStarted.set()
                try await Task.sleep(for: .seconds(30))
                return [1]
            },
            modelReady: true, cloudKeySet: false,
            limit: 25, resolveBudget: .seconds(100), embedBudget: .seconds(5),
            clock: cutClock.pipelineClock
        )
        #expect(cut.resolved == 2)
        #expect(cut.unprocessed == 0)
        #expect(cut.budgetExhausted == false)
        #expect(cut.embedded == 0)
        #expect(cut.failures == 0)
        #expect(cut.cancelled == false)
        #expect(cutEmbeds.withLock { $0 } == 1)
        #expect(cutRepo.stages.withLock { $0 } == ["rules", "organize", "dedupe"])
    }

    @Test func anEmbedThrowContinuesAndACallerCancellationStops() async {
        let clock = FakeClock(timerFires: false)
        let marks = linkedBookmarks(3)
        let repo = PipelineStageRepository(pending: marks)
        let report = await LibraryPipeline.run(
            userId: "u", repository: repo, bookmarks: [],
            resolve: { _ in nil },
            embed: { bookmark in
                if bookmark.id == "b0" { throw PipelineEmbedRejected() }
                if bookmark.id == "b2" { throw PipelineEmbedUnavailable() }
                return [1]
            },
            modelReady: true, cloudKeySet: false,
            limit: 25, clock: clock.pipelineClock
        )
        #expect(report.cancelled == false)
        #expect(report.failures == 2)
        #expect(report.embedded == 1)
        #expect(report.budgetExhausted == false)
        #expect(repo.stages.withLock { $0 } == ["rules", "organize", "dedupe"])

        let fabricated = PipelineStageRepository(pending: linkedBookmarks(2))
        let fabricatedReport = await LibraryPipeline.run(
            userId: "u", repository: fabricated, bookmarks: [],
            resolve: { _ in nil },
            embed: { bookmark in
                if bookmark.id == "b0" { throw CancellationError() }
                return [1]
            },
            modelReady: true, cloudKeySet: false,
            limit: 25, clock: clock.pipelineClock
        )
        #expect(fabricatedReport.cancelled == false)
        #expect(fabricatedReport.failures == 1)
        #expect(fabricatedReport.embedded == 1)
        #expect(fabricated.stages.withLock { $0 } == ["rules", "organize", "dedupe"])

        let cancelRepo = PipelineStageRepository(pending: linkedBookmarks(2))
        let cancelCalls = Mutex(0)
        let started = ContinuousClock.now
        let task = Task {
            await LibraryPipeline.run(
                userId: "u", repository: cancelRepo, bookmarks: [],
                resolve: { _ in nil },
                embed: { _ in
                    cancelCalls.withLock { $0 += 1 }
                    try await Task.sleep(for: .milliseconds(20))
                    if Task.isCancelled { throw CancellationError() }
                    try await Task.sleep(for: .seconds(30))
                    return [1]
                },
                modelReady: true, cloudKeySet: false,
                limit: 25, resolveBudget: .seconds(60), embedBudget: .seconds(60),
                clock: FakeClock(timerFires: false).pipelineClock
            )
        }
        try? await Task.sleep(for: .milliseconds(200))
        task.cancel()
        let cancelled = await task.value
        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(cancelled.cancelled)
        #expect(cancelled.embedded == 0)
        #expect(cancelCalls.withLock { $0 } == 1)
        #expect(cancelRepo.stages.withLock { $0 }.contains("dedupe") == false)
    }

    /// The embed parks on a continuation and then calls `mergeDuplicates`. The run has to come
    /// back when the budget wins, while that continuation is still suspended.
    @Test(.timeLimit(.minutes(1)))
    func anEmbedThatIgnoresCancellationDoesNotHoldTheRun() async {
        let park = PipelinePark()
        defer { park.resume() }
        let pending = linkedBookmarks(1)
        let repo = LateMergeRepository(pending: pending)
        repo.seed(bookmarks: [
            Bookmark(id: "k", text: "k", createdAt: 1, userId: "u", url: "https://example.com/k", sourceType: .ARXIV, sourceId: "same"),
            Bookmark(id: "d", text: "d", createdAt: 2, userId: "u", url: "https://example.com/d")
        ], spaces: [])
        let clock = FakeClock(timerFires: true)
        let finished = ReportSlot()
        let task = Task {
            let report = await LibraryPipeline.run(
                userId: "u", repository: repo, bookmarks: [],
                resolve: { _ in nil },
                embed: { _ in
                    await park.park()
                    _ = await repo.mergeDuplicates(keeperId: "k", duplicateIds: ["d"])
                    return [1]
                },
                modelReady: true, cloudKeySet: false,
                limit: 25, resolveBudget: .seconds(30), embedBudget: .seconds(1),
                clock: clock.pipelineClock
            )
            finished.store(report)
            return report
        }
        let enteredInTime = await waitUntilFlag(park.entered, within: .seconds(3))
        #expect(enteredInTime)
        let report = await waitForReport(finished, within: .seconds(1))
        if report == nil {
            print("ignoring-embed deadline missed; run did not return")
        }
        #expect(report != nil)
        guard let report else {
            park.resume()
            _ = await task.value
            return
        }
        print("ignoring-embed \(describe(report))")
        #expect(report.embedded == 0)
        #expect(report.cancelled == false)
        #expect(report.failures == 0)
        #expect(repo.stages.withLock { $0 } == ["rules", "organize", "dedupe"])
        #expect(repo.mergePhases.withLock { $0 }.isEmpty)

        repo.phase.withLock { $0 = "second" }
        let second = await LibraryPipeline.run(
            userId: "u", repository: repo,
            bookmarks: [
                Bookmark(id: "d", text: "d", createdAt: 2, userId: "u", url: "https://example.com/d"),
                Bookmark(id: "k", text: "k", createdAt: 1, userId: "u", url: "https://example.com/k", sourceType: .ARXIV, sourceId: "same")
            ],
            resolve: { _ in
                SourceInfo(sourceType: .ARXIV, sourceId: "same", sourceTitle: "t", sourceAuthors: nil, sourceAbstract: nil, sourceExtra: nil)
            },
            embed: { _ in [1] },
            modelReady: true, cloudKeySet: false,
            limit: 25, resolveBudget: .seconds(30), embedBudget: .seconds(30),
            clock: FakeClock(timerFires: false).pipelineClock
        )
        print("second-run \(describe(second))")
        #expect(second.resolved == 1)
        #expect(repo.mergePhases.withLock { $0 } == ["second"])
        repo.phase.withLock { $0 = "late" }
        park.resume()
        _ = await task.value
        #expect(repo.mergePhases.withLock { $0 } == ["second", "late"])
    }

    /// The clock sleep losing the race is the embed finishing, so it must not set `budgetExhausted`.
    @Test func clockSleepCancelledBecauseTheEmbedFinishedIsNotExhaustion() async {
        let cancelledSleeps = Mutex(0)
        let clock = PipelineClock(
            now: { .zero },
            sleep: { _ in
                do {
                    try await Task.sleep(for: .seconds(3600))
                } catch is CancellationError {
                    cancelledSleeps.withLock { $0 += 1 }
                    throw CancellationError()
                }
            }
        )
        let repo = PipelineStageRepository(pending: linkedBookmarks(2))
        let report = await LibraryPipeline.run(
            userId: "u", repository: repo, bookmarks: [],
            resolve: { _ in nil },
            embed: { _ in [Float(1)] },
            modelReady: true, cloudKeySet: false,
            limit: 25, embedBudget: .seconds(30), clock: clock
        )
        #expect(cancelledSleeps.withLock { $0 } == 2)
        #expect(report.embedded == 2)
        #expect(report.budgetExhausted == false)
        #expect(report.failures == 0)
        #expect(report.unprocessed == 0)
        #expect(report.cancelled == false)
        #expect(repo.stages.withLock { $0 }.contains("dedupe"))
    }

    /// A resolve parked on a continuation ignores cancellation. The run has to return while that
    /// continuation is still suspended, and the `SourceInfo` delivered by resuming it must not merge.
    @Test(.timeLimit(.minutes(1)))
    func aResolveThatIgnoresCancellationDoesNotHoldTheRunOrMergeLate() async {
        let park = PipelinePark()
        defer { park.resume() }
        let keeper = Bookmark(
            id: "k", text: "k", createdAt: 1, userId: "u", url: "https://example.com/k",
            sourceType: .ARXIV, sourceId: "same"
        )
        let parked = Bookmark(id: "d", text: "d", createdAt: 2, userId: "u", url: "https://example.com/d")
        let second = Bookmark(id: "e", text: "e", createdAt: 3, userId: "u", url: "https://example.com/e")
        let repo = WriteProbeRepository(pending: [])
        repo.seed(bookmarks: [parked, second, keeper], spaces: [])
        let startedIds = IdList()
        let finishedIds = IdList()
        let slot = ReportSlot()
        let task = Task {
            let report = await LibraryPipeline.run(
                userId: "u", repository: repo, bookmarks: [parked, second, keeper],
                resolve: { bookmark in
                    startedIds.append(bookmark.id)
                    if bookmark.id == parked.id {
                        await park.park()
                    }
                    finishedIds.append(bookmark.id)
                    return SourceInfo(
                        sourceType: .ARXIV, sourceId: "same", sourceTitle: "t",
                        sourceAuthors: nil, sourceAbstract: nil, sourceExtra: nil
                    )
                },
                embed: { _ in [1] },
                modelReady: false, cloudKeySet: false,
                limit: 25, resolveBudget: .seconds(1), embedBudget: .seconds(30),
                clock: .system
            )
            slot.store(report)
            return report
        }
        let entered = await waitUntilFlag(park.entered, within: .seconds(3))
        #expect(entered)
        let report = await waitForReport(slot, within: .seconds(3))
        #expect(report != nil)
        #expect(park.isWaiting())
        guard let report else {
            park.resume()
            _ = await task.value
            return
        }
        #expect(startedIds.load() == [parked.id])
        #expect(report.resolved == 0)
        #expect(report.unprocessed == 2)
        #expect(report.budgetExhausted)
        #expect(report.cancelled == false)
        #expect(report.failures == 0)
        #expect(report.embedded == 0)
        #expect(repo.stages.withLock { $0 } == ["rules", "organize", "dedupe"])
        #expect(repo.sourceWrites.withLock { $0 }.isEmpty)
        #expect(repo.merges.withLock { $0 }.isEmpty)
        #expect(repo.currentBookmarks().map(\.id).contains(parked.id))

        park.resume()
        let lateFinished = await waitUntilIds(finishedIds, equal: [parked.id], within: .seconds(2))
        #expect(lateFinished)
        await Task.yield()
        #expect(startedIds.load() == [parked.id])
        #expect(repo.sourceWrites.withLock { $0 }.isEmpty)
        #expect(repo.merges.withLock { $0 }.isEmpty)
        #expect(repo.embeddingWrites.withLock { $0 }.isEmpty)
        #expect(repo.currentBookmarks().map(\.id).contains(parked.id))
        let finished = await task.value
        #expect(finished.resolved == 0)
        #expect(finished.embedded == 0)
    }

    /// Two embeds are pending. The first parks past a one-second budget, so the second must not
    /// start, and the vector the first returns after the run is back must not be stored.
    @Test(.timeLimit(.minutes(1)))
    func aParkedEmbedDoesNotStartTheNextAndDropsALateVector() async {
        let park = PipelinePark()
        defer { park.resume() }
        let marks = linkedBookmarks(2)
        let repo = WriteProbeRepository(pending: marks)
        let startedIds = IdList()
        let finishedIds = IdList()
        let slot = ReportSlot()
        let task = Task {
            let report = await LibraryPipeline.run(
                userId: "u", repository: repo, bookmarks: [],
                resolve: { _ in nil },
                embed: { bookmark in
                    startedIds.append(bookmark.id)
                    if bookmark.id == marks[0].id {
                        await park.park()
                    }
                    finishedIds.append(bookmark.id)
                    return [1, 2, 3]
                },
                modelReady: true, cloudKeySet: false,
                limit: 25, resolveBudget: .seconds(30), embedBudget: .seconds(1),
                clock: .system
            )
            slot.store(report)
            return report
        }
        let entered = await waitUntilFlag(park.entered, within: .seconds(3))
        #expect(entered)
        let report = await waitForReport(slot, within: .seconds(3))
        #expect(report != nil)
        #expect(park.isWaiting())
        guard let report else {
            park.resume()
            _ = await task.value
            return
        }
        #expect(startedIds.load() == [marks[0].id])
        #expect(report.embedded == 0)
        #expect(report.cancelled == false)
        #expect(report.failures == 0)
        #expect(report.unprocessed == 0)
        #expect(report.budgetExhausted == false)
        #expect(repo.stages.withLock { $0 } == ["rules", "organize", "dedupe"])
        #expect(repo.embeddingWrites.withLock { $0 }.isEmpty)

        park.resume()
        let lateFinished = await waitUntilIds(finishedIds, equal: [marks[0].id], within: .seconds(2))
        #expect(lateFinished)
        await Task.yield()
        #expect(startedIds.load() == [marks[0].id])
        #expect(repo.embeddingWrites.withLock { $0 }.isEmpty)
        let finished = await task.value
        #expect(finished.embedded == 0)
    }

    /// Caller cancellation while an embed is parked has to set `cancelled`, skip dedupe, and return
    /// before that park resumes.
    @Test(.timeLimit(.minutes(1)))
    func callerCancelDuringAParkedEmbedReturnsWithoutWaiting() async {
        let park = PipelinePark()
        defer { park.resume() }
        let marks = linkedBookmarks(2)
        let repo = WriteProbeRepository(pending: marks)
        let startedIds = IdList()
        let slot = ReportSlot()
        let task = Task {
            let report = await LibraryPipeline.run(
                userId: "u", repository: repo, bookmarks: [],
                resolve: { _ in nil },
                embed: { bookmark in
                    startedIds.append(bookmark.id)
                    await park.park()
                    return [1]
                },
                modelReady: true, cloudKeySet: false,
                limit: 25, resolveBudget: .seconds(60), embedBudget: .seconds(60),
                clock: .system
            )
            slot.store(report)
            return report
        }
        let entered = await waitUntilFlag(park.entered, within: .seconds(3))
        #expect(entered)
        let started = ContinuousClock.now
        task.cancel()
        let report = await waitForReport(slot, within: .seconds(2))
        #expect(report != nil)
        #expect(ContinuousClock.now - started < .seconds(2))
        #expect(park.isWaiting())
        guard let report else {
            park.resume()
            _ = await task.value
            return
        }
        #expect(report.cancelled)
        #expect(report.embedded == 0)
        #expect(report.failures == 0)
        #expect(startedIds.load() == [marks[0].id])
        #expect(repo.stages.withLock { $0 }.contains("dedupe") == false)
        #expect(repo.embeddingWrites.withLock { $0 }.isEmpty)
        park.resume()
        let finished = await task.value
        #expect(finished.cancelled)
        #expect(finished.embedded == 0)
        #expect(startedIds.load() == [marks[0].id])
        #expect(repo.embeddingWrites.withLock { $0 }.isEmpty)
        #expect(repo.stages.withLock { $0 }.contains("dedupe") == false)
    }

    /// The budget sleep and the embed body finish together. A continuation resumed by both traps.
    @Test(.timeLimit(.minutes(1)))
    func deadlineAndEmbedFinishingOnTheSameTurnDoNotTrap() async {
        let rounds = 80
        for round in 0..<rounds {
            let turn = SameTurn()
            let marks = linkedBookmarks(2)
            let repo = WriteProbeRepository(pending: marks)
            let started = Counter()
            let done = Counter()
            let report = await LibraryPipeline.run(
                userId: "u", repository: repo, bookmarks: [],
                resolve: { _ in nil },
                embed: { _ in
                    started.increment()
                    await turn.meet()
                    done.increment()
                    return [Float(1)]
                },
                modelReady: true, cloudKeySet: false,
                limit: 25, embedBudget: .seconds(30),
                clock: PipelineClock(now: { .zero }, sleep: { _ in await turn.meet() })
            )
            let startedCount = started.load()
            let drained = await waitUntilCount(done, equals: startedCount, within: .seconds(2))
            let writes = repo.embeddingWrites.withLock { $0.count }
            #expect(drained, "round \(round) left an embed inside the deadline")
            #expect(report.cancelled == false)
            #expect(report.failures == 0)
            #expect(writes == report.embedded)
            #expect(report.embedded <= startedCount)
            #expect(startedCount == report.embedded || startedCount == report.embedded + 1)
            #expect(repo.stages.withLock { $0 } == ["rules", "organize", "dedupe"])
            if report.embedded == 0 {
                #expect(startedCount == 1)
            }
        }
    }

    /// Same collision as the embed hammer, for a resolve whose late `SourceInfo` must be applied once.
    @Test(.timeLimit(.minutes(1)))
    func deadlineAndResolveFinishingOnTheSameTurnApplyTheSourceOnce() async {
        let rounds = 80
        let links = linkedBookmarks(2)
        for round in 0..<rounds {
            let turn = SameTurn()
            let repo = WriteProbeRepository(pending: [])
            repo.seed(bookmarks: links, spaces: [])
            let started = Counter()
            let done = Counter()
            let report = await LibraryPipeline.run(
                userId: "u", repository: repo, bookmarks: links,
                resolve: { bookmark in
                    started.increment()
                    await turn.meet()
                    done.increment()
                    return SourceInfo(
                        sourceType: .ARXIV, sourceId: "s-\(bookmark.id)", sourceTitle: "t",
                        sourceAuthors: nil, sourceAbstract: nil, sourceExtra: nil
                    )
                },
                embed: { _ in nil },
                modelReady: false, cloudKeySet: false,
                limit: 25, resolveBudget: .seconds(30),
                clock: PipelineClock(now: { .zero }, sleep: { _ in await turn.meet() })
            )
            let startedCount = started.load()
            let drained = await waitUntilCount(done, equals: startedCount, within: .seconds(2))
            let writes = repo.sourceWrites.withLock { $0.count }
            #expect(drained, "round \(round) left a resolve inside the deadline")
            #expect(report.cancelled == false)
            #expect(report.failures == 0)
            #expect(report.embedded == 0)
            #expect(writes == report.resolved)
            #expect(repo.merges.withLock { $0 }.isEmpty)
            #expect(startedCount == report.resolved || startedCount == report.resolved + 1)
            #expect(repo.stages.withLock { $0 } == ["rules", "organize", "dedupe"])
            if report.resolved == startedCount {
                #expect(report.unprocessed == 0)
                #expect(report.budgetExhausted == false)
            } else {
                #expect(report.budgetExhausted)
                #expect(report.unprocessed == links.count - report.resolved)
            }
        }
    }

    private func waitForReport(_ finished: ReportSlot, within: Duration) async -> LibraryPipelineReport? {
        let deadline = ContinuousClock.now.advanced(by: within)
        while ContinuousClock.now < deadline {
            if let report = finished.load() { return report }
            await Task.yield()
        }
        return finished.load()
    }

    private func waitUntilFlag(_ flag: Flag, within: Duration) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: within)
        while ContinuousClock.now < deadline {
            if flag.load() { return true }
            await Task.yield()
        }
        return flag.load()
    }

    private func waitUntilIds(_ ids: IdList, equal expected: [String], within: Duration) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: within)
        while ContinuousClock.now < deadline {
            if ids.load() == expected { return true }
            await Task.yield()
        }
        return ids.load() == expected
    }

    private func waitUntilCount(_ count: Counter, equals expected: Int, within: Duration) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: within)
        while ContinuousClock.now < deadline {
            if count.load() == expected { return true }
            await Task.yield()
        }
        return count.load() == expected
    }

    private func describe(_ report: LibraryPipelineReport?) -> String {
        guard let report else { return "report=nil" }
        return "resolved=\(report.resolved) embedded=\(report.embedded) filed=\(report.filed) cancelled=\(report.cancelled) modelMissing=\(report.modelMissing) keyMissing=\(report.keyMissing) failures=\(report.failures) stage=\(report.stage) unprocessed=\(report.unprocessed) budgetExhausted=\(report.budgetExhausted) subtitle=\(report.subtitle)"
    }
}

private struct PipelineEmbedRejected: Error {}
private struct PipelineEmbedUnavailable: Error {}

/// The first `parkFirst` sleeps block until cancelled (a resolve finished). Later sleeps expire
/// as soon as `fireAfter` is set, which is the budget winning over an embed that is already running.
private final class CutAfterClock: @unchecked Sendable {
    private let time = Mutex(Duration.zero)
    private let sleeps = Mutex(0)
    private let parkFirst: Int
    private let fireAfter: Flag

    init(parkFirst: Int, fireAfter: Flag) {
        self.parkFirst = parkFirst
        self.fireAfter = fireAfter
    }

    func advance(_ amount: Duration) { time.withLock { $0 += amount } }

    var pipelineClock: PipelineClock {
        PipelineClock(
            now: { self.time.withLock { $0 } },
            sleep: { duration in
                let n = self.sleeps.withLock { $0 += 1; return $0 }
                if n > self.parkFirst {
                    while !self.fireAfter.load() { try await Task.sleep(for: .milliseconds(1)) }
                    self.advance(duration)
                    return
                }
                try await Task.sleep(for: .seconds(3600))
            }
        )
    }
}

/// A class so a noncopyable `Mutex` is not passed across an await.
private final class ReportSlot: @unchecked Sendable {
    private let value = Mutex<LibraryPipelineReport?>(nil)
    func store(_ report: LibraryPipelineReport) { value.withLock { $0 = report } }
    func load() -> LibraryPipelineReport? { value.withLock { $0 } }
}

private final class Flag: @unchecked Sendable {
    private let value = Mutex(false)
    func set() { value.withLock { $0 = true } }
    func load() -> Bool { value.withLock { $0 } }
}

private final class IdList: @unchecked Sendable {
    private let value = Mutex<[String]>([])
    func append(_ id: String) { value.withLock { $0.append(id) } }
    func load() -> [String] { value.withLock { $0 } }
}

private final class Counter: @unchecked Sendable {
    private let value = Mutex(0)
    func increment() { value.withLock { $0 += 1 } }
    func load() -> Int { value.withLock { $0 } }
}

/// Parks an embed that does not observe cancellation. `resume` is safe to call twice.
private final class PipelinePark: @unchecked Sendable {
    private let state = Mutex<CheckedContinuation<Void, Never>?>(nil)
    let entered = Flag()

    func park() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            state.withLock { $0 = continuation }
            entered.set()
        }
    }

    func isWaiting() -> Bool {
        state.withLock { $0 != nil }
    }

    func resume() {
        let continuation = state.withLock { stored -> CheckedContinuation<Void, Never>? in
            let current = stored
            stored = nil
            return current
        }
        continuation?.resume()
    }
}

/// Releases the two racers of one deadline together. Reusable across the items of one run.
private final class SameTurn: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: CheckedContinuation<Void, Never>?

    func meet() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if let other = waiting {
                waiting = nil
                lock.unlock()
                Task.detached { other.resume() }
                Task.detached { continuation.resume() }
                return
            }
            waiting = continuation
            lock.unlock()
        }
    }
}

/// Records source, merge, and embedding writes the deadline is supposed to drop.
private final class WriteProbeRepository: PipelineStageRepository, @unchecked Sendable {
    let sourceWrites = Mutex<[String]>([])
    let merges = Mutex<[String]>([])
    let embeddingWrites = Mutex<[String]>([])

    override func updateSourceInfo(
        id: String, sourceType: SourceType?, sourceId: String?, sourceTitle: String?,
        sourceAuthors: String?, sourceAbstract: String?, sourceExtra: String?, referenceCount: Int
    ) async {
        sourceWrites.withLock { $0.append(id) }
    }

    override func mergeDuplicates(keeperId: String, duplicateIds: [String]) async -> Bookmark? {
        merges.withLock { $0.append(keeperId) }
        return await super.mergeDuplicates(keeperId: keeperId, duplicateIds: duplicateIds)
    }

    override func updateEmbedding(id: String, embedding: Data) async {
        embeddingWrites.withLock { $0.append(id) }
    }
}

/// Records which phase called `mergeDuplicates`, so a late embed can be told from the next run.
private final class LateMergeRepository: PipelineStageRepository, @unchecked Sendable {
    let phase = Mutex("idle")
    let mergePhases = Mutex<[String]>([])

    override func mergeDuplicates(keeperId: String, duplicateIds: [String]) async -> Bookmark? {
        let label = phase.withLock { $0 }
        mergePhases.withLock { $0.append(label) }
        return await super.mergeDuplicates(keeperId: keeperId, duplicateIds: duplicateIds)
    }
}

/// Records the stages after embedding so a cut-short embed can be told from a run that stopped.
private class PipelineStageRepository: UndoSpaceRepository, @unchecked Sendable {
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
