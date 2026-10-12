import Foundation

/// Fetches an https page title with a hard timeout and a hard byte cap.
enum PageTitleFetcher {
    static let byteCap = 512 * 1024
    static let timeout: TimeInterval = 5

    static func title(for raw: String, session: URLSession = .shared) async -> String? {
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(), scheme == "https" else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue("text/html", forHTTPHeaderField: "Accept")
        let config = session.configuration
        _ = config
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
            var data = Data()
            data.reserveCapacity(min(byteCap, 16_384))
            for try await byte in bytes {
                data.append(byte)
                if data.count >= byteCap { break }
            }
            guard let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                return nil
            }
            return parseTitle(html)
        } catch {
            return nil
        }
    }

    static func parseTitle(_ html: String) -> String? {
        if let property = firstMeta(html, property: "og:title") { return property }
        guard let start = html.range(of: "<title", options: .caseInsensitive),
              let open = html.range(of: ">", range: start.upperBound..<html.endIndex),
              let close = html.range(of: "</title>", options: .caseInsensitive, range: open.upperBound..<html.endIndex) else {
            return nil
        }
        let raw = String(html[open.upperBound..<close.lowerBound])
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func firstMeta(_ html: String, property: String) -> String? {
        let pattern = "<meta[^>]+(?:property|name)=[\"']\(property)[\"'][^>]*>"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return nil }
        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        guard let match = regex.firstMatch(in: html, range: range),
              let whole = Range(match.range, in: html) else { return nil }
        let tag = String(html[whole])
        guard let content = tag.range(of: "content=[\"']([^\"']+)[\"']", options: .regularExpression) else { return nil }
        let value = tag[content].replacingOccurrences(of: "content=\"", with: "").replacingOccurrences(of: "content='", with: "")
        let trimmed = value.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        return trimmed.isEmpty ? nil : trimmed
    }
}
