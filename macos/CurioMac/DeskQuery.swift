import Foundation

/// One search string shared by the field and the filter chips.
struct DeskQuery: Equatable, Sendable {
    var freeText: String = ""
    var starred: Bool = false
    var later: Bool = false
    var hasNote: Bool = false
    var hasLink: Bool = false
    var sources: Set<String> = []
    var spaceName: String?
    var before: String?
    var after: String?
    var tag: String?

    static let sourceTokens: Set<String> = ["arxiv", "github", "doi", "hf", "post"]

    static func parse(_ raw: String) -> DeskQuery {
        var query = DeskQuery()
        var words: [String] = []
        var index = raw.startIndex
        while index < raw.endIndex {
            if raw[index].isWhitespace {
                index = raw.index(after: index)
                continue
            }
            let (token, next) = readToken(raw, from: index)
            index = next
            guard !token.isEmpty else { continue }
            if let typed = prefix(token, "is:") {
                switch typed.lowercased() {
                case "starred": query.starred = true
                case "later": query.later = true
                default: words.append(token)
                }
            } else if let typed = prefix(token, "has:") {
                switch typed.lowercased() {
                case "note": query.hasNote = true
                case "link": query.hasLink = true
                default: words.append(token)
                }
            } else if let typed = prefix(token, "source:") {
                let value = typed.lowercased()
                if sourceTokens.contains(value) { query.sources.insert(value) }
                else { words.append(token) }
            } else if let typed = prefix(token, "in:") {
                let name = stripQuotes(typed)
                if name.isEmpty { words.append(token) } else { query.spaceName = name }
            } else if let typed = prefix(token, "before:") {
                if day(typed) != nil { query.before = typed } else { words.append(token) }
            } else if let typed = prefix(token, "after:") {
                if day(typed) != nil { query.after = typed } else { words.append(token) }
            } else if let typed = prefix(token, "tag:") {
                let value = stripQuotes(typed)
                if value.isEmpty { words.append(token) } else { query.tag = value }
            } else {
                words.append(token)
            }
        }
        query.freeText = words.joined(separator: " ")
        return query
    }

    func rendered() -> String {
        var tokens: [String] = []
        if starred { tokens.append("is:starred") }
        if later { tokens.append("is:later") }
        if hasNote { tokens.append("has:note") }
        if hasLink { tokens.append("has:link") }
        for source in sources.sorted() { tokens.append("source:\(source)") }
        if let spaceName, !spaceName.isEmpty {
            tokens.append(spaceName.contains(" ") ? "in:\"\(spaceName)\"" : "in:\(spaceName)")
        }
        if let before { tokens.append("before:\(before)") }
        if let after { tokens.append("after:\(after)") }
        if let tag, !tag.isEmpty {
            tokens.append(tag.contains(" ") ? "tag:\"\(tag)\"" : "tag:\(tag)")
        }
        if !freeText.isEmpty { tokens.append(freeText) }
        return tokens.joined(separator: " ")
    }

    func togglingStarred() -> String { var copy = self; copy.starred.toggle(); return copy.rendered() }
    func togglingLater() -> String { var copy = self; copy.later.toggle(); return copy.rendered() }
    func togglingNote() -> String { var copy = self; copy.hasNote.toggle(); return copy.rendered() }
    func togglingLink() -> String { var copy = self; copy.hasLink.toggle(); return copy.rendered() }
    func togglingSource(_ source: String) -> String {
        var copy = self
        if copy.sources.contains(source) { copy.sources.remove(source) } else { copy.sources.insert(source) }
        return copy.rendered()
    }
    func replacingTag(_ tag: String?) -> String {
        var copy = self
        copy.tag = tag
        return copy.rendered()
    }

