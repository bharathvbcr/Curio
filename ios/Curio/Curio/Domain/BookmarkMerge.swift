import Foundation

/// Folds duplicate rows into one keeper. Curation is never dropped.
///
/// Android mirrors this rule set in `domain/model/BookmarkMerge.kt` (its KDoc lists the rules) —
/// change both together.
enum BookmarkMerge {
    static let noteSeparator = "\n\n"

    static func fold(keeper: Bookmark, duplicates: [Bookmark]) -> Bookmark {
        let others = duplicates.filter { $0.id != keeper.id }
        guard !others.isEmpty else { return keeper }
        let members = [keeper] + others
        let notes = joinedNotes(members)
        let tags = uniqueTags(members)
        let space = keeper.spaceId ?? others.lazy.compactMap(\.spaceId).first { !$0.isEmpty }
        let saved = earliestSavedAt(members)
        let source = mostCompleteSource(members)
        let references = members.reduce(0) { $0 + max($1.referenceCount, 0) }
        return Bookmark(
            id: keeper.id,
            text: keeper.text,
            createdAt: keeper.createdAt,
            userId: keeper.userId,
            title: source.title ?? keeper.title,
            url: source.url ?? keeper.url,
            summary: keeper.summary ?? others.compactMap(\.summary).first { !$0.isEmpty },
            tags: tags,
            category: keeper.category ?? others.compactMap(\.category).first,
            imageUrl: keeper.imageUrl ?? others.compactMap(\.imageUrl).first,
            ocrText: longest(keeper.ocrText, others.compactMap(\.ocrText)),
            isOcrScheduled: members.contains { $0.isOcrScheduled },
            isAnalyzed: members.contains { $0.isAnalyzed },
            sourceType: source.sourceType,
            sourceId: source.sourceId,
            sourceTitle: source.sourceTitle,
            sourceAuthors: source.sourceAuthors,
            sourceAbstract: source.sourceAbstract,
            sourceExtra: source.sourceExtra,
            referenceCount: max(references, 1),
            entities: keeper.entities ?? others.compactMap(\.entities).first,
            isDeepAnalyzed: members.contains { $0.isDeepAnalyzed },
            deepSummary: longest(keeper.deepSummary, others.compactMap(\.deepSummary)),
            isFavorite: members.contains { $0.isFavorite },
            isSavedForLater: members.contains { $0.isSavedForLater },
            authorName: keeper.authorName ?? others.compactMap(\.authorName).first,
            authorUsername: keeper.authorUsername ?? others.compactMap(\.authorUsername).first,
            imageAltText: keeper.imageAltText ?? others.compactMap(\.imageAltText).first,
            spaceId: space,
            notes: notes,
            savedAt: saved
        )
    }

    private static func joinedNotes(_ members: [Bookmark]) -> String? {
        var seen = Set<String>()
        var parts: [String] = []
        for member in members {
            guard let note = member.notes?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty else { continue }
            if seen.insert(note).inserted { parts.append(note) }
        }
        return parts.isEmpty ? nil : parts.joined(separator: noteSeparator)
    }

    private static func uniqueTags(_ members: [Bookmark]) -> [String] {
        var seen = Set<String>()
        var tags: [String] = []
        for member in members {
            for raw in member.tags {
                let tag = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if tag.isEmpty { continue }
                if seen.insert(tag.lowercased()).inserted { tags.append(tag) }
            }
        }
        return tags
    }

    private static func earliestSavedAt(_ members: [Bookmark]) -> Int64 {
        let dated = members.map(\.savedAt).filter { $0 != 0 }
        return dated.min() ?? 0
    }

    private static func longest(_ first: String?, _ rest: [String]) -> String? {
        ([first].compactMap { $0 } + rest).max { $0.count < $1.count }
    }

    private struct SourcePick {
        var sourceType: SourceType?
        var sourceId: String?
        var sourceTitle: String?
        var sourceAuthors: String?
        var sourceAbstract: String?
        var sourceExtra: String?
        var title: String?
        var url: String?
        var score: Int
    }

