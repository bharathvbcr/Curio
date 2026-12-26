import Foundation
import Testing
@testable import Curio

/// Share-extension captures that arrive before a user id exists must all survive until sign-in.
/// Before the fix the view model held a single `String?` slot, so the 2nd of N queued shares
/// silently replaced the 1st; and the app cleared the App Group queue before anything was ingested.
@Suite("ShareCapture", .serialized)
@MainActor
struct ShareCaptureTests {

    /// Polls `condition` for up to `seconds`; the ingest path is a fire-and-forget `Task`.
    private func eventually(seconds: Double = 8, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return await condition()
    }

    private func texts(_ env: AppEnvironment, userId: String) async -> [String] {
        await env.bookmarkStore.getAllBookmarksDirect().filter { $0.userId == userId }.map(\.text).sorted()
    }

    /// An isolated suite standing in for the App Group, so tests never touch the real queue.
    private func isolatedQueue() -> PendingShareQueue {
        let name = "curio-share-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return PendingShareQueue(defaults: defaults)
    }

    @Test("three shares captured before sign-in are all ingested by setUserId")
    func threeSharesBeforeSignInAllSurvive() async {
        let env = AppEnvironment()
        let vm = env.makeBookmarkViewModel()
        let queue = isolatedQueue()
        vm.sharedQueue = queue
        let uid = "share-\(UUID().uuidString)"
        let payloads = ["shared note alpha", "shared note beta", "shared note gamma"]

        for payload in payloads {
            #expect(vm.captureSharedText(payload) == false)
        }
        #expect(queue.items == payloads, "deferred shares keep their order")
        vm.setUserId(uid)

        let ok = await eventually { await texts(env, userId: uid) == payloads }
        let got = await texts(env, userId: uid)
        let drained = await eventually { queue.items.isEmpty }
        vm.close()
        #expect(ok, "expected all three shares, got \(got)")
        #expect(drained, "an ingested share must leave the queue")
    }

    @Test("a kill while signed out loses nothing: a fresh view model drains the persisted queue")
    func killWhileSignedOutLosesNothing() async {
        let env = AppEnvironment()
        let queue = isolatedQueue()
        // Extension wrote two shares; first process never signed in and died.
        queue.append("extension share one")
        queue.append("extension share two")
        let firstProcess = env.makeBookmarkViewModel()
        firstProcess.sharedQueue = queue
        firstProcess.drainSharedQueue()
        try? await Task.sleep(for: .milliseconds(300))
        #expect(queue.items == ["extension share one", "extension share two"], "signed-out drain must not consume")
        firstProcess.close()

        let secondProcess = env.makeBookmarkViewModel()
        secondProcess.sharedQueue = queue
        let uid = "share-\(UUID().uuidString)"
        secondProcess.setUserId(uid)

        let ok = await eventually { await texts(env, userId: uid) == ["extension share one", "extension share two"] }
        let got = await texts(env, userId: uid)
        secondProcess.close()
        #expect(ok, "got \(got)")
    }

    @Test("a payload is removed from the queue only after its bookmark exists")
    func removedOnlyAfterPersisted() async {
        let env = AppEnvironment()
        let vm = env.makeBookmarkViewModel()
        let queue = isolatedQueue()
        vm.sharedQueue = queue
        let uid = "share-\(UUID().uuidString)"
        vm.setUserId(uid)
        queue.append("persist-then-remove")
        vm.drainSharedQueue()

        // Whenever the queue is observed empty, the bookmark must already be stored.
        let ok = await eventually { queue.items.isEmpty }
        let got = await texts(env, userId: uid)
        vm.close()
        #expect(ok)
        #expect(got == ["persist-then-remove"], "queue emptied before the bookmark was persisted: \(got)")
    }

    @Test("the queue is bounded: oldest dropped past the cap, payloads truncated")
    func queueIsBounded() {
        let queue = isolatedQueue()
        for index in 0..<(PendingShareQueue.maxEntries + 10) {
            queue.append("share \(index)")
        }
        #expect(queue.items.count == PendingShareQueue.maxEntries)
        #expect(queue.items.first == "share 10", "oldest entries are dropped first")
        #expect(queue.items.last == "share \(PendingShareQueue.maxEntries + 9)")

        let huge = String(repeating: "x", count: PendingShareQueue.maxPayloadLength + 500)
        queue.append(huge)
        #expect(queue.items.last?.count == PendingShareQueue.maxPayloadLength)
    }

    @Test("removeFirst consumes exactly one of identical payloads")
    func removeFirstConsumesOne() {
        let queue = isolatedQueue()
        queue.append("same")
        queue.append("other")
        queue.append("same")
        queue.removeFirst("same")
        #expect(queue.items == ["other", "same"])
        queue.removeFirst("absent")
        #expect(queue.items == ["other", "same"])
    }
}
