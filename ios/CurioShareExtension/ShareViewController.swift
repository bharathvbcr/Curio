//
//  ShareViewController.swift
//  CurioShareExtension
//
//  Share Extension receiver — the iOS analogue of the Android `MainActivity.handleSendIntent`
//  (`Intent.ACTION_SEND`, `text/plain`) path. Where Android combines the optional share
//  *subject* (e.g. an article title) with the shared *body* and routes it straight through
//  `BookmarkViewModel.captureSharedText(...)`, iOS runs the share sheet in a **separate
//  process** that cannot touch the main app's ViewModel / SwiftData store. So this extension
//  only ever does the cheap, side-effect-free half of the work:
//
//    1. Extract the shared URL(s) and/or plain text from the `NSItemProvider` attachments.
//    2. `ShareIntake.decide` keeps plain text and http(s) links only, then joins them the way
//       Android's `handleSendIntent` does (trim → drop empty → `distinct` → join with "\n" → trim).
//    3. Append a non-empty payload to the **App-Group** `UserDefaults` FIFO (`pendingShares`)
//       and complete the request. If every fragment was rejected or failed to load, enqueue
//       nothing and cancel — do not report success.
//
//  The main app drains `pendingShares` on `scenePhase == .active` (see `CurioApp` /
//  `AppEnvironment` → `BookmarkViewModel.captureSharedText`), which performs all the real
//  ingestion (URL/title extraction, persist, primary-source resolution, cloud mirror) or
//  defers it until sign-in. Per DEPENDENCIES.md the extension does **no** Firestore / AI /
//  network work — it has a tight memory / wall-clock budget and is purely a queue producer.
//
//  CONVENTIONS honored:
//   • Persistence-key stability — the App-Group suite name and `pendingShares` key are a
//     stable wire contract shared with the main app's drain; never rename.
//   • Secret/log hygiene — nothing here logs Authorization or bodies; payloads are user text
//     only and never logged.
//   • iOS-26-only APIs gated behind `#available` with a documented fallback.
//

import UIKit
import UniformTypeIdentifiers
import CoreTransferable

/// Receives web URLs (`public.url`, not `public.file-url`) and `public.plain-text` shares,
/// rebuilds the Android `subject\nbody` payload, and enqueues it for the main app.
///
/// Declared as the `NSExtensionPrincipalClass` in the extension `Info.plist`
/// (`$(PRODUCT_MODULE_NAME).ShareViewController`).
final class ShareViewController: UIViewController {

    // MARK: - App-Group hand-off contract (shared with the main app's drain)

    /// App Group identifier — MUST match `CurioShareExtension.entitlements` *and*
    /// the main app's `Curio.entitlements` (`group.com.curio.app`). Renaming this
    /// silently breaks the share hand-off.
    static let appGroupIdentifier = PendingShareQueue.appGroupIdentifier

    /// Key under which the FIFO array of pending shared-text payloads lives in the
    /// App-Group `UserDefaults`. The main app ingests each entry (removing it only once the
    /// bookmark is persisted) via `BookmarkViewModel.drainSharedQueue()`. The queue rules live in
    /// `PendingShareQueue`, compiled into both targets.
    static let pendingSharesKey = PendingShareQueue.defaultsKey

    // MARK: - Type identifiers we accept (mirrors the Info.plist activation rule)

