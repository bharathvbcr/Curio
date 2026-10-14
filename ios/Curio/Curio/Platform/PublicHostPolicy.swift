import Foundation

/// Decides whether a URL points at a host on the public internet, so background fetchers never
/// probe loopback, LAN or link-local machines on the user's behalf. Pure and deterministic: it
/// inspects the URL's text only and performs no DNS lookup. Kotlin twin:
/// `data/net/PublicHostPolicy.kt` — the rule set and the golden vectors in both test suites are
/// identical, so change them together.
///
/// A URL is public only when ALL of these hold (anything that cannot be parsed is rejected):
/// - the scheme is `http` or `https`;
/// - the host is non-empty and at most 253 characters (a trailing dot is ignored, case is ignored);
/// - the host uses only `[a-z0-9.-]` after lowercasing (IPv6 literals: hex digits, `:` and the
///   `.` of an embedded IPv4 tail) — so a host that was percent-decoded or mapped into NUL, `/`,
///   space, tab, `\`, `%`, `_` or non-ASCII characters is refused, never interpreted;
/// - the host is NOT `localhost`, `*.localhost`, `*.local`, `*.home.arpa`, `*.internal` or `*.lan`,
///   and has at least one dot (a single-label name such as `nas` only ever resolves on a private
///   network); IDN hosts are expected in their punycode form, which is what URL parsers return;
/// - an IPv4 literal is NOT in 0.0.0.0/8, 10/8, 100.64/10 (carrier-grade NAT), 127/8,
///   169.254/16 (link-local), 172.16/12, 192.168/16, or 224.0.0.0/4 and above (multicast,
///   reserved, broadcast);
/// - an IPv6 literal is NOT in ::/96 (unspecified, loopback, IPv4-compatible), fc00::/7 (unique
///   local), fe80::/10 (link-local), fec0::/10 (site-local) or ff00::/8 (multicast), carries no
///   zone id, and — when it embeds an IPv4 address as IPv4-mapped (::ffff:a.b.c.d), NAT64
///   (64:ff9b::/96) or 6to4 (2002::/16) — that embedded address passes the IPv4 rule;
/// - hosts spelled as legacy IPv4 shorthand that `inet_aton` accepts (`2130706433`, `0x7f.1`,
///   `0177.0.0.1`, `127.1`) are decoded and checked as IPv4. A host whose last label is numeric
///   but does not decode is rejected.
///
/// NOT covered (caller's responsibility): a public-looking DNS name that resolves to a private
/// address (DNS rebinding / split-horizon DNS — hostnames are never resolved here), redirects
/// (check every hop with this same function), and other special-purpose ranges that are not
/// routable in practice (TEST-NET, 198.18/15, 2001:db8::/32, Teredo).
/// PageTitleFetcher is the caller that resolves a hostname and checks every address with isPublicHost before connecting; this policy still never resolves.
enum PublicHostPolicy {

