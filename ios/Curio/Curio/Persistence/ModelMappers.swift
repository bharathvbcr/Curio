import Foundation
import SwiftData

/// `@Model` ↔ domain `struct` mappers (CONVENTIONS §6, §7). Kept next to the persistence layer; the
/// stores call these to convert before crossing an actor boundary (a `@Model` is NOT `Sendable`).
///
/// Two shape conversions are load-bearing:
/// - **tags column ↔ `[String]`**: `BookmarkModel.tags` is a single string column; `Bookmark.tags`
///   is a real `[String]`. Written as a JSON array, read as JSON with a legacy-CSV fallback (see
///   `TagCodec`); an empty array serializes to `nil` (not `""`) so an unset column stays unset.
/// - **`sourceType` String ↔ `SourceType`**: guarded `SourceType(rawValue:)` — an unknown raw value
///   maps to `nil` (never crashes).
/// - **rulesJson ↔ `SpaceRules`**: via the tolerant `SpaceRules.fromJson` / `toJson` (Domain).
///
/// `Space.count` is a derived/transient field — it is NOT persisted on `SpaceModel`; the stores fill
/// it via a query (default `0` when mapping straight from a model).

// MARK: - Tag column codec

/// Canonical owner of the bookmark `tags` column encoding (port of Android `TagCodec`).
///
/// Tags were historically stored as comma-separated CSV, which silently corrupts any tag that
/// itself contains a comma (LLM analyzers emit such tags regularly): `"ml, transformers"` stored
/// next to `"ai"` round-trips as three tags. New writes are JSON arrays; the decoder still reads
/// legacy CSV rows, so no migration or data rewrite is needed. Every writer of the column goes
/// through `encode` (the model mapper and `BookmarkRepositoryImpl.updateAnalysisAndTags`).
enum TagCodec {
    /// `[String]` → JSON array of trimmed, non-blank tags. An effectively-empty list becomes `nil`
    /// (the column stays unset — the `'' vs nil` distinction is preserved by never emitting `""`).
    static func encode(_ tags: [String]) -> String? {
        let cleaned = tags
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let data = try? encoder.encode(cleaned) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Stored value → `[String]`: a JSON array of strings first (current format), legacy CSV
    /// otherwise.
    ///
    /// A leading `[` does not make a value JSON — a legacy CSV row may start with a bracketed tag
    /// (`[WIP],x`, `[1,2]`). `encode` only ever writes `["…` or `[]`, so only a value that opens
    /// that way is treated as JSON; if such a value then fails to parse it is a truncated or
    /// corrupt write and degrades to an empty list rather than turning JSON debris into tags.
    /// (Port of Android `TagCodec.looksLikeJsonArray`.)
    static func decode(_ raw: String?) -> [String] {
        guard let raw else { return [] }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if looksLikeJsonArray(trimmed) {
            guard !hasTrailingComma(trimmed),
                  let data = trimmed.data(using: .utf8),
                  let array = try? JSONDecoder().decode([String].self, from: data) else { return [] }
            return clean(array)
        }
        return clean(trimmed.split(separator: ",", omittingEmptySubsequences: false).map(String.init))
    }

    /// True when a `,` is followed (past whitespace) by `]` outside any string. Foundation's parser
    /// tolerates `["a",]`, but that is not a shape `encode` writes and not valid JSON, so it is
    /// corrupt like every other unparseable write instead of depending on the parser's leniency.
    private static func hasTrailingComma(_ json: String) -> Bool {
        var inString = false
        var escaped = false
        var pendingComma = false
        for ch in json {
            if inString {
                if escaped { escaped = false } else if ch == "\\" { escaped = true } else if ch == "\"" { inString = false }
                continue
            }
            if ch.isWhitespace { continue }
            if ch == "]", pendingComma { return true }
            pendingComma = ch == ","
            if ch == "\"" { inString = true }
        }
        return false
    }

    /// The shape `encode` writes: `[` followed by a quoted string, or an empty array.
    private static func looksLikeJsonArray(_ trimmed: String) -> Bool {
        guard trimmed.hasPrefix("[") else { return false }
        let afterBracket = trimmed.dropFirst().drop(while: { $0.isWhitespace })
        return afterBracket.hasPrefix("\"") || afterBracket.hasPrefix("]")
    }

    private static func clean(_ tags: [String]) -> [String] {
        tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
}

// MARK: - BookmarkModel ↔ Bookmark

extension BookmarkModel {
    /// Maps this persistence model to the domain `Bookmark` value. Safe to call inside the owning
    /// actor; the returned `struct` is `Sendable` and may cross boundaries.
    func toDomain() -> Bookmark {
        Bookmark(
            id: id,
            text: text,
            createdAt: createdAt,
            userId: userId,
            title: title,
            url: url,
            summary: summary,
            tags: TagCodec.decode(tags),
            category: category,
            imageUrl: imageUrl,
            ocrText: ocrText,
            isOcrScheduled: isOcrScheduled,
            isAnalyzed: isAnalyzed,
            sourceType: sourceType.flatMap { SourceType(rawValue: $0) },
            sourceId: sourceId,
            sourceTitle: sourceTitle,
            sourceAuthors: sourceAuthors,
            sourceAbstract: sourceAbstract,
            sourceExtra: sourceExtra,
            referenceCount: referenceCount,
            entities: entities,
            isDeepAnalyzed: isDeepAnalyzed,
            deepSummary: deepSummary,
            isFavorite: isFavorite,
            isSavedForLater: isSavedForLater,
            authorName: authorName,
            authorUsername: authorUsername,
            imageAltText: imageAltText,
            spaceId: spaceId,
            notes: notes,
            savedAt: savedAt
        )
    }

    /// Overwrites this model's columns from a domain `Bookmark` (whole-row REPLACE semantics, matching
    /// Room `OnConflictStrategy.REPLACE`). `id` is the identity and is left untouched.
    func apply(_ b: Bookmark) {
        text = b.text
        createdAt = b.createdAt
        userId = b.userId
        title = b.title
        url = b.url
        summary = b.summary
        tags = TagCodec.encode(b.tags)
        category = b.category
        imageUrl = b.imageUrl
        ocrText = b.ocrText
        isOcrScheduled = b.isOcrScheduled
        isAnalyzed = b.isAnalyzed
        sourceType = b.sourceType?.rawValue
        sourceId = b.sourceId
        sourceTitle = b.sourceTitle
        sourceAuthors = b.sourceAuthors
        sourceAbstract = b.sourceAbstract
        sourceExtra = b.sourceExtra
        referenceCount = b.referenceCount
        entities = b.entities
        isDeepAnalyzed = b.isDeepAnalyzed
        deepSummary = b.deepSummary
        // NOTE: `embedding` is intentionally NOT touched here. Embeddings are written via the
        // dedicated `updateEmbedding(s)` paths; a whole-row upsert from a domain `Bookmark` (which
        // carries no embedding field) must never clobber a stored vector.
        isFavorite = b.isFavorite
        isSavedForLater = b.isSavedForLater
        authorName = b.authorName
        authorUsername = b.authorUsername
        imageAltText = b.imageAltText
        spaceId = b.spaceId
        notes = b.notes
        savedAt = b.savedAt
    }

    /// Builds a fresh persistence model from a domain `Bookmark`. Used by upsert when no existing row
    /// matches the unique `id`.
    static func from(_ b: Bookmark) -> BookmarkModel {
        BookmarkModel(
            id: b.id,
            text: b.text,
            createdAt: b.createdAt,
            userId: b.userId,
            title: b.title,
            url: b.url,
            summary: b.summary,
            tags: TagCodec.encode(b.tags),
            category: b.category,
            imageUrl: b.imageUrl,
            ocrText: b.ocrText,
            isOcrScheduled: b.isOcrScheduled,
            isAnalyzed: b.isAnalyzed,
            sourceType: b.sourceType?.rawValue,
            sourceId: b.sourceId,
            sourceTitle: b.sourceTitle,
            sourceAuthors: b.sourceAuthors,
            sourceAbstract: b.sourceAbstract,
            sourceExtra: b.sourceExtra,
            referenceCount: b.referenceCount,
            entities: b.entities,
            isDeepAnalyzed: b.isDeepAnalyzed,
            deepSummary: b.deepSummary,
            embedding: nil,
            isFavorite: b.isFavorite,
            isSavedForLater: b.isSavedForLater,
            authorName: b.authorName,
            authorUsername: b.authorUsername,
            imageAltText: b.imageAltText,
            spaceId: b.spaceId,
            notes: b.notes,
            savedAt: b.savedAt
        )
    }
}

// MARK: - SpaceModel ↔ Space

extension SpaceModel {
    /// Decodes the persisted rules blob via the tolerant Domain parser.
    func rules() -> SpaceRules {
        SpaceRules.fromJson(rulesJson)
    }

    /// Maps to the domain `Space`. `count` defaults to `0` — the stores/repository fill it via a
    /// membership query (it is a derived/transient field, never persisted).
    func toDomain(count: Int = 0) -> Space {
        Space(
            id: id,
            userId: userId,
            name: name,
            color: colorValue,
            icon: iconKey,
            createdAt: createdAt,
            count: count,
            description: spaceDescription,
            isPinned: isPinned,
            sortIndex: sortIndex,
            rules: rules()
        )
    }

    /// Overwrites this model from a domain `Space` (REPLACE semantics). `id` is identity; `count` is
    /// transient and never written back.
    func apply(_ s: Space) {
        userId = s.userId
        name = s.name
        colorValue = s.color
        iconKey = s.icon
        createdAt = s.createdAt
        spaceDescription = s.description
        isPinned = s.isPinned
        sortIndex = s.sortIndex
        rulesJson = s.rules.toJson()
    }

    /// Builds a fresh persistence model from a domain `Space`.
    static func from(_ s: Space) -> SpaceModel {
        SpaceModel(
            id: s.id,
            userId: s.userId,
            name: s.name,
            colorValue: s.color,
            iconKey: s.icon,
            createdAt: s.createdAt,
            spaceDescription: s.description,
            isPinned: s.isPinned,
            sortIndex: s.sortIndex,
            rulesJson: s.rules.toJson()
        )
    }
}