    private static let urlType = UTType.url.identifier         // "public.url"
    private static let plainTextType = UTType.plainText.identifier  // "public.plain-text"

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        // No custom compose UI: this is a frictionless "tap → saved" capture, matching
        // Android's silent ingest + Toast. We process attachments and dismiss.
        handleSharedItems()
    }

    // MARK: - Extraction

    private func handleSharedItems() {
        let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        let providers = items.flatMap { ($0.attachments ?? []) }

        guard !providers.isEmpty else {
            // Nothing was offered. Dismiss without enqueue and without claiming a failed save.
            complete()
            return
        }

        // Each provider yields one piece, in arrival order: a URL absoluteString, plain text,
        // or `.failed` when the load produced nothing. `ShareIntake` drops file/data/javascript
        // URLs (and any other non-http(s) scheme) and joins what remains. A single share can
        // carry several attachments (a title plus a URL), so we await all of them first.
        let group = DispatchGroup()
        var pieces = [ShareIntake.Piece](repeating: .failed, count: providers.count)
        // Completion callbacks fire on arbitrary queues; serialize writes to `pieces`.
        let lock = NSLock()

        for (index, provider) in providers.enumerated() {
            group.enter()
            loadFragment(from: provider) { piece in
                lock.lock()
                pieces[index] = piece
                lock.unlock()
                group.leave()
            }
        }

        group.notify(queue: .main) { [weak self] in
            guard let self else { return }
            switch ShareIntake.decide(pieces) {
            case .save(let payload):
                Self.enqueue(payload: payload)
                self.complete()
            case .refuse:
                self.cancelBecauseNothingSaved()
            }
        }
    }

    /// Loads one piece from a provider. URL is preferred over plain text when a provider
    /// conforms to both (a browser share surfaces the link rather than a truncated preview).
    /// A file URL is still delivered as `.text` so `ShareIntake` can reject it — a silent nil
    /// here used to look like success. URL load failure falls back to plain text; if that
    /// also fails the piece is `.failed`.
    private func loadFragment(from provider: NSItemProvider,
                              completion: @escaping (ShareIntake.Piece) -> Void) {
        if provider.hasItemConformingToTypeIdentifier(Self.urlType) {
            loadURL(from: provider) { url in
                if let url {
                    completion(.text(url.absoluteString))
                } else {
                    self.loadPlainText(from: provider) { text in
                        completion(text.map(ShareIntake.Piece.text) ?? .failed)
                    }
                }
            }
        } else if provider.hasItemConformingToTypeIdentifier(Self.plainTextType) {
            loadPlainText(from: provider) { text in
                completion(text.map(ShareIntake.Piece.text) ?? .failed)
            }
        } else {
            completion(.failed)
        }
    }

    private func loadURL(from provider: NSItemProvider,
                         completion: @escaping (URL?) -> Void) {
        // `loadTransferable(type:)` (iOS 16+) is the modern path; gate the iOS-26 build behind
        // availability for documentation parity and fall back to the legacy `loadItem` API.
        if #available(iOS 16.0, *) {
            _ = provider.loadTransferable(type: URL.self) { result in
                switch result {
                case .success(let url):
                    completion(url)
                case .failure:
                    completion(nil)
                }
            }
        } else {
            provider.loadItem(forTypeIdentifier: Self.urlType, options: nil) { item, _ in
                if let url = item as? URL {
                    completion(url)
                } else if let data = item as? Data,
                          let str = String(data: data, encoding: .utf8),
                          let url = URL(string: str.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    completion(url)
                } else {
                    completion(nil)
                }
            }
        }
    }

    private func loadPlainText(from provider: NSItemProvider,
                               completion: @escaping (String?) -> Void) {
        provider.loadItem(forTypeIdentifier: Self.plainTextType, options: nil) { item, _ in
            if let text = item as? String {
                completion(text)
            } else if let url = item as? URL {
                completion(url.absoluteString)
            } else if let data = item as? Data,
                      let str = String(data: data, encoding: .utf8) {
                completion(str)
            } else {
                completion(nil)
            }
        }
    }

    // MARK: - Enqueue into the App Group

    /// Appends `payload` to the App-Group `pendingShares` FIFO queue. The main app drains it on
    /// `.active` and removes each payload only after the bookmark is persisted. The queue is
    /// bounded (`PendingShareQueue.maxEntries`, oldest dropped first; each payload truncated to
    /// `PendingShareQueue.maxPayloadLength`) so a burst of shares while the app is never opened
    /// can't grow the App-Group plist without limit. Best-effort: if the suite is unavailable the
    /// share is silently dropped (no crash inside the extension sandbox).
    static func enqueue(payload: String) {
        PendingShareQueue.appGroup()?.append(payload)
    }

    // MARK: - Completion

    private func complete() {
        extensionContext?.completeRequest(returningItems: [], completionHandler: nil)
    }

    /// The share offered attachments and none of them were saved. Cancel so the host is not
    /// told the share succeeded. The error names no URL and no payload.
    private func cancelBecauseNothingSaved() {
        extensionContext?.cancelRequest(withError: ShareIntake.nothingSavedError())
    }
}
