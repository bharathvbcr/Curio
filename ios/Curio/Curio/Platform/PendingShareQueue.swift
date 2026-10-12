import Foundation

/// The persisted FIFO of shared-text payloads handed from the Share Extension to the main app.
///
/// One canonical owner for the queue's rules, compiled into BOTH the app and the extension (the
/// extension's `sources` lists this file) so the cap can't drift between the writer and the reader:
///
/// - **Bounded.** At most `maxEntries` payloads are kept; appending past the cap drops the OLDEST
///   (a flood of shares before the app ever foregrounds must not grow the App Group plist without
///   bound). A single payload is truncated to `maxPayloadLength` characters.
/// - **Durable until ingested.** The reader removes a payload only after the bookmark it became was
///   persisted (`removeFirst(_:)`), so killing the app mid-drain, or draining while signed out,
///   does not drop queued payloads. The cost is at-least-once delivery: a kill between the bookmark
///   write and the removal re-ingests that one payload on the next drain.
/// - **Not lossless across processes.** Every mutation is a read-modify-write of App Group
///   UserDefaults, which is not atomic between the extension and the app, so an append that lands
///   in the instant the app rewrites the queue can be lost (the cap's oldest-drop is silent too).
///
/// The key and suite name are a hand-off contract with `CurioShareExtension.entitlements` /
/// `Curio.entitlements`; renaming either silently breaks sharing.
struct PendingShareQueue: @unchecked Sendable {
    static let appGroupIdentifier = "group.com.curio.app"
    static let defaultsKey = "pendingShares"
    static let maxEntries = 50
    static let maxPayloadLength = 50_000

    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults, key: String = PendingShareQueue.defaultsKey) {
        self.defaults = defaults
        self.key = key
    }

    /// The App Group queue; `nil` only when the suite itself is unavailable.
    static func appGroup() -> PendingShareQueue? {
        UserDefaults(suiteName: appGroupIdentifier).map { PendingShareQueue(defaults: $0) }
    }

    /// Pending payloads, oldest first.
    var items: [String] { defaults.stringArray(forKey: key) ?? [] }

    func append(_ payload: String) {
        defaults.set(Self.bounded(items, appending: payload), forKey: key)
    }

    /// Removes the oldest occurrence of `payload` (identical payloads can legitimately be queued
    /// twice; each ingest consumes exactly one).
    func removeFirst(_ payload: String) {
        var queue = items
        guard let index = queue.firstIndex(of: payload) else { return }
        queue.remove(at: index)
        if queue.isEmpty {
            defaults.removeObject(forKey: key)
        } else {
            defaults.set(queue, forKey: key)
        }
    }

    /// Pure cap logic: truncate the payload, append, drop oldest beyond `maxEntries`.
    static func bounded(_ queue: [String], appending payload: String) -> [String] {
        var next = queue
        next.append(String(payload.prefix(maxPayloadLength)))
        if next.count > maxEntries {
            next.removeFirst(next.count - maxEntries)
        }
        return next
    }
}
