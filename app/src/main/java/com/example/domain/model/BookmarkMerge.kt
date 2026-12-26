package com.example.domain.model

/**
 * Folds duplicate rows into one keeper. Curation is never dropped.
 *
 * The single owner of the fold rules on Android; a line-for-line port of iOS
 * `BookmarkMerge.swift` (`ios/Curio/Curio/Domain/BookmarkMerge.swift`) — change both together.
 * Rules, in member order `[keeper] + duplicates`:
 *
 * - Identity (`id`, `text`, `createdAt`, `userId`) is the keeper's.
 * - `notes`: every member's note, trimmed, blanks skipped, exact repeats dropped, joined with
 *   [NOTE_SEPARATOR]; `null` when nobody has one.
 * - `tags`: union, trimmed, blanks skipped, de-duplicated case-insensitively, first casing wins.
 * - `spaceId`: the keeper's, else the first non-empty one among the duplicates.
 * - `isFavorite`, `isSavedForLater`, `isOcrScheduled`, `isAnalyzed`, `isDeepAnalyzed`: any member.
 * - `savedAt`: the earliest non-zero value, `0` when every member is unset.
 * - `referenceCount`: sum of `max(count, 0)`, floored at 1.
 * - Source block (`sourceType`/`sourceId`/`sourceTitle`/`sourceAuthors`/`sourceAbstract`/
 *   `sourceExtra`, plus `title`/`url`): taken together from the most complete member (a score
 *   per populated field; the first member wins ties), with `title`/`url` falling back to the keeper's.
 * - `summary`: the keeper's, else the first non-empty duplicate summary.
 * - `ocrText`, `deepSummary`: the longest (the first of equal length).
 * - `category`, `imageUrl`, `entities`, `authorName`, `authorUsername`, `imageAltText`: the
 *   keeper's, else the first duplicate's.
 *
 * Which rows are duplicates of each other is decided by [sourceKey], the Kotlin twin of iOS
 * `DuplicateDetector.sourceKey` (`ios/Curio/Curio/Intelligence/DuplicateDetector.swift`): the same
 * `(sourceType, Hugging Face kind, trimmed sourceId)`.
 *
 * Divergence to know about: Swift measures "longest" in grapheme clusters, Kotlin in UTF-16 units.
 * Not part of the rules: `embedding` is entity-only (not on [Bookmark]); the repository carries it.
 */
object BookmarkMerge {
    const val NOTE_SEPARATOR = "\n\n"

    private const val KEY_SEPARATOR = '\u001f'
    private const val HUGGING_FACE = "HUGGING_FACE"

    /**
     * Identity of a row's primary source, or null when it has none (blank id). The source type is
     * part of the key because ids collide across types (`acme/widget` is both a GitHub repo and a
     * Hugging Face model). Hugging Face datasets and spaces share the type and the `org/name` shape
     * with models and the data model does not record which one a row is, so the link's `/datasets/`
     * or `/spaces/` prefix is the only evidence; a row whose link says neither keys as a model.
     * Rows with no type key under the empty type, so they group only with each other.
     */
    fun sourceKey(sourceType: String?, sourceId: String?, url: String?): String? {
        val id = sourceId?.let(::trimLikeSwift)?.takeIf { it.isNotEmpty() } ?: return null
        return "${sourceType.orEmpty()}$KEY_SEPARATOR${huggingFaceKind(sourceType, url)}$KEY_SEPARATOR$id"
    }

    /**
     * Swift's `CharacterSet.whitespacesAndNewlines`, which iOS `sourceKey` trims with, enumerated
     * over the BMP: U+0009-000D, 0020, 0085, 00A0, 1680, 2000-200B, 2028, 2029, 202F, 205F, 3000.
     * Kotlin's `trim()` is not the same set (it also strips U+001C-001F and keeps U+0085 and U+200B),
     * so rows could group here that iOS keeps apart.
     */
    private fun isSwiftWhitespaceOrNewline(c: Char): Boolean =
        c in '\u0009'..'\u000D' || c == ' ' || c == '\u0085' || c == ' ' || c == ' ' ||
            c in ' '..'​' || c == ' ' || c == ' ' || c == ' ' || c == ' ' ||
            c == '　'

    private fun trimLikeSwift(s: String): String = s.trim(::isSwiftWhitespaceOrNewline)

    private fun huggingFaceKind(sourceType: String?, url: String?): String {
        if (sourceType != HUGGING_FACE) return ""
        val link = url?.let(::trimLikeSwift)?.takeIf { it.isNotEmpty() } ?: return ""
        val absolute = when {
            link.startsWith("//") -> "https:$link"
            "://" in link -> link
            else -> "https://$link"
        }
        val uri = try { java.net.URI(absolute) } catch (e: java.net.URISyntaxException) { return "" }
        // iOS normalizedURL yields nothing for any scheme but http(s), so no kind is read from one.
        val scheme = uri.scheme?.lowercase()
        if (scheme != "http" && scheme != "https") return ""
        val host = uri.host?.lowercase() ?: return ""
        if (host != "huggingface.co" && !host.endsWith(".huggingface.co")) return ""
        val first = uri.path.orEmpty().split('/').firstOrNull { it.isNotEmpty() }.orEmpty()
        return if (first == "datasets" || first == "spaces") first else ""
    }

