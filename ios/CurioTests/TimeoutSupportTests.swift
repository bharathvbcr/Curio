import Foundation
import Synchronization
import Testing
@testable import Curio

/// `withTimeout` must bound an operation that never completes AND never observes cancellation
/// (Firestore's `WriteBatch.commit()` completion is documented not to fire offline), not only one
/// that cooperates with cancel.
@Suite("withTimeout bounds uncancellable awaits")
struct TimeoutSupportTests {

    /// Never resumes, ignores cancellation.
    private static func hangForever() async {
        await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
    }

    @Test(.timeLimit(.minutes(1)))
    func returnsNilWithinBudgetWhenTheOperationNeverCompletes() async throws {
        let start = ContinuousClock.now
        let value: Int? = try await withTimeout(100) {
            await Self.hangForever()
            return 1
        }
        #expect(value == nil)
        #expect(ContinuousClock.now - start < .seconds(1), "must return near the 100 ms budget, not hang")
    }

    @Test(.timeLimit(.minutes(1)))
    func throwingOperationThatIgnoresCancellationStillTimesOut() async throws {
        let value: Int? = try await withTimeout(50) {
            await Self.hangForever()
            throw URLError(.timedOut)
        }
        #expect(value == nil)
    }

    @Test func fastOperationReturnsItsValue() async throws {
        let value = try await withTimeout(5_000) { 42 }
        #expect(value == 42)
    }

    @Test func operationErrorPropagates() async {
        struct Boom: Error {}
        do {
            _ = try await withTimeout(5_000) { () -> Int in throw Boom() }
            Issue.record("expected Boom")
        } catch is Boom {
        } catch {
            Issue.record("unexpected \(error)")
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func callerCancellationPropagatesEvenWhenTheOperationIgnoresCancel() async {
        let task = Task { () -> String in
            do {
                _ = try await withTimeout(60_000) {
                    await Self.hangForever()
                    return 1
                }
                return "returned"
            } catch is CancellationError {
                return "cancelled"
            } catch {
                return "error:\(error)"
            }
        }
        try? await Task.sleep(for: .milliseconds(100))
        task.cancel()
        #expect(await task.value == "cancelled")
    }

    @Test func alreadyCancelledCallerThrowsInsteadOfRunningToTimeout() async {
        let task = Task { () -> String in
            while !Task.isCancelled { await Task.yield() }
            do {
                _ = try await withTimeout(60_000) { 1 }
                return "returned"
            } catch is CancellationError {
                return "cancelled"
            } catch {
                return "error:\(error)"
            }
        }
        task.cancel()
        #expect(await task.value == "cancelled")
    }

    @Test func timedOutOperationIsCancelled() async throws {
        let observed = Mutex(false)
        let value: Int? = try await withTimeout(50) {
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                observed.withLock { $0 = true }
            }
            return 1
        }
        #expect(value == nil)
        let cancelled = await waitUntil { observed.withLock { $0 } }
        #expect(cancelled, "the abandoned operation must be cancelled so cooperative work stops")
    }

    @Test(.timeLimit(.minutes(1)))
    func noDoubleResumeWhenOperationAndDeadlineRace() async throws {
        // Budget ~= operation duration so completion and timeout land on the same tick.
        // A double resume traps (CheckedContinuation), so reaching the end is the assertion.
        var values = 0
        var timeouts = 0
        for _ in 0..<1000 {
            let v: Int? = try await withTimeout(1) {
                try? await Task.sleep(nanoseconds: 1_000_000)
                return 1
            }
            if v == nil { timeouts += 1 } else { values += 1 }
        }
        #expect(values + timeouts == 1000)
    }
}
