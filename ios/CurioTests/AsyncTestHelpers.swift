import Foundation

/// Polls `condition` every 10 ms until it holds or `timeout` elapses. Returns whether it held.
/// For asserting on fire-and-forget background work (cloud mirror tasks) without fixed sleeps.
func waitUntil(timeout: Duration = .seconds(5), _ condition: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}
