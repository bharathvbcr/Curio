import Foundation

/// First http(s) link in free text, shared by the Mac desk and the iOS repository.
/// Kotlin twin: `data/repo/CapturedLink.kt`. The decision is the fixture
/// `ios/CurioTests/Fixtures/captured-urls.txt`, not `URLComponents` (it rewrites hosts,
/// rejects a second `#`, and disagrees with `java.net.URI` about backslash and `%40`).
enum CapturedLink {

    /// The matched token with the fragment removed, or nil. Port, path, query, and host
    /// spelling stay as written. A rejected first candidate is not replaced by a later link.
    static func first(in text: String) -> String? {
        guard let token = httpToken(in: text) else { return nil }
        // U+0000 is not a boundary. One anywhere in the token, including the fragment, rejects it.
        if token.contains("\u{0000}") { return nil }
        let defrag: String
        if let hash = token.firstIndex(of: "#") {
            defrag = String(token[..<hash])
        } else {
            defrag = token
        }
        return accepted(defrag) ? defrag : nil
    }

    private static let maxHostScalars = 2048

    private static func httpToken(in text: String) -> String? {
        let https = text.range(of: "https://", options: [.caseInsensitive])
        let http = text.range(of: "http://", options: [.caseInsensitive])
        let start: String.Index
        switch (https?.lowerBound, http?.lowerBound) {
        case (nil, nil):
            return nil
        case (let bound?, nil), (nil, let bound?):
            start = bound
        case (let a?, let b?):
            start = min(a, b)
        }
        let tail = text[start...]
        let end = tail.firstIndex(where: isBoundary) ?? tail.endIndex
        guard end > start else { return nil }
        return String(tail[..<end])
    }

    /// `isWhitespace` is Unicode White_Space, and a CRLF pair is one `Character`, so it has to
    /// be tested here. Kotlin sees CR and LF as two chars; both are in `isUnicodeSpace`.
    private static func isBoundary(_ ch: Character) -> Bool {
        ch.isWhitespace || ch.isNewline
    }

    private static func accepted(_ url: String) -> Bool {
        let rest: Substring
        if url.range(of: "https://", options: [.caseInsensitive, .anchored]) != nil {
            rest = url.dropFirst(8)
        } else if url.range(of: "http://", options: [.caseInsensitive, .anchored]) != nil {
            rest = url.dropFirst(7)
        } else {
            return false
        }
        guard !rest.isEmpty, let authority = authority(in: rest), !authority.isEmpty else { return false }
        if authority.contains("@") || authority.contains("\u{0000}") { return false }
        if authority.hasPrefix("[") { return ipv6Authority(authority) }
        if authority.contains("%") || authority.contains("\\") { return false }
        guard let host = dnsHost(authority) else { return false }
        return isDNSHost(host)
    }

    /// Authority up to `/` or `?`. A backslash before either is a host backslash and is rejected.
    private static func authority(in rest: Substring) -> String? {
        var end = rest.startIndex
        while end < rest.endIndex {
            let ch = rest[end]
            if ch == "/" || ch == "?" { break }
            if ch == "\\" { return nil }
            end = rest.index(after: end)
        }
        return String(rest[..<end])
    }

    private static func ipv6Authority(_ authority: String) -> Bool {
        guard let close = authority.firstIndex(of: "]"), close > authority.startIndex else { return false }
        let inner = authority[authority.index(after: authority.startIndex)..<close]
        let after = authority[authority.index(after: close)...]
        if !after.isEmpty && !isPortSuffix(String(after)) { return false }
        return isIPv6Literal(String(inner))
    }

    private static func dnsHost(_ authority: String) -> String? {
        guard let colon = authority.lastIndex(of: ":") else { return authority }
        let port = authority[authority.index(after: colon)...]
        if colon > authority.startIndex, isDigits(port) {
            let host = String(authority[..<colon])
            if host.isEmpty || host.contains(":") { return nil }
            return host
        }
        return nil
    }

