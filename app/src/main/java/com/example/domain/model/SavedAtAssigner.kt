package com.example.domain.model

/**
 * Assigns `savedAt` from X's bookmark order (most recently bookmarked first). Rows already in the
 * store keep the `savedAt` they have, including `0`.
 *
 * Line-for-line port of iOS `SavedAtAssigner.swift` — keep the two in lock-step. Values are unique
 * per call (a collision steps by one millisecond) so a page keeps X's order even though every row
 * is stamped within the same instant.
 */
object SavedAtAssigner {
    /**
     * @param orderedIds one or more X pages, most recently bookmarked first.
     * @param existingSavedAt stored values for ids that already exist. Missing ids are new.
     * @param now current time in Unix milliseconds.
     * @param loadingOlder "Load Older", or a page after the first of a full sync.
     * @return a `savedAt` for every id in [orderedIds] (existing ids map to their stored value).
     */
    fun assign(
        orderedIds: List<String>,
        existingSavedAt: Map<String, Long>,
        now: Long,
        loadingOlder: Boolean
    ): Map<String, Long> {
        val result = HashMap<String, Long>(orderedIds.size)
        val used = existingSavedAt.values.filterTo(HashSet()) { it != 0L }
        val newest = used.maxOrNull()
        val oldest = used.minOrNull()
        val fullAnchor = maxOf(now, newest?.let { it + 1 } ?: now)
        val olderCeiling = oldest ?: now

        fun firstFreeAtOrBelow(cap: Long): Long {
            var candidate = cap
            while (candidate in used) candidate -= 1
            return candidate
        }

        fun firstFreeAtOrAbove(floor: Long): Long {
            var candidate = floor
            while (candidate in used) candidate += 1
            return candidate
        }

        var previous: Long? = null
        var leading = true
        for (id in orderedIds) {
            val stored = existingSavedAt[id]
            if (stored != null) {
                result[id] = stored
                if (stored != 0L) previous = stored
                leading = false
                continue
            }
            val prior = previous
            val value = when {
                prior != null -> firstFreeAtOrBelow(prior - 1)
                loadingOlder -> firstFreeAtOrBelow(olderCeiling - 1)
                leading -> firstFreeAtOrAbove(fullAnchor)
                else -> firstFreeAtOrBelow(fullAnchor - 1)
            }
            result[id] = value
            used.add(value)
            previous = value
            leading = false
        }
        return result
    }
}
