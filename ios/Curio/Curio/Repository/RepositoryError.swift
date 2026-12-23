import Foundation

/// Repository-layer error definitions. Ports the implicit "sync failed" fall-through in
/// `data/repo/BookmarkRepositoryImpl.kt`.
///
/// CONVENTIONS §3 ("Error model — sealed enums"): `RateLimitError` is the ONE typed failure the
/// Repository surfaces to the UI (besides `AuthRepository.completeLogin`). It is declared in the
/// Domain module (`Domain/CurioError.swift`) and referenced directly by callers; this file defines
/// the repository-local `SyncError` used as the final `Result.failure(...)` fall-through value when
/// no more specific error is available.

/// Repository-local sync failures. Mirrors the Kotlin `Result.failure(...)` paths that did not carry
/// a more specific cause.
///
/// In `syncBookmarks` the Kotlin code's final `else -> Result.failure(lastError ?: Exception("Sync
/// failed"))` collapses to: rethrow `lastError` when present, else throw `SyncError.failed`. The
/// `RateLimitError` 429 path and the X-authoritative `xSyncError` rethrow are handled directly in the
/// implementation (they carry their own typed error), so this enum only covers the generic
/// fall-through.
enum SyncError: Error, LocalizedError {
    /// The generic "Sync failed" fall-through (`lastError == nil`). Mirrors the Kotlin
    /// `Exception("Sync failed")` message verbatim for parity.
    case failed

    var errorDescription: String? {
        switch self {
        case .failed:
            return "Sync failed"
        }
    }
}