    private static func mostCompleteSource(_ members: [Bookmark]) -> SourcePick {
        var best = SourcePick(score: -1)
        for member in members {
            var score = 0
            if member.sourceType != nil { score += 4 }
            if nonempty(member.sourceId) { score += 4 }
            if nonempty(member.sourceTitle) { score += 2 }
            if nonempty(member.sourceAuthors) { score += 2 }
            if nonempty(member.sourceAbstract) { score += 2 }
            if nonempty(member.sourceExtra) { score += 1 }
            if nonempty(member.title) { score += 1 }
            if nonempty(member.url) { score += 1 }
            if score > best.score {
                best = SourcePick(
                    sourceType: member.sourceType,
                    sourceId: member.sourceId,
                    sourceTitle: member.sourceTitle,
                    sourceAuthors: member.sourceAuthors,
                    sourceAbstract: member.sourceAbstract,
                    sourceExtra: member.sourceExtra,
                    title: member.title,
                    url: member.url,
                    score: score
                )
            }
        }
        return best
    }

    private static func nonempty(_ value: String?) -> Bool {
        guard let value else { return false }
        return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// What a fold changes: the folded keepers to write and the rows they absorbed, to delete.
struct BookmarkFoldPlan: Sendable, Equatable {
    var keepers: [Bookmark]
    var dropIds: [String]

    static let empty = BookmarkFoldPlan(keepers: [], dropIds: [])
}

/// Pure planning for the fold writers; `BookmarkStore` runs a plan in the same actor turn that read
/// the rows. Port of Android `planSourceFold` / `planPairFold` (`BookmarkRepositoryImpl.kt:652-700`).
extension BookmarkMerge {
    /// Groups rows by `DuplicateDetector.sourceKey` (the same `(sourceType, Hugging Face kind,
    /// trimmed sourceId)`, never the id alone, so a GitHub repo and a Hugging Face model with one
    /// `org/name` stay apart); rows with a blank id have no source and are skipped. Per group of 2+,
    /// the keeper is the oldest row (`createdAt`, then `id`, so ties are deterministic) and the
    /// others, in that same order, are folded into it. Groups come out in keeper order.
    static func planSourceFold(_ rows: [Bookmark]) -> BookmarkFoldPlan {
        var groups: [String: [Bookmark]] = [:]
        for row in rows {
            guard let key = DuplicateDetector.sourceKey(row) else { continue }
            groups[key, default: []].append(row)
        }
        var folds: [(keeper: Bookmark, merged: Bookmark, dropped: [String])] = []
        for group in groups.values where group.count > 1 {
            let ordered = group.sorted { lhs, rhs in
                lhs.createdAt != rhs.createdAt ? lhs.createdAt < rhs.createdAt : lhs.id < rhs.id
            }
            let keeper = ordered[0]
            let duplicates = Array(ordered.dropFirst())
            folds.append((keeper, fold(keeper: keeper, duplicates: duplicates), duplicates.map(\.id)))
        }
        folds.sort { lhs, rhs in
            lhs.keeper.createdAt != rhs.keeper.createdAt
                ? lhs.keeper.createdAt < rhs.keeper.createdAt : lhs.keeper.id < rhs.keeper.id
        }
        return BookmarkFoldPlan(keepers: folds.map(\.merged), dropIds: folds.flatMap(\.dropped))
    }

    /// `keeperId` absorbs every other row of `rows` that belongs to the keeper's user (a row of
    /// another user is never folded or deleted). A missing keeper or nothing to absorb plans nothing.
    static func planPairFold(keeperId: String, rows: [Bookmark]) -> BookmarkFoldPlan {
        guard let keeper = rows.first(where: { $0.id == keeperId }) else { return .empty }
        let duplicates = rows.filter { $0.id != keeperId && $0.userId == keeper.userId }
        guard !duplicates.isEmpty else { return .empty }
        return BookmarkFoldPlan(
            keepers: [fold(keeper: keeper, duplicates: duplicates)], dropIds: duplicates.map(\.id)
        )
    }
}
