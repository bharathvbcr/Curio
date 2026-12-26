import Foundation

/// Pure Firestore-document -> `Bookmark` mapping, free of Firebase types so it is unit-testable and
/// compiles on every target. Port of Android `FirebaseSyncManager.bookmarkFromFields`
/// (`FirebaseSyncManager.kt:34-91`); the push side (`buildMinimalMap`) is identical on both
/// platforms and omits text, tags, summary, author and other content fields, so a pulled document
/// is routinely sparse.
enum CloudBookmarkMapping {

    /// Maps one document's fields to a `Bookmark` owned by `userId`; `nil` when the fields lack an
    /// `id` or the document belongs to a different X account.
    ///
    /// Ownership: the subtree is keyed by the anonymous Firebase uid, which survives an X sign-out,
    /// so a second X account on the same device would otherwise import the first one's documents. A
    /// `userId` field that is present (non-blank) and differs from `userId` drops the doc; a
    /// non-string value counts as "present and different" (fail closed). A missing, `NSNull` or
    /// blank field is accepted: every shipped Android and iOS build writes `userId` on push, so only
    /// a hand-edited or foreign doc lacks it.
    ///
    /// `savedAt` missing-field rule (identical on Android): an absent field reads as `0`, the local
    /// "unset" sentinel, and is never back-filled from `createdAt`. Readers already resolve
    /// date-added as `savedAt != 0 ? savedAt : createdAt` (`Bookmark.addedAt`), so display is
    /// identical, whereas a fabricated non-zero value would stick (pull reconciliation keeps any
    /// non-zero local `savedAt`, blocking a real date from another copy) and pollute
    /// `SavedAtAssigner`'s oldest/newest anchors with old tweet times.
    ///
    /// `tags` decode through `TagCodec` (legacy CSV and the current JSON array), so a tag containing
    /// a comma survives. Author fields (`authorName`, `authorUsername`, `imageAltText`) are not
    /// pushed on either platform, so they are not read back.
    static func bookmark(fromFields data: [String: Any], userId: String) -> Bookmark? {
        guard let id = data["id"] as? String else { return nil }
        if ownerPresent(data["userId"]), (data["userId"] as? String) != userId { return nil }

        let text = (data["text"] as? String) ?? ""
        let createdAt = long(data["createdAt"]) ?? Int64(Date().timeIntervalSince1970 * 1000)

        return Bookmark(
            id: id,
            text: text,
            createdAt: createdAt,
            userId: userId,
            title: data["title"] as? String,
            url: data["url"] as? String,
            summary: data["summary"] as? String,
            tags: TagCodec.decode(data["tags"] as? String),
            category: data["category"] as? String,
            imageUrl: data["imageUrl"] as? String,
            ocrText: data["ocrText"] as? String,
            isOcrScheduled: (data["isOcrScheduled"] as? Bool) ?? false,
            isAnalyzed: (data["isAnalyzed"] as? Bool) ?? false,
            sourceType: (data["sourceType"] as? String).flatMap { SourceType(rawValue: $0) },
            sourceId: data["sourceId"] as? String,
            sourceTitle: data["sourceTitle"] as? String,
            sourceAuthors: data["sourceAuthors"] as? String,
            sourceAbstract: data["sourceAbstract"] as? String,
            sourceExtra: data["sourceExtra"] as? String,
            referenceCount: long(data["referenceCount"]).map { Int($0) } ?? 1,
            entities: data["entities"] as? String,
            isDeepAnalyzed: (data["isDeepAnalyzed"] as? Bool) ?? false,
            deepSummary: data["deepSummary"] as? String,
            // Written by buildMinimalMap; read back so a cloud-only row (fresh install) keeps them.
            isFavorite: (data["isFavorite"] as? Bool) ?? false,
            isSavedForLater: (data["isSavedForLater"] as? Bool) ?? false,
            spaceId: data["spaceId"] as? String,
            savedAt: long(data["savedAt"]) ?? 0
        )
    }

    /// `owner != null && !(owner is String && owner.isBlank())`. Firestore hands a stored null back
    /// as `NSNull`, which is Kotlin's `null`.
    private static func ownerPresent(_ owner: Any?) -> Bool {
        switch owner {
        case nil, is NSNull: return false
        case let text as String: return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        default: return true
        }
    }

    /// Mirrors Firestore `getLong(...)` tolerance: coerces `NSNumber` / `Int64` / `Int` / `Double`
    /// to `Int64`, else nil.
    private static func long(_ value: Any?) -> Int64? {
        switch value {
        case let number as NSNumber: return number.int64Value
        case let value as Int64: return value
        case let value as Int: return Int64(value)
        case let value as Double: return Int64(value)
        default: return nil
        }
    }
}