    /// `true` when `url` is an http(s) URL whose host passes the rules above.
    static func isPublicHTTPURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return false
        }
        guard let host = url.host else { return false }
        return isPublicHost(host)
    }

    /// Host-level rules (no scheme check). Accepts bracketed IPv6 (`[::1]`) and bare IPv6.
    static func isPublicHost(_ rawHost: String) -> Bool {
        var host = rawHost.lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        while host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty, host.utf8.count <= maxHostLength else { return false }

        // A URL parser may hand over a host that was percent-decoded (`%00`, `%2F`, `%20`, `%5C`) or
        // IDNA-mapped; anything beyond plain ASCII hostname / IPv6 characters is not a host to trust.
        let isIPv6 = host.contains(":")
        guard host.unicodeScalars.allSatisfy({ isIPv6 ? isIPv6Scalar($0) : isHostnameScalar($0) }) else { return false }

        if isIPv6 {
            guard let bytes = parseIPv6(host) else { return false }
            return isPublicIPv6(bytes)
        }
        if host == "localhost" || nonPublicSuffixes.contains(where: { host.hasSuffix($0) }) { return false }

        let lastLabel = host.split(separator: ".", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        if isNumericLabel(lastLabel) {
            guard let v4 = parseLegacyIPv4(host) else { return false }
            return isPublicIPv4(v4)
        }
        return host.contains(".")
    }

    /// Longest DNS name (without the trailing dot).
    private static let maxHostLength = 253

    /// Names that only ever resolve on a private network: `localhost`, mDNS, RFC 8375, RFC 6761-style and LAN conventions.
    private static let nonPublicSuffixes = [".localhost", ".local", ".home.arpa", ".internal", ".lan"]

    private static func isHostnameScalar(_ scalar: Unicode.Scalar) -> Bool {
        (scalar >= "a" && scalar <= "z") || (scalar >= "0" && scalar <= "9") || scalar == "." || scalar == "-"
    }

    private static func isIPv6Scalar(_ scalar: Unicode.Scalar) -> Bool {
        (scalar >= "0" && scalar <= "9") || (scalar >= "a" && scalar <= "f") || scalar == ":" || scalar == "."
    }

    // MARK: - IPv4

    private static func isNumericLabel(_ label: String) -> Bool {
        if label.isEmpty { return false }
        if label.hasPrefix("0x") { return label.dropFirst(2).allSatisfy(\.isHexDigit) }
        return label.allSatisfy { $0 >= "0" && $0 <= "9" }
    }

    /// `inet_aton` forms: 1-4 dot-separated parts, each decimal, `0`-prefixed octal or `0x` hex.
    /// The last part fills the remaining bytes. Returns nil when it does not decode.
    private static func parseLegacyIPv4(_ host: String) -> UInt32? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count) else { return nil }
        var values: [UInt64] = []
        for part in parts {
            guard let value = parseLegacyNumber(String(part)) else { return nil }
            values.append(value)
        }
        for value in values.dropLast() where value > 255 { return nil }
        let lastLimit = UInt64(1) << UInt64(8 * (5 - parts.count))
        guard let last = values.last, last < lastLimit else { return nil }
        var result: UInt64 = last
        for (index, value) in values.dropLast().enumerated() {
            result |= value << UInt64(8 * (3 - index))
        }
        return UInt32(result)
    }

    private static func parseLegacyNumber(_ text: String) -> UInt64? {
        if text.isEmpty || text.count > 12 { return nil }
        if text.hasPrefix("0x") { return parseDigits(text.dropFirst(2), radix: 16) }
        if text.count > 1 && text.hasPrefix("0") { return parseDigits(text.dropFirst(), radix: 8) }
        return parseDigits(Substring(text), radix: 10)
    }

    /// Strictly `radix` digits only — `UInt64(_:radix:)` alone would also accept a leading `+`/`-`.
    private static func parseDigits(_ digits: Substring, radix: Int) -> UInt64? {
        guard !digits.isEmpty, digits.allSatisfy({ ($0.hexDigitValue ?? radix) < radix }) else { return nil }
        return UInt64(digits, radix: radix)
    }

    private static func isPublicIPv4(_ value: UInt32) -> Bool {
        let a = value >> 24
        let b = (value >> 16) & 0xff
        switch a {
        case 0, 10, 127: return false
        case 100: return !(64...127).contains(b)
        case 169: return b != 254
        case 172: return !(16...31).contains(b)
        case 192: return b != 168
        case 224...255: return false
        default: return true
        }
    }

    // MARK: - IPv6

    private static func parseIPv6(_ text: String) -> [UInt8]? {
        // Zone ids (`fe80::1%en0`) only occur on link-local addresses; reject outright.
        guard !text.contains("%") else { return nil }
        let halves = text.components(separatedBy: "::")
        guard halves.count <= 2 else { return nil }
        let compressed = halves.count == 2

        guard let head = parseGroups(halves[0], allowsDottedTail: !compressed) else { return nil }
        var groups = head
        if compressed {
            guard let tail = parseGroups(halves[1], allowsDottedTail: true),
                  head.count + tail.count <= 7 else { return nil }
            groups += [UInt16](repeating: 0, count: 8 - head.count - tail.count) + tail
        }
        guard groups.count == 8 else { return nil }
        return groups.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xff)] }
    }

    private static func parseGroups(_ text: String, allowsDottedTail: Bool) -> [UInt16]? {
        if text.isEmpty { return [] }
        let pieces = text.components(separatedBy: ":")
        var groups: [UInt16] = []
        for (index, piece) in pieces.enumerated() {
            if piece.contains(".") {
                guard allowsDottedTail, index == pieces.count - 1, let v4 = parseDottedQuad(piece) else { return nil }
                groups.append(UInt16(v4 >> 16))
                groups.append(UInt16(v4 & 0xffff))
            } else {
                guard (1...4).contains(piece.count), piece.allSatisfy(\.isHexDigit),
                      let value = UInt16(piece, radix: 16) else { return nil }
                groups.append(value)
            }
        }
        return groups
    }

    /// Strict `a.b.c.d` (decimal, 0-255) as embedded in an IPv6 literal.
    private static func parseDottedQuad(_ text: String) -> UInt32? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var result: UInt32 = 0
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  let value = UInt32(part), value <= 255 else { return nil }
            result = result << 8 | value
        }
        return result
    }

    private static func isPublicIPv6(_ b: [UInt8]) -> Bool {
        func embedded(_ offset: Int) -> UInt32 {
            (UInt32(b[offset]) << 24) | (UInt32(b[offset + 1]) << 16) | (UInt32(b[offset + 2]) << 8) | UInt32(b[offset + 3])
        }
        if b[0..<12].allSatisfy({ $0 == 0 }) { return false }
        if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xff && b[11] == 0xff { return isPublicIPv4(embedded(12)) }
        if b[0] == 0x00, b[1] == 0x64, b[2] == 0xff, b[3] == 0x9b, b[4..<12].allSatisfy({ $0 == 0 }) {
            return isPublicIPv4(embedded(12))
        }
        if b[0] == 0x20 && b[1] == 0x02 { return isPublicIPv4(embedded(2)) }
        if b[0] & 0xfe == 0xfc { return false }
        if b[0] == 0xfe && b[1] & 0x80 == 0x80 { return false }
        if b[0] == 0xff { return false }
        return true
    }
}
