import Foundation

/// Why two bookmarks were grouped. Recorded so the review UI can explain the match.
struct DuplicateReason: Equatable, Sendable, Hashable {
    var signal: String
    var detail: String
}

struct DuplicateCluster: Equatable, Sendable, Identifiable {
    var id: String
    var memberIds: [String]
    /// Strongest combined score in the cluster, from 0 to 1.
    var score: Double
    var reasons: [DuplicateReason]
    /// Lowest direct edge in the cluster. Transitive groups still show this link.
    var weakestLink: Double

    /// Safe to merge without review: every direct edge in the group is an identity match, not just
    /// the strongest one. Only a shared source or a repost reaches `exactScore`.
    var isExact: Bool { weakestLink >= DuplicateDetector.exactScore }
}

struct DuplicateReport: Equatable, Sendable {
    var clusters: [DuplicateCluster]
    var examinedPairs: Int
    var totalPairs: Int
    var cutShort: Bool
}

struct DuplicateItem: Sendable {
    var bookmark: Bookmark
    var embedding: [Float]?
}

/// Exact, near-duplicate text, and embedding similarity. Nothing here writes to the store.
enum DuplicateDetector {
    struct Options: Sendable {
        var textThreshold: Double = 0.80
        var cosineThreshold: Float = 0.92
        var maxComparisons: Int = 50_000
        var timeBudget: TimeInterval = 1.5
        var exhaustiveCap: Int = 200
        var neighborLimit: Int = 5
        var suppressedPairs: Set<String> = []
        var now: @Sendable () -> Date = { Date() }
    }

    /// Score of an identity match: the same `(sourceType, sourceId)`, or the same post reposted
    /// (identical text once an `RT @…:` prefix is stripped).
    static let exactScore = 0.999
    /// Two different bookmarks that link the same URL. A strong near-duplicate, never exact.
    static let sameLinkScore = 0.97
    /// One post quotes or replies to the other. Surfaced for review, never exact.
    static let quoteScore = 0.95
    /// Highest score any set of non-identity signals can reach.
    static let nearCeiling = 0.99

    static let hashCount = 128
    static let bandCount = 16
    static let rowsPerBand = 8

