import Foundation

/// Central aggregate value model for a saved item (an X bookmark, a manually-added link, etc.).
///
/// Direct port of `data class Bookmark` in `domain/model/Bookmark.kt`. Field names, nullability and
/// Kotlin default values are carried over **exactly** — every default in the memberwise `init`
/// mirrors the Kotlin parameter default so call sites can omit the same arguments.
///
/// Notes on the type mapping (see CONVENTIONS §6 / §10):
/// - `createdAt` is Unix epoch **milliseconds** as `Int64` (the post time). The library order and
///   the manual-reorder key is `addedAt` (`savedAt`, else `createdAt`; `swapAddedAt` writes
///   `savedAt`). Kotlin `Long` → Swift `Int64`.
/// - `tags` is a real `[String]` here in the domain layer (default `[]`). The persistence layer
///   stores it as a single CSV `String?`; the wire/DTO layers split/join — domain never sees CSV.
/// - `entities`, `sourceExtra`, `deepSummary` are **opaque JSON `String?`** payloads decoded by
///   higher layers; the domain model keeps them as raw strings.
/// - `referenceCount` defaults to `1` (tweets pointing at the same resolved source).
///
/// UI INVARIANT: `category` is the AI-assigned taxonomy bucket used only to seed Spaces — it must
/// **never** be displayed in the UI (it is intentionally surfaced through Spaces instead).
struct Bookmark: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let text: String
    /// Unix epoch milliseconds. Also the manual-reorder sort key.
    let createdAt: Int64
    let userId: String
    let title: String?
    let url: String?
    let summary: String?
    let tags: [String]
    /// AI-assigned category. NEVER displayed in the UI — only used to seed Spaces.
    let category: String?
    /// Primary attached media (tweet photo / preview).
    let imageUrl: String?
    let ocrText: String?
    let isOcrScheduled: Bool
    let isAnalyzed: Bool

    // Phase 8: primary-source resolution
    let sourceType: SourceType?
    let sourceId: String?
    let sourceTitle: String?
    /// Comma-separated.
    let sourceAuthors: String?
    let sourceAbstract: String?
    /// JSON: published date, stars, etc.
    let sourceExtra: String?
    /// Tweets pointing to the same source.
    let referenceCount: Int

    // Phase 9: research taxonomy + entities
    /// JSON: {models:[], methods:[], datasets:[], metrics:[]}
    let entities: String?
    let isDeepAnalyzed: Bool
    /// Structured contribution/significance/caveats.
    let deepSummary: String?

    // Phase 12: personal curation
    /// Starred / loved.
    let isFavorite: Bool
    /// Marked to read later.
    let isSavedForLater: Bool

    // Tweet author (joined from includes.users) + image alt-text
    let authorName: String?
    let authorUsername: String?
    let imageAltText: String?

    /// Spaces: user-created collection membership (`nil` = unfiled).
    let spaceId: String?

    /// User's personal note/annotation on this entry (`nil` = none).
    let notes: String?

    /// When this bookmark was saved on this device, Unix epoch milliseconds.
    /// `0` means the row predates the column; `addedAt` then uses `createdAt` so existing
    /// libraries keep a stable order without a data rewrite.
    let savedAt: Int64

    /// Date-added key. Prefers a persisted `savedAt`; falls back to `createdAt` when unset.
    var addedAt: Int64 { savedAt != 0 ? savedAt : createdAt }

    /// Explicit memberwise initializer mirroring the Kotlin constructor defaults exactly.
    init(
        id: String,
        text: String,
        createdAt: Int64,
        userId: String,
        title: String? = nil,
        url: String? = nil,
        summary: String? = nil,
        tags: [String] = [],
        category: String? = nil,
        imageUrl: String? = nil,
        ocrText: String? = nil,
        isOcrScheduled: Bool = false,
        isAnalyzed: Bool = false,
        sourceType: SourceType? = nil,
        sourceId: String? = nil,
        sourceTitle: String? = nil,
        sourceAuthors: String? = nil,
        sourceAbstract: String? = nil,
        sourceExtra: String? = nil,
        referenceCount: Int = 1,
        entities: String? = nil,
        isDeepAnalyzed: Bool = false,
        deepSummary: String? = nil,
        isFavorite: Bool = false,
        isSavedForLater: Bool = false,
        authorName: String? = nil,
        authorUsername: String? = nil,
        imageAltText: String? = nil,
        spaceId: String? = nil,
        notes: String? = nil,
        savedAt: Int64 = 0
    ) {
        self.id = id
        self.text = text
        self.createdAt = createdAt
        self.userId = userId
        self.title = title
        self.url = url
        self.summary = summary
        self.tags = tags
        self.category = category
        self.imageUrl = imageUrl
        self.ocrText = ocrText
        self.isOcrScheduled = isOcrScheduled
        self.isAnalyzed = isAnalyzed
        self.sourceType = sourceType
        self.sourceId = sourceId
        self.sourceTitle = sourceTitle
        self.sourceAuthors = sourceAuthors
        self.sourceAbstract = sourceAbstract
        self.sourceExtra = sourceExtra
        self.referenceCount = referenceCount
        self.entities = entities
        self.isDeepAnalyzed = isDeepAnalyzed
        self.deepSummary = deepSummary
        self.isFavorite = isFavorite
        self.isSavedForLater = isSavedForLater
        self.authorName = authorName
        self.authorUsername = authorUsername
        self.imageAltText = imageAltText
        self.spaceId = spaceId
        self.notes = notes
        self.savedAt = savedAt
    }

    func withSavedAt(_ savedAt: Int64) -> Bookmark { replacing(spaceId: spaceId, savedAt: savedAt) }

    func withSpaceId(_ spaceId: String?) -> Bookmark { replacing(spaceId: spaceId, savedAt: savedAt) }

    private func replacing(spaceId: String?, savedAt: Int64) -> Bookmark {
        Bookmark(
            id: id, text: text, createdAt: createdAt, userId: userId, title: title, url: url,
            summary: summary, tags: tags, category: category, imageUrl: imageUrl, ocrText: ocrText,
            isOcrScheduled: isOcrScheduled, isAnalyzed: isAnalyzed, sourceType: sourceType,
            sourceId: sourceId, sourceTitle: sourceTitle, sourceAuthors: sourceAuthors,
            sourceAbstract: sourceAbstract, sourceExtra: sourceExtra, referenceCount: referenceCount,
            entities: entities, isDeepAnalyzed: isDeepAnalyzed, deepSummary: deepSummary,
            isFavorite: isFavorite, isSavedForLater: isSavedForLater, authorName: authorName,
            authorUsername: authorUsername, imageAltText: imageAltText, spaceId: spaceId,
            notes: notes, savedAt: savedAt
        )
    }
}