    fun fold(keeper: Bookmark, duplicates: List<Bookmark>): Bookmark {
        val others = duplicates.filter { it.id != keeper.id }
        if (others.isEmpty()) return keeper
        val members = listOf(keeper) + others
        val source = mostCompleteSource(members)
        return Bookmark(
            id = keeper.id,
            text = keeper.text,
            createdAt = keeper.createdAt,
            userId = keeper.userId,
            title = source.title ?: keeper.title,
            url = source.url ?: keeper.url,
            summary = keeper.summary ?: others.firstNotNullOfOrNull { it.summary?.takeIf(String::isNotEmpty) },
            tags = uniqueTags(members),
            category = keeper.category ?: others.firstNotNullOfOrNull { it.category },
            imageUrl = keeper.imageUrl ?: others.firstNotNullOfOrNull { it.imageUrl },
            ocrText = longest(keeper.ocrText, others.mapNotNull { it.ocrText }),
            isOcrScheduled = members.any { it.isOcrScheduled },
            isAnalyzed = members.any { it.isAnalyzed },
            sourceType = source.sourceType,
            sourceId = source.sourceId,
            sourceTitle = source.sourceTitle,
            sourceAuthors = source.sourceAuthors,
            sourceAbstract = source.sourceAbstract,
            sourceExtra = source.sourceExtra,
            referenceCount = maxOf(members.sumOf { maxOf(it.referenceCount, 0) }, 1),
            entities = keeper.entities ?: others.firstNotNullOfOrNull { it.entities },
            isDeepAnalyzed = members.any { it.isDeepAnalyzed },
            deepSummary = longest(keeper.deepSummary, others.mapNotNull { it.deepSummary }),
            isFavorite = members.any { it.isFavorite },
            isSavedForLater = members.any { it.isSavedForLater },
            authorName = keeper.authorName ?: others.firstNotNullOfOrNull { it.authorName },
            authorUsername = keeper.authorUsername ?: others.firstNotNullOfOrNull { it.authorUsername },
            imageAltText = keeper.imageAltText ?: others.firstNotNullOfOrNull { it.imageAltText },
            spaceId = keeper.spaceId ?: others.firstNotNullOfOrNull { it.spaceId?.takeIf(String::isNotEmpty) },
            notes = joinedNotes(members),
            savedAt = members.map { it.savedAt }.filter { it != 0L }.minOrNull() ?: 0L
        )
    }

    private fun joinedNotes(members: List<Bookmark>): String? {
        val seen = HashSet<String>()
        val parts = ArrayList<String>()
        for (member in members) {
            val note = member.notes?.trim()?.takeIf { it.isNotEmpty() } ?: continue
            if (seen.add(note)) parts += note
        }
        return if (parts.isEmpty()) null else parts.joinToString(NOTE_SEPARATOR)
    }

    private fun uniqueTags(members: List<Bookmark>): List<String> {
        val seen = HashSet<String>()
        val tags = ArrayList<String>()
        for (member in members) {
            for (raw in member.tags) {
                val tag = raw.trim()
                if (tag.isEmpty()) continue
                if (seen.add(tag.lowercase())) tags += tag
            }
        }
        return tags
    }

    private fun longest(first: String?, rest: List<String>): String? =
        (listOfNotNull(first) + rest).maxByOrNull { it.length }

    private class SourcePick(val member: Bookmark, val score: Int) {
        val sourceType get() = member.sourceType
        val sourceId get() = member.sourceId
        val sourceTitle get() = member.sourceTitle
        val sourceAuthors get() = member.sourceAuthors
        val sourceAbstract get() = member.sourceAbstract
        val sourceExtra get() = member.sourceExtra
        val title get() = member.title
        val url get() = member.url
    }

    private fun mostCompleteSource(members: List<Bookmark>): SourcePick {
        var best: SourcePick? = null
        for (member in members) {
            var score = 0
            if (member.sourceType != null) score += 4
            if (nonEmpty(member.sourceId)) score += 4
            if (nonEmpty(member.sourceTitle)) score += 2
            if (nonEmpty(member.sourceAuthors)) score += 2
            if (nonEmpty(member.sourceAbstract)) score += 2
            if (nonEmpty(member.sourceExtra)) score += 1
            if (nonEmpty(member.title)) score += 1
            if (nonEmpty(member.url)) score += 1
            if (best == null || score > best.score) best = SourcePick(member, score)
        }
        return checkNotNull(best) { "fold requires at least the keeper" }
    }

    private fun nonEmpty(value: String?): Boolean = value != null && value.isNotBlank()
}
