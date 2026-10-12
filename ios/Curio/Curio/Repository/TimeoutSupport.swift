import Foundation
import Synchronization

/// Bounded-call helper. Ports Kotlin `withTimeoutOrNull(ms) { … }` from
/// `data/repo/BookmarkRepositoryImpl.kt` (used to cap the Firebase pull/push at
/// `FIREBASE_TIMEOUT_MS = 15_000`).
///
/// CONVENTIONS §5 ("Bounded calls"): races the operation against a deadline and returns whichever
/// finishes first. On timeout it returns `nil` — **never** a hard failure — exactly like
/// `withTimeoutOrNull`. A timed-out Firebase mirror must never mask a real X error
/// (X-authoritative precedence).
///
/// **Why not a task group.** A `withThrowingTaskGroup` waits for ALL children before it returns, and
/// `cancelAll()` only sets a flag: an operation parked on a continuation that never resumes (the
/// Firestore `WriteBatch.commit()` completion is documented not to fire while offline) never
/// observes it, so the "timeout" hung with the operation. Instead the operation runs in an
/// *unstructured* `Task` and the caller waits on a continuation that a one-shot [Race] resumes
/// from whichever of {operation, deadline, caller cancellation} happens first. The loser is
/// cancelled, but an operation that ignores cancellation is simply **abandoned** — it can no longer
/// block the caller. Because it keeps running, callers must not pass an operation that mutates
/// state the caller assumes is untouched after a `nil` return (see the audit in the commit that
/// introduced this; both production callers only talk to the cloud mirror).
///
/// Semantics preserved from the Kotlin coroutine builder:
/// - **Result on completion:** the operation's value (which may itself be `nil` when `T` is
///   optional — the wrapper's own `nil` distinctly signals *timeout*).
/// - **Timeout → `nil`**, and the operation's `Task` is cancelled cooperatively.
/// - **Cancellation propagation:** if the surrounding task is cancelled, `CancellationError` is
///   thrown (also when it was already cancelled on entry) — never reported as a timeout
///   (CONVENTIONS §4 "Never swallow `CancellationError`").
/// - **Operation error:** a non-cancellation error thrown by the operation propagates to the
///   caller's surrounding `try`/`catch`.
///
/// - Parameters:
///   - milliseconds: the timeout budget in milliseconds (`Int64`, mirroring the Kotlin `Long`). A
///     non-positive budget times out immediately.
///   - operation: the async work to bound. `@Sendable` because it runs in its own task.
/// - Returns: the operation's value, or `nil` on timeout.
func withTimeout<T: Sendable>(
    _ milliseconds: Int64,
    _ operation: @Sendable @escaping () async throws -> T
) async throws -> T? {
    let race = TimeoutOutcome<T>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T?, Error>) in
            race.install(continuation)
            let work = Task {
                do {
                    race.finish(.success(try await operation()))
                } catch {
                    race.finish(.failure(error))
                }
            }
            let deadline = Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, milliseconds)) * 1_000_000)
                // A deadline cancelled because something else won must not report a timeout.
                if !Task.isCancelled { race.finish(.success(nil)) }
            }
            race.adopt(work: work, deadline: deadline)
        }
    } onCancel: {
        race.finish(.failure(CancellationError()))
    }
}

/// One-shot rendezvous between the continuation and the three things that can end a
/// `withTimeout`: the operation, the deadline, and caller cancellation. The first `finish` wins and
/// is the only one that ever resumes the continuation, so there is no double resume however the
/// three interleave; later calls are ignored. Handles every ordering of `install` / `finish` /
/// `adopt` (`onCancel` can run before the continuation body when the caller is already cancelled).
private final class TimeoutOutcome<T: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<T?, Error>?
        var result: Result<T?, Error>?
        var resolved = false
        var work: Task<Void, Never>?
        var deadline: Task<Void, Never>?
    }

    private let state = Mutex(State())

    func install(_ continuation: CheckedContinuation<T?, Error>) {
        let ready: Result<T?, Error>? = state.withLock { state in
            if let result = state.result { return result }
            state.continuation = continuation
            return nil
        }
        if let ready { continuation.resume(with: ready) }
    }

    func finish(_ outcome: Result<T?, Error>) {
        let (continuation, tasks) = state.withLock { state -> (CheckedContinuation<T?, Error>?, [Task<Void, Never>]) in
            guard !state.resolved else { return (nil, []) }
            state.resolved = true
            state.result = outcome
            let continuation = state.continuation
            state.continuation = nil
            return (continuation, [state.work, state.deadline].compactMap { $0 })
        }
        for task in tasks { task.cancel() }
        continuation?.resume(with: outcome)
    }

    func adopt(work: Task<Void, Never>, deadline: Task<Void, Never>) {
        let resolved = state.withLock { state -> Bool in
            state.work = work
            state.deadline = deadline
            return state.resolved
        }
        if resolved {
            work.cancel()
            deadline.cancel()
        }
    }
}
