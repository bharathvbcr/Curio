import Foundation

/// The single definition of "the stale-link sweeper may probe and delete this row": not a
/// favourite, not saved for later, no note, no Space, and not a `manual_` row. Port of Android
/// `SWEEPABLE_ROW_SQL` (`BookmarkDao.kt:42`), which both selects candidates and re-checks at delete
/// time. Here `LinkSweeper` selects with it and `BookmarkStore.deleteIfStillSweepable` re-checks
/// with it inside the delete's own actor turn, so the two can never disagree about a row.
enum SweepableRow {
    /// Id prefix of bookmarks the user added by hand. Android `MANUAL_BOOKMARK_ID_PREFIX`.
    static let manualIdPrefix = "manual_"

    /// The characters Android's `TRIM(x, ' ' || char(9, 10, 11, 12, 13))` strips when deciding a
    /// note / Space id is "blank": space, tab, LF, VT, FF, CR. Any other Unicode whitespace (NBSP,
    /// EM SPACE, U+0085, the U+001C..U+001F separators) is content, so a row holding only those
    /// counts as curated and is kept: the fail-safe direction for an irreversible delete.
    private static let blankScalars: Set<Unicode.Scalar> = [" ", "\u{09}", "\u{0A}", "\u{0B}", "\u{0C}", "\u{0D}"]

    /// `value IS NULL OR TRIM(value, BLANK_CHARS) = ''`. Scalars, not Characters: "\r\n" is one
    /// Character in Swift and would not match either of its scalars.
    static func isBlank(_ value: String?) -> Bool {
        guard let value else { return true }
        return value.unicodeScalars.allSatisfy { blankScalars.contains($0) }
    }

    /// `isFavorite = 0 AND isSavedForLater = 0 AND blank(notes) AND blank(spaceId) AND
    /// SUBSTR(id, 1, LENGTH('manual_')) <> 'manual_'`. The prefix is compared by UTF-8 bytes, as
    /// SQLite's BINARY collation does; Swift's `hasPrefix` compares Characters and would miss
    /// `manual_` followed by a combining mark.
    static func isSweepable(_ bookmark: Bookmark) -> Bool {
        !bookmark.isFavorite
            && !bookmark.isSavedForLater
            && isBlank(bookmark.notes)
            && isBlank(bookmark.spaceId)
            && !bookmark.id.utf8.starts(with: manualIdPrefix.utf8)
    }

    /// Android's `url = :url` (BINARY): byte equality, not Swift `==`, which treats canonically
    /// equivalent strings (precomposed vs decomposed `é`) as equal. Guards an irreversible delete.
    static func urlMatches(_ stored: String?, _ probed: String) -> Bool {
        guard let stored else { return false }
        return stored.utf8.elementsEqual(probed.utf8)
    }
}