extension Bookmark {
    enum CodingKeys: String, CodingKey {
        case id, text, createdAt, userId, title, url, summary, tags, category, imageUrl, ocrText
        case isOcrScheduled, isAnalyzed, sourceType, sourceId, sourceTitle, sourceAuthors
        case sourceAbstract, sourceExtra, referenceCount, entities, isDeepAnalyzed, deepSummary
        case isFavorite, isSavedForLater, authorName, authorUsername, imageAltText, spaceId, notes, savedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        text = try c.decode(String.self, forKey: .text)
        createdAt = try c.decode(Int64.self, forKey: .createdAt)
        userId = try c.decode(String.self, forKey: .userId)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        url = try c.decodeIfPresent(String.self, forKey: .url)
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        category = try c.decodeIfPresent(String.self, forKey: .category)
        imageUrl = try c.decodeIfPresent(String.self, forKey: .imageUrl)
        ocrText = try c.decodeIfPresent(String.self, forKey: .ocrText)
        isOcrScheduled = try c.decodeIfPresent(Bool.self, forKey: .isOcrScheduled) ?? false
        isAnalyzed = try c.decodeIfPresent(Bool.self, forKey: .isAnalyzed) ?? false
        sourceType = try c.decodeIfPresent(SourceType.self, forKey: .sourceType)
        sourceId = try c.decodeIfPresent(String.self, forKey: .sourceId)
        sourceTitle = try c.decodeIfPresent(String.self, forKey: .sourceTitle)
        sourceAuthors = try c.decodeIfPresent(String.self, forKey: .sourceAuthors)
        sourceAbstract = try c.decodeIfPresent(String.self, forKey: .sourceAbstract)
        sourceExtra = try c.decodeIfPresent(String.self, forKey: .sourceExtra)
        referenceCount = try c.decodeIfPresent(Int.self, forKey: .referenceCount) ?? 1
        entities = try c.decodeIfPresent(String.self, forKey: .entities)
        isDeepAnalyzed = try c.decodeIfPresent(Bool.self, forKey: .isDeepAnalyzed) ?? false
        deepSummary = try c.decodeIfPresent(String.self, forKey: .deepSummary)
        isFavorite = try c.decodeIfPresent(Bool.self, forKey: .isFavorite) ?? false
        isSavedForLater = try c.decodeIfPresent(Bool.self, forKey: .isSavedForLater) ?? false
        authorName = try c.decodeIfPresent(String.self, forKey: .authorName)
        authorUsername = try c.decodeIfPresent(String.self, forKey: .authorUsername)
        imageAltText = try c.decodeIfPresent(String.self, forKey: .imageAltText)
        spaceId = try c.decodeIfPresent(String.self, forKey: .spaceId)
        notes = try c.decodeIfPresent(String.self, forKey: .notes)
        savedAt = try c.decodeIfPresent(Int64.self, forKey: .savedAt) ?? 0
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(text, forKey: .text)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(userId, forKey: .userId)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(url, forKey: .url)
        try c.encodeIfPresent(summary, forKey: .summary)
        try c.encode(tags, forKey: .tags)
        try c.encodeIfPresent(category, forKey: .category)
        try c.encodeIfPresent(imageUrl, forKey: .imageUrl)
        try c.encodeIfPresent(ocrText, forKey: .ocrText)
        try c.encode(isOcrScheduled, forKey: .isOcrScheduled)
        try c.encode(isAnalyzed, forKey: .isAnalyzed)
        try c.encodeIfPresent(sourceType, forKey: .sourceType)
        try c.encodeIfPresent(sourceId, forKey: .sourceId)
        try c.encodeIfPresent(sourceTitle, forKey: .sourceTitle)
        try c.encodeIfPresent(sourceAuthors, forKey: .sourceAuthors)
        try c.encodeIfPresent(sourceAbstract, forKey: .sourceAbstract)
        try c.encodeIfPresent(sourceExtra, forKey: .sourceExtra)
        try c.encode(referenceCount, forKey: .referenceCount)
        try c.encodeIfPresent(entities, forKey: .entities)
        try c.encode(isDeepAnalyzed, forKey: .isDeepAnalyzed)
        try c.encodeIfPresent(deepSummary, forKey: .deepSummary)
        try c.encode(isFavorite, forKey: .isFavorite)
        try c.encode(isSavedForLater, forKey: .isSavedForLater)
        try c.encodeIfPresent(authorName, forKey: .authorName)
        try c.encodeIfPresent(authorUsername, forKey: .authorUsername)
        try c.encodeIfPresent(imageAltText, forKey: .imageAltText)
        try c.encodeIfPresent(spaceId, forKey: .spaceId)
        try c.encodeIfPresent(notes, forKey: .notes)
        try c.encode(savedAt, forKey: .savedAt)
    }
}