    static func detect(_ items: [DuplicateItem], options: Options = Options()) -> DuplicateReport {
        let ordered = items.sorted { $0.bookmark.id < $1.bookmark.id }
        let n = ordered.count
        let totalPairs = n < 2 ? 0 : n * (n - 1) / 2
        if n < 2 {
            return DuplicateReport(clusters: [], examinedPairs: 0, totalPairs: totalPairs, cutShort: false)
        }
        let deadline = options.now().addingTimeInterval(options.timeBudget)
        var examined = 0
        var cutShort = false
        var edges: [String: (Double, [DuplicateReason], Double)] = [:]

        func pairKey(_ a: String, _ b: String) -> String {
            a < b ? "\(a)\u{1f}\(b)" : "\(b)\u{1f}\(a)"
        }
        func stopped() -> Bool {
            if examined >= options.maxComparisons || options.now() >= deadline {
                cutShort = true
                return true
            }
            return false
        }
        func consider(_ i: Int, _ j: Int) {
            if i == j || stopped() { return }
            let left = ordered[i].bookmark
            let right = ordered[j].bookmark
            let key = pairKey(left.id, right.id)
            if options.suppressedPairs.contains(key) { return }
            if edges[key] != nil { return }
            examined += 1
            let (score, reasons) = scorePair(ordered[i], ordered[j], options: options)
            guard score > 0 else { return }
            edges[key] = (score, reasons, score)
        }

        var indexById: [String: Int] = [:]
        for (index, item) in ordered.enumerated() { indexById[item.bookmark.id] = index }

        var bySource: [String: [Int]] = [:]
        var byURL: [String: [Int]] = [:]
        for (index, item) in ordered.enumerated() {
            if let source = sourceKey(item.bookmark) {
                bySource[source, default: []].append(index)
            }
            if let url = normalizedURL(item.bookmark.url) {
                byURL[url, default: []].append(index)
            }
        }
        // Sorted keys keep a cut-short walk on the same groups every run.
        for key in bySource.keys.sorted() {
            guard let group = bySource[key], group.count > 1 else { continue }
            linkClique(group, consider: consider, stopped: stopped)
        }
        for key in byURL.keys.sorted() {
            guard let group = byURL[key], group.count > 1 else { continue }
            linkClique(group, consider: consider, stopped: stopped)
        }

        var buckets: [String: [Int]] = [:]
        for index in ordered.indices {
            let tokens = shingles(canonicalText(ordered[index].bookmark))
            // Fewer than three words yields no shingles. Hashing that is all UInt64.max,
            // so every short post would share one band and burn the comparison budget.
            if tokens.isEmpty { continue }
            let signature = minHash(tokens)
            for band in 0..<bandCount {
                let start = band * rowsPerBand
                let slice = signature[start..<(start + rowsPerBand)]
                let key = "\(band):" + slice.map(String.init).joined(separator: ",")
                buckets[key, default: []].append(index)
            }
        }
        for key in buckets.keys.sorted() {
            guard let group = buckets[key], group.count > 1 else { continue }
            let unique = Array(Set(group)).sorted()
            linkClique(unique, consider: consider, stopped: stopped)
            if cutShort { break }
        }

        let embedded = ordered.enumerated().compactMap { index, item -> (Int, [Float])? in
            guard let vector = usable(item.embedding) else { return nil }
            return (index, vector)
        }
        if !cutShort, embedded.count >= 2 {
            if embedded.count <= options.exhaustiveCap {
                for a in 0..<embedded.count {
                    for b in (a + 1)..<embedded.count {
                        consider(embedded[a].0, embedded[b].0)
                        if cutShort { break }
                    }
                    if cutShort { break }
                }
            } else {
                var byHost: [String: [Int]] = [:]
                for (index, _) in embedded {
                    byHost[hostKey(ordered[index].bookmark), default: []].append(index)
                }
                for key in byHost.keys.sorted() {
                    guard let group = byHost[key], group.count > 1 else { continue }
                    let vectors = group.map { idx -> (String, [Float]) in
                        (ordered[idx].bookmark.id, usable(ordered[idx].embedding) ?? [])
                    }
                    for (offset, index) in group.enumerated() {
                        let query = usable(ordered[index].embedding) ?? []
                        let neighbours = VectorSearch.topKScored(
                            query: query,
                            candidates: vectors.filter { $0.0 != ordered[index].bookmark.id },
                            k: options.neighborLimit,
                            minSimilarity: options.cosineThreshold
                        )
                        for (id, _) in neighbours {
                            if let other = indexById[id] { consider(index, other) }
                        }
                        _ = offset
                        if cutShort { break }
                    }
                    if cutShort { break }
                }
            }
        }

        var sets = UnionFind(count: n)
        for (key, value) in edges {
            let parts = key.split(separator: "\u{1f}").map(String.init)
            guard parts.count == 2, let i = indexById[parts[0]], let j = indexById[parts[1]] else { continue }
            if value.0 >= options.textThreshold || value.0 >= exactScore || value.0 >= Double(options.cosineThreshold) {
                sets.union(i, j)
            }
        }
        var clusters: [DuplicateCluster] = []
        for group in sets.groups(minimumSize: 2) {
            let ids = group.map { ordered[$0].bookmark.id }.sorted()
            var best = 0.0
            var weakest = 1.0
            var reasons: [DuplicateReason] = []
            var sawEdge = false
            for a in 0..<ids.count {
                for b in (a + 1)..<ids.count {
                    let key = pairKey(ids[a], ids[b])
                    guard let edge = edges[key] else { continue }
                    sawEdge = true
                    best = max(best, edge.0)
                    weakest = min(weakest, edge.0)
                    for reason in edge.1 where !reasons.contains(reason) {
                        reasons.append(reason)
                    }
                }
            }
            guard sawEdge else { continue }
            clusters.append(DuplicateCluster(
                id: ids.joined(separator: "|"),
                memberIds: ids,
                score: best,
                reasons: reasons,
                weakestLink: weakest
            ))
        }
        clusters.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.id < rhs.id
        }
        return DuplicateReport(
            clusters: clusters,
            examinedPairs: examined,
            totalPairs: totalPairs,
            cutShort: cutShort
        )
    }

    static func normalizedURL(_ raw: String?) -> String? {
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        if text.hasPrefix("//") { text = "https:" + text }
        if !text.contains("://") { text = "https://" + text }
        guard var components = URLComponents(string: text) else { return nil }
        let scheme = (components.scheme ?? "https").lowercased()
        guard scheme == "http" || scheme == "https", var host = components.host?.lowercased(), !host.isEmpty else {
            return nil
        }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        components.scheme = scheme
        components.host = host
        components.fragment = nil
        let dropped: Set<String> = ["fbclid", "ref", "s"]
        if let items = components.queryItems {
            let kept = items.filter { item in
                let name = item.name.lowercased()
                return !name.hasPrefix("utm_") && !dropped.contains(name)
            }
            components.queryItems = kept.isEmpty ? nil : kept
        }
        if components.path.count > 1, components.path.hasSuffix("/") {
            components.path.removeLast()
        }
        components.user = nil
        components.password = nil
        return components.url?.absoluteString
    }

    static func keeperId(in members: [Bookmark]) -> String? {
        members.min { lhs, rhs in
            let left = curationRank(lhs)
            let right = curationRank(rhs)
            if left != right { return left > right }
            if lhs.addedAt != rhs.addedAt { return lhs.addedAt < rhs.addedAt }
            return lhs.id < rhs.id
        }?.id
    }

    private static func curationRank(_ bookmark: Bookmark) -> Int {
        var rank = 0
        if bookmark.isFavorite { rank += 4 }
        if bookmark.isSavedForLater { rank += 2 }
        if let notes = bookmark.notes, !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { rank += 4 }
        rank += min(bookmark.tags.count, 4)
        if bookmark.spaceId != nil { rank += 1 }
        return rank
    }

    private static func linkClique(_ group: [Int], consider: (Int, Int) -> Void, stopped: () -> Bool) {
        let ids = group.sorted()
        for i in 0..<ids.count {
            for j in (i + 1)..<ids.count {
                if stopped() { return }
                consider(ids[i], ids[j])
            }
        }
    }

    /// Identity of a bookmark's primary source. The source type is part of the key because ids
    /// collide across types (`acme/widget` is both a GitHub repo and a Hugging Face model). Hugging
    /// Face datasets and spaces share the type and the `org/name` shape with models, and the data
    /// model does not record which one a row is, so the link's `/datasets/` or `/spaces/` prefix is
    /// the only evidence; a row whose link says neither keys as a model.
    static func sourceKey(_ bookmark: Bookmark) -> String? {
        guard let id = bookmark.sourceId?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
            return nil
        }
        let type = bookmark.sourceType?.rawValue ?? ""
        return "\(type)\u{1f}\(huggingFaceKind(bookmark))\u{1f}\(id)"
    }

    private static func huggingFaceKind(_ bookmark: Bookmark) -> String {
        guard bookmark.sourceType == .HUGGING_FACE,
              let link = normalizedURL(bookmark.url),
              let components = URLComponents(string: link),
              let host = components.host,
              host == "huggingface.co" || host.hasSuffix(".huggingface.co")
        else { return "" }
        let first = components.path.split(separator: "/").first.map(String.init) ?? ""
        return first == "datasets" || first == "spaces" ? first : ""
    }

    private static func scorePair(_ left: DuplicateItem, _ right: DuplicateItem, options: Options) -> (Double, [DuplicateReason]) {
        var signals: [(Double, DuplicateReason)] = []
        var identity = false
        if let key = sourceKey(left.bookmark), key == sourceKey(right.bookmark) {
            identity = true
            let id = left.bookmark.sourceId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            signals.append((1, DuplicateReason(signal: "exact", detail: "Same source \(id)")))
        }
        if let a = normalizedURL(left.bookmark.url), let b = normalizedURL(right.bookmark.url), a == b {
            signals.append((sameLinkScore, DuplicateReason(signal: "link", detail: "Same link")))
        }
        if sameRepost(left.bookmark, right.bookmark) {
            identity = true
            signals.append((1, DuplicateReason(signal: "exact", detail: "Same post, reposted")))
        } else if quotes(left.bookmark, right.bookmark) {
            signals.append((quoteScore, DuplicateReason(signal: "quote", detail: "Quotes the other post")))
        }
        let leftShingles = shingles(canonicalText(left.bookmark))
        let rightShingles = shingles(canonicalText(right.bookmark))
        if !leftShingles.isEmpty, !rightShingles.isEmpty {
            let estimate = jaccard(minHash(leftShingles), minHash(rightShingles))
            if estimate >= options.textThreshold {
                signals.append((estimate, DuplicateReason(signal: "text", detail: String(format: "Text %.0f%% alike", estimate * 100))))
            }
        }
        if let a = usable(left.embedding), let b = usable(right.embedding), a.count == b.count {
            let cosine = VectorSearch.cosineSimilarity(a, b)
            if cosine.isFinite, cosine >= options.cosineThreshold {
                signals.append((Double(cosine), DuplicateReason(signal: "semantic", detail: String(format: "Embedding %.0f%% alike", Double(cosine) * 100))))
            }
        }
        guard let best = signals.map(\.0).max() else { return (0, []) }
        if identity { return (1, signals.map(\.1)) }
        let bonus = 0.02 * Double(max(0, signals.count - 1))
        return (min(nearCeiling, best + bonus), signals.map(\.1))
    }

    private static func sameRepost(_ left: Bookmark, _ right: Bookmark) -> Bool {
        let a = strippedRepost(left.text)
        let b = strippedRepost(right.text)
        return a.count >= 40 && a.caseInsensitiveCompare(b) == .orderedSame
    }

    /// One post links the other's permalink — a quote or reply. Related, never the same post: the
    /// quoter's own text would be lost by a merge, and two such links can chain unrelated posts.
    private static func quotes(_ left: Bookmark, _ right: Bookmark) -> Bool {
        if let url = left.url, url.contains(right.id), right.id.count > 4 { return true }
        if let url = right.url, url.contains(left.id), left.id.count > 4 { return true }
        return false
    }

    private static func strippedRepost(_ text: String) -> String {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = value.range(of: #"^RT @\S+:\s*"#, options: .regularExpression) {
            value.removeSubrange(range)
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func canonicalText(_ bookmark: Bookmark) -> String {
        let title = bookmark.title ?? bookmark.sourceTitle ?? ""
        return strippedRepost(title + "\n" + bookmark.text)
    }

    private static func shingles(_ text: String) -> [String] {
        let words = text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        guard words.count >= 3 else { return [] }
        return (0...(words.count - 3)).map { words[$0..<$0 + 3].joined(separator: " ") }
    }

    private static func minHash(_ shingles: [String]) -> [UInt64] {
        var slots = [UInt64](repeating: .max, count: hashCount)
        for token in Set(shingles) {
            for seed in 0..<hashCount {
                let mixed = mix(token, UInt64(seed))
                if mixed < slots[seed] { slots[seed] = mixed }
            }
        }
        return slots
    }

    private static func jaccard(_ left: [UInt64], _ right: [UInt64]) -> Double {
        var equal = 0
        for index in 0..<hashCount where left[index] != .max && left[index] == right[index] {
            equal += 1
        }
        return Double(equal) / Double(hashCount)
    }

    private static func mix(_ token: String, _ seed: UInt64) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037 &+ seed &* 1_099_511_628_211
        for byte in token.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return hash
    }

    private static func usable(_ vector: [Float]?) -> [Float]? {
        guard let vector, !vector.isEmpty else { return nil }
        if vector.contains(where: { !$0.isFinite }) { return nil }
        if vector.allSatisfy({ $0 == 0 }) { return nil }
        return vector
    }

    private static func hostKey(_ bookmark: Bookmark) -> String {
        guard let url = normalizedURL(bookmark.url), let host = URLComponents(string: url)?.host else {
            return "_"
        }
        return host
    }
}
