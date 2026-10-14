import Foundation

/// First http(s) link in free text, shared by the Mac desk and the iOS repository.
/// Kotlin twin: `data/repo/CapturedLink.kt`. Cases live in
/// `ios/CurioTests/Fixtures/captured-urls.txt`.
enum CapturedLink {

    /// Port, path and query are kept as written. The fragment is removed. A link with userinfo
    /// is rejected. `URLComponents.string` rewrites a non-ASCII host to punycode, which is not in
    /// the source text, so the title snippet would miss it. Once the parser has accepted the host,
    /// the matched token is returned instead — a label such as `café` stays whole.
    static func first(in text: String) -> String? {
        guard let token = httpToken(in: text),
              let components = URLComponents(string: token),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil else {
            return nil
        }
        guard let hash = token.firstIndex(of: "#") else { return token }
        return String(token[..<hash])
    }

    /// The first `http://` or `https://` and the non-whitespace run that follows it.
    /// A rejected token is not replaced with a later one.
    private static func httpToken(in text: String) -> String? {
        let starts = ["https://", "http://"].compactMap { text.range(of: $0, options: [.caseInsensitive]) }
        guard let start = starts.min(by: { $0.lowerBound < $1.lowerBound })?.lowerBound else { return nil }
        let tail = text[start...]
        let end = tail.firstIndex(where: \.isWhitespace) ?? tail.endIndex
        guard end > start else { return nil }
        return String(tail[..<end])
    }
}
