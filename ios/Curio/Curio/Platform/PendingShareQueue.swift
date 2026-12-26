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

/// What the share extension may enqueue. Pure: no UIKit, no logging, no App Group I/O.
///
/// A loaded string is kept when it is plain text, or an `http`/`https` URL with a non-empty host.
/// `URL` treats the word before ":" as a scheme, so "TODO: buy milk" and "C:\Users\a" are plain
/// text, not links. A link is a string that contains "://" or uses the `file`, `javascript`, or
/// `data` scheme. The saved text is the trimmed input — never rewritten.
enum ShareIntake {
    /// Stable `NSError` domain for `cancelRequest(withError:)`. Not a payload key.
    static let cancelErrorDomain = "CurioShare"
    /// `nothingSavedError()` code. The description is the user-facing text; the code is not a wire key.
    static let nothingSavedCode = 1

    enum Piece: Equatable, Sendable {
        /// A loaded URL `absoluteString` or plain-text string, before accept/reject.
        case text(String)
        /// The provider load failed (including a URL load whose plain-text fallback also failed).
        case failed
    }

    enum Outcome: Equatable, Sendable {
        /// Enqueue this payload, then `completeRequest`.
        case save(String)
        /// Enqueue nothing and cancel. Do not `completeRequest`.
        case refuse
    }

    /// `true` when `raw`, after trimming, may be queued. Returns the trimmed original, not a
    /// normalized URL.
    static func acceptedText(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let url = URL(string: trimmed), let scheme = url.scheme, !scheme.isEmpty else {
            return trimmed
        }
        let lowercased = scheme.lowercased()
        // "TODO:" and "C:\..." parse as schemes but are notes the app already stores.
        // file/javascript/data are links even without "://".
        let isLink = trimmed.contains("://")
            || lowercased == "file"
            || lowercased == "javascript"
            || lowercased == "data"
        guard isLink else { return trimmed }
        switch lowercased {
        case "http", "https":
            guard let host = url.host, !host.isEmpty else { return nil }
            return trimmed
        default:
            return nil
        }
    }

    /// Trim, drop empties and rejected links, order-preserving distinct, join with newline, trim.
    /// One copy of the Android `handleSendIntent` pipeline, shared with the extension.
    static func assemble(_ fragments: [String]) -> String? {
        var seen = Set<String>()
        var ordered: [String] = []
        for raw in fragments {
            guard let trimmed = acceptedText(raw) else { continue }
            guard seen.insert(trimmed).inserted else { continue }
            ordered.append(trimmed)
        }
        let payload = ordered.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return payload.isEmpty ? nil : payload
    }

    /// Accepts pieces in order. `.save` when at least one fragment remains. `.refuse` when nothing
    /// accepted remains (a failure, a rejected link, or no pieces). The extension calls this only
    /// when the share offered at least one provider; an empty offer completes without enqueue and
    /// does not come through here.
    static func decide(_ pieces: [Piece]) -> Outcome {
        var raws: [String] = []
        raws.reserveCapacity(pieces.count)
        for piece in pieces {
            if case .text(let raw) = piece {
                raws.append(raw)
            }
        }
        guard let payload = assemble(raws) else { return .refuse }
        return .save(payload)
    }

    /// Cancel error when nothing was saved. `userInfo` carries the description only — never the
    /// shared text or a URL.
    static func nothingSavedError() -> NSError {
        NSError(
            domain: cancelErrorDomain,
            code: nothingSavedCode,
            userInfo: [NSLocalizedDescriptionKey: "Nothing was saved."]
        )
    }
}