    func matches(_ bookmark: Bookmark, spaces: [Space]) -> Bool {
        if starred && !bookmark.isFavorite { return false }
        if later && !bookmark.isSavedForLater { return false }
        if hasNote && (bookmark.notes?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) { return false }
        if hasLink && MacDeskLibrary.link(bookmark) == nil { return false }
        if !sources.isEmpty && !sources.contains(sourceToken(bookmark)) { return false }
        if let tag {
            let needle = tag.lowercased()
            if !bookmark.tags.contains(where: { $0.lowercased() == needle }) { return false }
        }
        if let spaceName {
            guard let id = bookmark.spaceId, let space = spaces.first(where: { $0.id == id }) else { return false }
            if space.name.compare(spaceName, options: .caseInsensitive) != .orderedSame { return false }
        }
        let stamp = bookmark.addedAt
        if let before, let bound = Self.day(before), stamp >= bound { return false }
        if let after, let bound = Self.day(after), stamp < bound { return false }
        return true
    }

    private func sourceToken(_ bookmark: Bookmark) -> String {
        switch bookmark.sourceType {
        case .ARXIV: return "arxiv"
        case .GITHUB: return "github"
        case .DOI: return "doi"
        case .HUGGING_FACE: return "hf"
        case .TWEET: return "post"
        // A missing source is not a post. Stay outside sourceTokens so no chip selects it.
        case nil: return ""
        }
    }

    private static func prefix(_ token: String, _ head: String) -> String? {
        guard token.lowercased().hasPrefix(head) else { return nil }
        return String(token.dropFirst(head.count))
    }

    private static func stripQuotes(_ value: String) -> String {
        var text = value
        if text.hasPrefix("\""), text.hasSuffix("\""), text.count >= 2 {
            text.removeFirst()
            text.removeLast()
        }
        return text
    }

    private static func readToken(_ raw: String, from index: String.Index) -> (String, String.Index) {
        if raw[index] == "\"" {
            var cursor = raw.index(after: index)
            while cursor < raw.endIndex, raw[cursor] != "\"" {
                cursor = raw.index(after: cursor)
            }
            if cursor < raw.endIndex { cursor = raw.index(after: cursor) }
            return (String(raw[index..<cursor]), cursor)
        }
        var cursor = index
        if raw[cursor...].lowercased().hasPrefix("in:\"") || raw[cursor...].lowercased().hasPrefix("tag:\"") {
            let colon = raw[cursor...].firstIndex(of: ":") ?? cursor
            var end = raw.index(after: colon)
            if end < raw.endIndex, raw[end] == "\"" {
                end = raw.index(after: end)
                while end < raw.endIndex, raw[end] != "\"" { end = raw.index(after: end) }
                if end < raw.endIndex { end = raw.index(after: end) }
                return (String(raw[cursor..<end]), end)
            }
        }
        while cursor < raw.endIndex, !raw[cursor].isWhitespace {
            cursor = raw.index(after: cursor)
        }
        return (String(raw[index..<cursor]), cursor)
    }

    /// Start of `YYYY-MM-DD` in milliseconds, UTC. Nil when the text is not a real calendar day.
    static func day(_ text: String) -> Int64? {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }),
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]) else {
            return nil
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        guard let date = calendar.date(from: components) else { return nil }
        let back = calendar.dateComponents([.year, .month, .day], from: date)
        guard back.year == year, back.month == month, back.day == day else { return nil }
        return Int64(date.timeIntervalSince1970 * 1000)
    }
}

struct DeskSection: Identifiable, Equatable, Sendable {
    var id: String
    var title: String
    var bookmarks: [Bookmark]
}

