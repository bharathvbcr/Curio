import Foundation
import Observation
import os

/// Manages the downloadable on-device EmbeddingGemma model (LiteRT/Core ML weights + SentencePiece
/// tokenizer). Ports `class EmbeddingModelManager` from `data/embedding/EmbeddingModelManager.kt`.
///
/// The ~180 MB model is **not** bundled in the app; the user opts in to the download. The source repo
/// (`litert-community/embeddinggemma-300m`) is gated under the Gemma license, so an unauthenticated
/// fetch may be rejected. `download(overrideToken:)` accepts an optional bearer token; a 401/403
/// surfaces a clear "gated" hint.
///
/// iOS mapping (DESIGN §6 / CONVENTIONS):
/// - Storage moves from Android's external files dir to **Application Support** (`models/`).
/// - State becomes `@Observable` (`ModelState`) so SwiftUI tracks it directly (replaces `StateFlow`).
/// - Download uses `URLSession.bytes(for:)` streaming to a `.part` file, then an **atomic move** into
///   place (replaces the OkHttp byte-stream + `renameTo`).
/// - Token resolution order is preserved (BYOK): a freshly pasted token wins (persisted only once a
///   download it authenticated has succeeded), then a previously saved token, then `nil` — no token
///   ships in the app bundle.
/// - `MIN_MODEL_BYTES` size floor guards against a truncated / HTML error page being mistaken for the
///   model; the tokenizer is fetched **first** so we fail fast on auth/network before the big file.
///
/// `@MainActor` so the `@Observable` state mutations are isolated to the main actor. The byte loop
/// and the file writes run in a `nonisolated` function; progress hops back here. The disk helpers
/// are `nonisolated`.
@Observable
@MainActor
final class EmbeddingModelManager {

    /// Mirrors the Kotlin `sealed interface State`.
    enum ModelState: Equatable {
        /// Model files not present — the on-device path is unavailable.
        case absent
        /// Download in progress. `fraction` is 0...1 across both files; `label` is a human note.
        case downloading(fraction: Double, label: String)
        /// Both files present — on-device embedding can run.
        case ready
        case failed(String)
    }

    private let tokenStore: TokenStore
    @ObservationIgnored private nonisolated let logger = Logger(subsystem: "com.curio.app", category: "EmbeddingModelManager")

    /// Observable download/availability state. Seeded from disk at construction.
    private(set) var state: ModelState

    /// Serializes downloads: a double-tapped DOWNLOAD/RETRY, or a trigger from both the Settings
    /// card and the feed sheet, would otherwise run two tasks writing the same ".part" temp file
    /// and both renaming it onto the model path — corrupting the weights on disk. The flag is the
    /// `@MainActor` analogue of the Kotlin `Mutex.tryLock()`: a concurrent re-trigger is ignored
    /// rather than queued behind the in-flight download.
    private var isDownloadInFlight = false

    init(tokenStore: TokenStore) {
        self.tokenStore = tokenStore
        self.state = Self.isReadyOnDisk() ? .ready : .absent
    }

    // MARK: - Disk layout (nonisolated — pure FS helpers)

