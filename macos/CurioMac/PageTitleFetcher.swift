import Foundation

/// Fetches an https page title with an overall deadline, a hard byte cap, and a redirect guard.
enum PageTitleFetcher {
    static let byteCap = 512 * 1024
    /// Longest the connection may sit idle between packets.
    static let timeout: TimeInterval = 5
    /// Longest the whole fetch may take, however slowly a server drips bytes.
    static let resourceDeadline: TimeInterval = 10
    static let maxTitleLength = 300

    /// A session of its own: no cookies, no credentials, no cache, and a resource deadline, so a
    /// page fetch shares nothing with the rest of the app and cannot be held open by a slow drip.
    static func makeSession(
        protocolClasses: [AnyClass] = [],
        resourceDeadline: TimeInterval = PageTitleFetcher.resourceDeadline
    ) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = resourceDeadline
        config.httpCookieStorage = nil
        config.httpCookieAcceptPolicy = .never
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.waitsForConnectivity = false
        if !protocolClasses.isEmpty { config.protocolClasses = protocolClasses }
        return URLSession(configuration: config)
    }

    static func title(for raw: String, session: URLSession? = nil) async -> String? {
        guard let url = URL(string: raw), isFetchable(url) else { return nil }
        let owned = session == nil
        let session = session ?? makeSession()
        defer { if owned { session.finishTasksAndInvalidate() } }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue("text/html", forHTTPHeaderField: "Accept")
        do {
            let (bytes, response) = try await session.bytes(for: request, delegate: RedirectGuard())
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
            var data = Data()
            data.reserveCapacity(min(byteCap, 16_384))
            for try await byte in bytes {
                data.append(byte)
                if data.count >= byteCap { break }
            }
            return parseTitle(String(decoding: data, as: UTF8.self))
        } catch {
            return nil
        }
    }

    /// The same test for the first request and for every redirect hop: https, on a public host, so a
    /// pasted or redirected link can never make the desk probe loopback or the user's LAN.
    static func isFetchable(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https" else { return false }
        return PublicHostPolicy.isPublicHTTPURL(url)
    }

    /// Declines a redirect the fetcher would not have started, so the 3xx itself is the answer.
    private final class RedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(PageTitleFetcher.isFetchable(request.url) ? request : nil)
        }
    }

    static func parseTitle(_ html: String) -> String? {
        if let property = metaContent(html, key: "og:title").flatMap(clean) { return property }
        guard let regex = try? NSRegularExpression(
            pattern: "<title\\b[^>]*>(.*?)</title>",
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) else { return nil }
        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        guard let match = regex.firstMatch(in: html, range: range),
              let body = Range(match.range(at: 1), in: html) else { return nil }
        return clean(String(html[body]))
    }

    /// The `content` of the first `<meta>` whose `property` or `name` is `key`, with the closing
    /// quote matching the opening one so an apostrophe inside double quotes survives.
    private static func metaContent(_ html: String, key: String) -> String? {
        guard let tags = try? NSRegularExpression(
            pattern: "<meta\\b(?:[^>\"']|\"[^\"]*\"|'[^']*')*>",
            options: .caseInsensitive
        ), let attributes = try? NSRegularExpression(
            pattern: "([A-Za-z_:][-A-Za-z0-9_:.]*)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s\"'>]+))"
        ) else { return nil }
        let whole = NSRange(html.startIndex..<html.endIndex, in: html)
        for tag in tags.matches(in: html, range: whole) {
            guard let tagRange = Range(tag.range, in: html) else { continue }
            let text = String(html[tagRange])
            var values: [String: String] = [:]
            let inner = NSRange(text.startIndex..<text.endIndex, in: text)
            for attribute in attributes.matches(in: text, range: inner) {
                guard let name = Range(attribute.range(at: 1), in: text) else { continue }
                let value = (2...4).lazy
                    .compactMap { Range(attribute.range(at: $0), in: text) }
                    .first
                    .map { String(text[$0]) } ?? ""
                let attributeName = text[name].lowercased()
                if values[attributeName] == nil { values[attributeName] = value }
            }
            let label = (values["property"] ?? values["name"])?.lowercased()
            if label == key, let content = values["content"], clean(content) != nil { return content }
        }
        return nil
    }

    private static func clean(_ raw: String) -> String? {
        // A page controls its title: drop C0/C1 controls and bidi embeddings/overrides/isolates so
        // a stored title can't hide text or reorder what the desk shows (e.g. "invoice" + U+202E + "fdp.exe" rendering as "invoiceexe.pdf").
        var visible = String.UnicodeScalarView()
        visible.append(contentsOf: decodeEntities(raw).unicodeScalars.filter { !isHiddenControl($0) })
        let words = String(visible).split(whereSeparator: \.isWhitespace)
        let collapsed = words.joined(separator: " ")
        let clipped = String(collapsed.prefix(maxTitleLength)).trimmingCharacters(in: .whitespaces)
        return clipped.isEmpty ? nil : clipped
    }

    private static let namedEntities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
        "ndash": "–", "mdash": "—", "hellip": "…", "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”"
    ]

    /// One pass, so `&amp;lt;` becomes `&lt;` and not `<`.
    private static func decodeEntities(_ text: String) -> String {
        guard text.contains("&"),
              let regex = try? NSRegularExpression(pattern: "&(#[xX][0-9A-Fa-f]{1,6}|#[0-9]{1,7}|[A-Za-z]{2,8});") else {
            return text
        }
        var result = ""
        var cursor = text.startIndex
        let whole = NSRange(text.startIndex..<text.endIndex, in: text)
        for match in regex.matches(in: text, range: whole) {
            guard let full = Range(match.range, in: text), let body = Range(match.range(at: 1), in: text) else { continue }
            result += text[cursor..<full.lowerBound]
            result += replacement(for: String(text[body])) ?? String(text[full])
            cursor = full.upperBound
        }
        result += text[cursor...]
        return result
    }

    /// Whitespace controls (tab, newline, …) are kept so the split above turns them into spaces.
    private static func isHiddenControl(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.properties.isWhitespace { return false }
        switch scalar.value {
        case 0x00...0x1F, 0x7F...0x9F, 0x202A...0x202E, 0x2066...0x2069: return true
        default: return false
        }
    }

    private static func replacement(for entity: String) -> String? {
        guard entity.hasPrefix("#") else { return namedEntities[entity] }
        let digits = entity.dropFirst()
        let scalar: UInt32?
        if digits.first == "x" || digits.first == "X" {
            scalar = UInt32(digits.dropFirst(), radix: 16)
        } else {
            scalar = UInt32(digits)
        }
        guard let scalar, let unicode = Unicode.Scalar(scalar) else { return nil }
        return String(Character(unicode))
    }
}
