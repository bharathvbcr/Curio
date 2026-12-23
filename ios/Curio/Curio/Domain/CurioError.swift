import Foundation

/// X rate-limit signal. Ports the Android `RateLimitException` concept (referenced by the Repository
/// and surfaced to the UI as a countdown — CONVENTIONS §3, §4).
///
/// `resetTimeSeconds` is the **seconds remaining** until the window resets, kept as `Int64` (not
/// `Int`) to avoid overflow. The Repository derives it from the `x-rate-limit-reset` header: an
/// absolute-epoch value (`> 1_000_000`) becomes the remaining delta, a small value is taken as
/// already-relative, with a `900`-second fallback (see the Repository's rate-limit header parsing).
struct RateLimitError: Error, Equatable {
    let resetTimeSeconds: Int64

    init(resetTimeSeconds: Int64) {
        self.resetTimeSeconds = resetTimeSeconds
    }
}

extension RateLimitError: LocalizedError {
    var errorDescription: String? {
        "Rate limited. Resets at \(resetTimeSeconds)s."
    }
}