extension MacDeskLibrary {
    static func sections(
        _ bookmarks: [Bookmark],
        sort: DeskSort,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [DeskSection] {
        guard sort.isDate else {
            return [DeskSection(id: "all", title: "", bookmarks: bookmarks)]
        }
        var groups: [(id: String, title: String, bookmarks: [Bookmark])] = []
        for bookmark in bookmarks {
            let stamp = sort == .added ? bookmark.addedAt : bookmark.createdAt
            let (id, title) = bucket(date(stamp), now: now, calendar: calendar)
            if groups.last?.id == id {
                groups[groups.count - 1].bookmarks.append(bookmark)
            } else {
                groups.append((id, title, [bookmark]))
            }
        }
        return groups.map { DeskSection(id: $0.id, title: $0.title, bookmarks: $0.bookmarks) }
    }

    static func bucket(_ day: Date, now: Date, calendar: Calendar) -> (String, String) {
        if calendar.isDate(day, inSameDayAs: now) { return ("today", "Today") }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(day, inSameDayAs: yesterday) {
            return ("yesterday", "Yesterday")
        }
        if calendar.isDate(day, equalTo: now, toGranularity: .weekOfYear) { return ("week", "This Week") }
        if calendar.isDate(day, equalTo: now, toGranularity: .month) { return ("month", "This Month") }
        return ("earlier", "Earlier")
    }

    static func highlighted(_ text: String, query: String) -> AttributedString {
        var attributed = AttributedString(text)
        let needle = DeskQuery.parse(query).freeText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return attributed }
        var search = text.startIndex
        while let found = text.range(of: needle, options: [.caseInsensitive], range: search..<text.endIndex) {
            if let range = Range(found, in: attributed) {
                attributed[range].backgroundColor = .yellow.opacity(0.45)
            }
            search = found.upperBound
            if search == text.endIndex { break }
        }
        return attributed
    }

    static func ruleMatchCount(_ rules: SpaceRules, bookmarks: [Bookmark]) -> Int {
        bookmarks.reduce(into: 0) { total, bookmark in
            if rules.matches(bookmark) { total += 1 }
        }
    }

    struct LibraryHealthCounts: Equatable, Sendable {
        var unfiled: Int
        var duplicates: Int
        var unresolved: Int
        var unembedded: Int
    }

    static func healthCounts(
        bookmarks: [Bookmark],
        duplicateGroups: Int,
        embeddedIds: Set<String>
    ) -> LibraryHealthCounts {
        LibraryHealthCounts(
            unfiled: bookmarks.filter { $0.spaceId == nil }.count,
            duplicates: duplicateGroups,
            unresolved: bookmarks.filter { $0.sourceType == nil && link($0) != nil }.count,
            unembedded: bookmarks.filter { !embeddedIds.contains($0.id) }.count
        )
    }

    struct SpaceDeskStats: Equatable, Sendable {
        var count: Int
        var newestAdded: Int64?
        var hosts: [String]
        var authors: [String]
    }

    static func spaceStats(_ bookmarks: [Bookmark]) -> SpaceDeskStats {
        var hosts: [String: Int] = [:]
        var authors: [String: Int] = [:]
        var newest: Int64?
        for bookmark in bookmarks {
            if let host = host(bookmark) { hosts[host, default: 0] += 1 }
            if let author = nonempty(bookmark.authorName) ?? nonempty(bookmark.authorUsername) {
                authors[author, default: 0] += 1
            }
            let added = bookmark.addedAt
            if newest == nil || added > newest! { newest = added }
        }
        return SpaceDeskStats(
            count: bookmarks.count,
            newestAdded: bookmarks.isEmpty ? nil : newest,
            hosts: topKeys(hosts),
            authors: topKeys(authors)
        )
    }

    private static func topKeys(_ counts: [String: Int]) -> [String] {
        counts.sorted { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value > rhs.value }
            return lhs.key < rhs.key
        }.prefix(3).map(\.key)
    }

    static func suggestedSpaceName(from bookmarks: [Bookmark]) -> String {
        var documentFrequency: [String: Int] = [:]
        var score: [String: Double] = [:]
        let docs = bookmarks.map { bookmark -> [String] in
            let raw = ([bookmark.title, bookmark.sourceTitle].compactMap { $0 } + bookmark.tags).joined(separator: " ")
            let words = raw.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count > 2 }
            return Array(Set(words))
        }
        let total = max(docs.count, 1)
        for doc in docs {
            for word in doc { documentFrequency[word, default: 0] += 1 }
        }
        for doc in docs {
            var termCount: [String: Int] = [:]
            for word in doc { termCount[word, default: 0] += 1 }
            for (word, count) in termCount {
                let idf = log(Double(total) / Double(documentFrequency[word] ?? 1))
                score[word, default: 0] += Double(count) * max(idf, 0.1)
            }
        }
        let ranked = score.sorted { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value > rhs.value }
            return lhs.key < rhs.key
        }
        let words = ranked.prefix(3).map(\.key)
        if words.isEmpty { return "New Space" }
        return words.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }
}