    private static func isPortSuffix(_ text: String) -> Bool {
        guard text.count >= 2, text.hasPrefix(":") else { return false }
        return isDigits(text.dropFirst())
    }

    private static func isDigits<S: StringProtocol>(_ text: S) -> Bool {
        !text.isEmpty && text.allSatisfy { $0 >= "0" && $0 <= "9" && $0.unicodeScalars.count == 1 }
    }

    private static func isDNSHost(_ host: String) -> Bool {
        if host.isEmpty || host.unicodeScalars.count > maxHostScalars { return false }
        var check = host
        if check.hasSuffix(".") {
            check.removeLast()
            if check.isEmpty || check.hasSuffix(".") { return false }
        }
        let labels = check.split(separator: ".", omittingEmptySubsequences: false)
        if labels.isEmpty { return false }
        for label in labels {
            if label.isEmpty { return false }
            let scalars = label.unicodeScalars
            if scalars.first == "-" { return false }
            for scalar in scalars where !isHostScalar(scalar.value) {
                return false
            }
        }
        return true
    }

    /// Non-ASCII scalars use the Unicode letter categories (Lu, Ll, Lt, Lm, Lo).
    /// `Character.isLetter` also accepts letter numbers and other alphabetic marks.
    private static func isHostScalar(_ cp: UInt32) -> Bool {
        if cp < 0x80 {
            return (cp >= 0x30 && cp <= 0x39)
                || (cp >= 0x41 && cp <= 0x5A)
                || (cp >= 0x61 && cp <= 0x7A)
                || cp == 0x2D
        }
        guard let scalar = Unicode.Scalar(cp) else { return false }
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter:
            return true
        default:
            return false
        }
    }

    private static func isIPv6Literal(_ inner: String) -> Bool {
        let address: String
        if let mark = inner.firstIndex(of: "%") {
            let zone = inner[inner.index(after: mark)...]
            if zone.isEmpty || !zone.allSatisfy(isZoneChar) { return false }
            address = String(inner[..<mark])
        } else {
            address = inner
        }
        return isIPv6(address)
    }

    private static func isZoneChar(_ ch: Character) -> Bool {
        guard ch.unicodeScalars.count == 1, let cp = ch.unicodeScalars.first?.value else { return false }
        return (cp >= 0x30 && cp <= 0x39) || (cp >= 0x41 && cp <= 0x5A) || (cp >= 0x61 && cp <= 0x7A)
    }

    private static func isIPv6(_ address: String) -> Bool {
        if address.isEmpty || address.contains(":::") { return false }
        let halves = address.components(separatedBy: "::")
        if halves.count > 2 { return false }
        let compressed = halves.count == 2
        guard let left = hexSide(halves[0]) else { return false }
        let right: Int
        if compressed {
            guard let parsed = hexSide(halves[1]) else { return false }
            right = parsed
        } else {
            right = 0
        }
        let total = left + right
        return compressed ? total <= 7 : total == 8
    }

    private static func hexSide(_ side: String) -> Int? {
        if side.isEmpty { return 0 }
        if side.hasPrefix(":") || side.hasSuffix(":") { return nil }
        let parts = side.split(separator: ":", omittingEmptySubsequences: false)
        for part in parts where !isHexGroup(part) {
            return nil
        }
        return parts.count
    }

    private static func isHexGroup<S: StringProtocol>(_ text: S) -> Bool {
        let n = text.count
        if n < 1 || n > 4 { return false }
        for ch in text {
            guard ch.unicodeScalars.count == 1, let cp = ch.unicodeScalars.first?.value else { return false }
            let hex = (cp >= 0x30 && cp <= 0x39) || (cp >= 0x41 && cp <= 0x46) || (cp >= 0x61 && cp <= 0x66)
            if !hex { return false }
        }
        return true
    }
}
