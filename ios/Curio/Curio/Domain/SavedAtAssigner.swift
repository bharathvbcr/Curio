import Foundation

/// Assigns `savedAt` from X's bookmark order (most recently bookmarked first).
/// Rows already in the store keep the `savedAt` they have, including `0`.
///
/// Android mirrors this line for line in `domain/model/SavedAtAssigner.kt` — change both together.
enum SavedAtAssigner {
    /// - Parameters:
    ///   - orderedIds: one or more X pages, most recently bookmarked first.
    ///   - existingSavedAt: stored values for ids that already exist. Missing ids are new.
    ///   - now: current time in Unix milliseconds.
    ///   - loadingOlder: "Load Older", or a page after the first of a full sync.
    static func assign(
        orderedIds: [String],
        existingSavedAt: [String: Int64],
        now: Int64,
        loadingOlder: Bool
    ) -> [String: Int64] {
        var result: [String: Int64] = [:]
        var used = Set(existingSavedAt.values.filter { $0 != 0 })
        let known = used
        let newest = known.max()
        let oldest = known.min()
        let fullAnchor = max(now, (newest.map { $0 + 1 } ?? now))
        let olderCeiling = oldest ?? now

        func firstFree(atOrBelow cap: Int64) -> Int64 {
            var candidate = cap
            while used.contains(candidate) { candidate -= 1 }
            return candidate
        }
        func firstFree(atOrAbove floor: Int64) -> Int64 {
            var candidate = floor
            while used.contains(candidate) { candidate += 1 }
            return candidate
        }

        var previous: Int64?
        var leading = true
        for id in orderedIds {
            if existingSavedAt[id] != nil {
                let kept = existingSavedAt[id] ?? 0
                result[id] = kept
                if kept != 0 { previous = kept }
                leading = false
                continue
            }
            let value: Int64
            if let previous {
                value = firstFree(atOrBelow: previous - 1)
            } else if loadingOlder {
                value = firstFree(atOrBelow: olderCeiling - 1)
            } else if leading {
                value = firstFree(atOrAbove: fullAnchor)
            } else {
                value = firstFree(atOrBelow: fullAnchor - 1)
            }
            result[id] = value
            used.insert(value)
            previous = value
            leading = false
        }
        return result
    }
}