    /// `Application Support/models/` (created on demand). Mirrors Android's `models` subdir.
    nonisolated static func modelDir() -> URL {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )) ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("models", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    nonisolated static func modelFileURL() -> URL { modelDir().appendingPathComponent(MODEL_FILE) }
    nonisolated static func tokenizerFileURL() -> URL { modelDir().appendingPathComponent(TOKENIZER_FILE) }

    nonisolated func modelFileURL() -> URL { Self.modelFileURL() }
    nonisolated func tokenizerFileURL() -> URL { Self.tokenizerFileURL() }

    /// True when both the weights and tokenizer are present and non-empty. Port of `isReady()`.
    nonisolated static func isReadyOnDisk() -> Bool {
        let fm = FileManager.default
        let model = modelFileURL()
        let tokenizer = tokenizerFileURL()
        let modelOk = fm.fileExists(atPath: model.path) && fileSize(model) > MIN_MODEL_BYTES
        let tokenizerOk = fm.fileExists(atPath: tokenizer.path) && fileSize(tokenizer) > 0
        return modelOk && tokenizerOk
    }

    /// Instance accessor for `isReady` (used by `EmbeddingAvailability`).
    nonisolated func isReady() -> Bool { Self.isReadyOnDisk() }

    nonisolated static func fileSize(_ url: URL) -> Int64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// Re-derive state from disk (e.g. after a side-loaded file). Port of `refresh()`.
    func refresh() {
        state = Self.isReadyOnDisk() ? .ready : .absent
    }

    // MARK: - Download

    /// Downloads the tokenizer (small) then the weights (large), reporting combined progress. Safe to
    /// call again after a failure — partial files are overwritten. Returns `true` on success. Port of
    /// `suspend fun download(overrideToken:)`.
    @discardableResult
    func download(overrideToken: String? = nil) async -> Bool {
        if Self.isReadyOnDisk() {
            state = .ready
            return true
        }

        // Ignore a re-entrant call while a download is already running (see `isDownloadInFlight`).
        // The in-flight task keeps driving `state`, so the UI is unaffected by the ignored tap.
        if isDownloadInFlight {
            logger.debug("Download already in progress; ignoring re-entrant request")
            return false
        }
        isDownloadInFlight = true
        defer { isDownloadInFlight = false }

        // Resolve the HF access token (BYOK): a freshly pasted one wins (and is persisted once the
        // download succeeds, so it's entered once), then a previously saved token. No token ships
        // in the app bundle, so `nil` is possible — fine for an ungated mirror; gated repos surface
        // a clear 401/403 hint below.
        //
        // Trim first: tokens pasted from the HF site routinely carry a trailing newline or spaces.
        // Left intact, that whitespace produces an illegal "Bearer …" header value, so the download
        // dies with a confusing error instead of authenticating — and the tainted value would
        // otherwise be persisted and reused on every retry. Trimming on both the fresh and the
        // saved path also self-heals a previously stored tainted token.
        let pasted = overrideToken?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let savedToken = await tokenStore.getHuggingFaceToken()?
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let authToken: String? = pasted ?? savedToken

        do {
            // Tokenizer first — tiny, lets us fail fast on auth/network before the big file.
            state = .downloading(fraction: 0, label: "Fetching tokenizer…")
            try await Self.fetch(urlString: Self.TOKENIZER_URL, dest: tokenizerFileURL(), authToken: authToken) { _ in }

            try await Self.fetch(urlString: Self.MODEL_URL, dest: modelFileURL(), authToken: authToken) { [weak self] frac in
                self?.state = .downloading(
                    fraction: frac,
                    label: "Downloading model… \(Int(frac * 100))%"
                )
            }

            if Self.isReadyOnDisk() {
                // Persist only a token we've now confirmed works, so a wrong/expired submission
                // can't poison later blank-field retries with a cached bad token.
                if let pasted {
                    do {
                        try await tokenStore.saveHuggingFaceToken(pasted)
                    } catch {
                        state = .failed("Couldn't save the Hugging Face token: \(error.localizedDescription)")
                        return false
                    }
                }
                state = .ready
                return true
            } else {
                cleanup()
                state = .failed("Downloaded files were incomplete")
                return false
            }
        } catch is CancellationError {
            cleanup()
            state = .failed("Download failed")
            return false
        } catch {
            logger.error("Model download failed: \(error.localizedDescription, privacy: .public)")
            cleanup()
            let message = (error as? DownloadError)?.message ?? error.localizedDescription
            let hint: String
            if message.contains("401") || message.contains("403") {
                hint = "Model is gated — a Hugging Face access token is required."
            } else {
                hint = message.isEmpty ? "Download failed" : message
            }
            state = .failed(hint)
            return false
        }
    }

    /// Deletes the model files and resets state. Port of `delete()`.
    func delete() {
        cleanup()
        state = .absent
    }

    private func cleanup() {
        let fm = FileManager.default
        for url in [modelFileURL(), tokenizerFileURL()] {
            try? fm.removeItem(at: url)
            try? fm.removeItem(at: url.appendingPathExtension("part"))
        }
    }

    /// `true` only for `https` whose host is a DNS name equal to `huggingface.co` or ending in
    /// `.huggingface.co`. Compared case-insensitively, after trailing DNS dots are stripped.
    /// A NUL, colon, non-ASCII character, or empty label is not a DNS name, so a suffix pasted
    /// onto one of those is refused. A lookalike (`huggingface.co.evil.com`, `evilhuggingface.co`)
    /// is refused too.
    nonisolated static func allowsModelDownloadURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https" else { return false }
        guard let rawHost = url.host else { return false }
        var host = rawHost.lowercased()
        while host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty else { return false }
        guard host.unicodeScalars.allSatisfy(isDNSHostnameScalar) else { return false }
        if host.hasPrefix(".") || host.contains("..") { return false }
        if host == "huggingface.co" { return true }
        return host.hasSuffix(".huggingface.co")
    }

    /// ASCII hostname character: letter, digit, dot, or hyphen. No other scalar is a DNS label.
    private nonisolated static func isDNSHostnameScalar(_ scalar: Unicode.Scalar) -> Bool {
        (scalar >= "a" && scalar <= "z")
            || (scalar >= "0" && scalar <= "9")
            || scalar == "."
            || scalar == "-"
    }

    /// Bytes the server claims the body will be, or `-1` when it did not say.
    /// `expectedContentLength` is not filled in for every response object that still carries a
    /// `Content-Length` header, so a known header wins when the property is missing. When both are
    /// present, the larger one is used so a smaller property cannot hide an over-cap body.
    private nonisolated static func declaredBodyLength(_ response: HTTPURLResponse) -> Int64 {
        let headerText = response.value(forHTTPHeaderField: "Content-Length")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let fromHeader = headerText.flatMap(Int64.init) ?? -1
        let fromResponse = response.expectedContentLength
        if fromHeader >= 0 && fromResponse >= 0 { return max(fromHeader, fromResponse) }
        if fromHeader >= 0 { return fromHeader }
        return fromResponse
    }

    /// Ephemeral session for one download. Request idle timeout stays 30s and the whole transfer
    /// stays 600s — do not raise either.
    nonisolated static func makeDownloadSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 600
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }

    /// Streams `urlString` to a `.part` file, then atomically moves it to `dest`.
    /// The first URL and every redirect hop must pass `allowsModelDownloadURL`. A known
    /// `Content-Length` over `maxBytes` fails before the body is read; a longer body stops as
    /// soon as one more byte would pass the cap, and the partial is deleted rather than moved.
    /// Pass `session` from tests; a nil session is created and invalidated here.
    nonisolated static func fetch(
        urlString: String,
        dest: URL,
        authToken: String?,
        session: URLSession? = nil,
        maxBytes: Int64 = MAX_MODEL_BYTES,
        onProgress: @escaping @MainActor @Sendable (Double) -> Void
    ) async throws {
        guard let url = URL(string: urlString) else {
            throw DownloadError("Invalid URL")
        }
        guard allowsModelDownloadURL(url) else {
            throw DownloadError("Refused host for \(urlString)")
        }

        let ownsSession = session == nil
        let session = session ?? makeDownloadSession()
        defer { if ownsSession { session.finishTasksAndInvalidate() } }

        var request = URLRequest(url: url)
        request.timeoutInterval = session.configuration.timeoutIntervalForRequest
        if let authToken, !authToken.isBlank {
            request.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
        }

        let (bytes, response) = try await session.bytes(for: request, delegate: ModelDownloadRedirectGuard())
        guard let http = response as? HTTPURLResponse else {
            throw DownloadError("No HTTP response for \(urlString)")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw DownloadError("HTTP \(http.statusCode) for \(urlString)")
        }
        do {
            try await writeCappedDownload(
                bytes,
                to: dest,
                maxBytes: maxBytes,
                contentLength: declaredBodyLength(http)
            ) { fraction in
                await onProgress(fraction)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        }
    }

    /// Writes `bytes` to `dest` without ever leaving a partial or a final file when the body
    /// exceeds `maxBytes`, is empty, or the task is cancelled. `contentLength` is the response's
    /// `expectedContentLength` (`-1` when the server did not send one).
    nonisolated static func writeCappedDownload<Bytes: AsyncSequence>(
        _ bytes: Bytes,
        to dest: URL,
        maxBytes: Int64,
        contentLength: Int64,
        onProgress: @escaping @Sendable (Double) async -> Void
    ) async throws where Bytes.Element == UInt8 {
        let tmp = dest.appendingPathExtension("part")
        let fm = FileManager.default
        if contentLength > maxBytes {
            try? fm.removeItem(at: tmp)
            throw DownloadError("Response of \(contentLength) bytes exceeds the \(maxBytes) byte cap")
        }

        try? fm.removeItem(at: tmp)
        guard fm.createFile(atPath: tmp.path, contents: nil) else {
            throw DownloadError("Cannot create temp file for \(dest.lastPathComponent)")
        }
        guard let handle = try? FileHandle(forWritingTo: tmp) else {
            try? fm.removeItem(at: tmp)
            throw DownloadError("Cannot open temp file for \(dest.lastPathComponent)")
        }

        var committed = false
        var closed = false
        defer {
            if !closed {
                closed = true
                try? handle.close()
            }
            if !committed {
                try? fm.removeItem(at: tmp)
            }
        }

        var buffer = Data()
        buffer.reserveCapacity(1 << 16)
        var written: Int64 = 0

        do {
            for try await byte in bytes {
                try Task.checkCancellation()
                if Self.wouldPassCap(written: written, buffered: buffer.count, extra: 1, maxBytes: maxBytes) {
                    throw DownloadError("Download exceeded the \(maxBytes) byte cap")
                }
                buffer.append(byte)
                if buffer.count >= (1 << 16) {
                    try handle.write(contentsOf: buffer)
                    written += Int64(buffer.count)
                    buffer.removeAll(keepingCapacity: true)
                    if contentLength > 0 {
                        await onProgress(Double(written) / Double(contentLength))
                    }
                }
            }
            try Task.checkCancellation()
            if !buffer.isEmpty {
                if Self.wouldPassCap(written: written, buffered: buffer.count, extra: 0, maxBytes: maxBytes) {
                    throw DownloadError("Download exceeded the \(maxBytes) byte cap")
                }
                try handle.write(contentsOf: buffer)
                written += Int64(buffer.count)
                if contentLength > 0 {
                    await onProgress(Double(written) / Double(contentLength))
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        }

        if written == 0 {
            throw DownloadError("Empty body for \(dest.lastPathComponent)")
        }

        if !closed {
            closed = true
            try handle.close()
        }
        try? fm.removeItem(at: dest)
        do {
            try fm.moveItem(at: tmp, to: dest)
        } catch {
            try fm.copyItem(at: tmp, to: dest)
            try? fm.removeItem(at: tmp)
        }
        committed = true
    }

    /// `true` when `written + buffered + extra` is greater than `maxBytes`, without trapping on overflow.
    private nonisolated static func wouldPassCap(written: Int64, buffered: Int, extra: Int64, maxBytes: Int64) -> Bool {
        if maxBytes < 0 || written > maxBytes { return true }
        let room = maxBytes - written
        if Int64(buffered) > room { return true }
        return extra > room - Int64(buffered)
    }

    /// Internal download error carrying the message used for the gated-hint substring check.
    private nonisolated struct DownloadError: Error, Sendable {
        let message: String
        init(_ message: String) { self.message = message }
    }

    // MARK: - Constants (mirror the Kotlin companion object)

    // `nonisolated` so the pure FS helpers above (also `nonisolated`) can read them; they are
    // immutable `Sendable` constants regardless of the type's `@MainActor` isolation.

    /// Local on-disk names (stable regardless of the remote filename).
    nonisolated static let MODEL_FILE = "embeddinggemma_seq256.tflite"
    nonisolated static let TOKENIZER_FILE = "sentencepiece.model"

    /// ~180 MB; guards against a truncated / HTML error page being mistaken for the model.
    nonisolated static let MIN_MODEL_BYTES: Int64 = 1_000_000

    /// `litert-community/embeddinggemma-300m` — gated under the Gemma license.
    /// The repo renamed the seq256 weights to a `_mixed-precision` suffix; the old
    /// `embeddinggemma-300M_seq256.tflite` path now 404s (mirrors Android `EmbeddingModelManager`).
    nonisolated private static let REPO = "https://huggingface.co/litert-community/embeddinggemma-300m/resolve/main"
    nonisolated static let MODEL_URL = "\(REPO)/embeddinggemma-300M_seq256_mixed-precision.tflite?download=true"
    nonisolated static let TOKENIZER_URL = "\(REPO)/sentencepiece.model?download=true"

    /// Hard stop for one response body. About twice the documented ~180 MB, so the real model
    /// fits and a hostile body does not.
    nonisolated static let MAX_MODEL_BYTES: Int64 = 384 * 1024 * 1024

    /// Approximate total download size, for the UI.
    nonisolated static let APPROX_SIZE_LABEL = "~180 MB"
}

/// Declines a redirect this download would not have started. Passing nil does not follow it.
private final class ModelDownloadRedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let url = request.url, EmbeddingModelManager.allowsModelDownloadURL(url) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

// MARK: - Blank helper (Kotlin `takeIf { it.isNotEmpty() }`)

private extension String {
    /// `nil` when empty (e.g. a whitespace-only token collapsed by trimming), else the value.
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
