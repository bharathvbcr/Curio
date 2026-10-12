package com.example.data.net

import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

/**
 * Decides whether a URL points at a host on the public internet, so background fetchers never probe
 * loopback, LAN or link-local machines on the user's behalf. Pure and deterministic: it inspects the
 * URL's text only and performs no DNS lookup. iOS twin: `Platform/PublicHostPolicy.swift` — the rule
 * set and the golden vectors in both test suites are identical, so change them together.
 *
 * A URL is public only when ALL of these hold (anything that cannot be parsed is rejected):
 * - the scheme is `http` or `https`;
 * - the host is non-empty and at most 253 characters (a trailing dot is ignored, case is ignored);
 * - the host uses only `[a-z0-9.-]` after lowercasing (IPv6 literals: hex digits, `:` and the
 *   `.` of an embedded IPv4 tail) — so a host that was percent-decoded or mapped into NUL, `/`,
 *   space, tab, `\`, `%`, `_` or non-ASCII characters is refused, never interpreted;
 * - the host is NOT `localhost`, `*.localhost`, `*.local`, `*.home.arpa`, `*.internal` or `*.lan`,
 *   and has at least one dot (a single-label name such as `nas` only ever resolves on a private
 *   network); IDN hosts are expected in their punycode form, which is what URL parsers return;
 * - an IPv4 literal is NOT in 0.0.0.0/8, 10/8, 100.64/10 (carrier-grade NAT), 127/8,
 *   169.254/16 (link-local), 172.16/12, 192.168/16, or 224.0.0.0/4 and above (multicast,
 *   reserved, broadcast);
 * - an IPv6 literal is NOT in ::/96 (unspecified, loopback, IPv4-compatible), fc00::/7 (unique
 *   local), fe80::/10 (link-local), fec0::/10 (site-local) or ff00::/8 (multicast), carries no
 *   zone id, and — when it embeds an IPv4 address as IPv4-mapped (::ffff:a.b.c.d), NAT64
 *   (64:ff9b::/96) or 6to4 (2002::/16) — that embedded address passes the IPv4 rule;
 * - hosts spelled as legacy IPv4 shorthand that `inet_aton` accepts (`2130706433`, `0x7f.1`,
 *   `0177.0.0.1`, `127.1`) are decoded and checked as IPv4. A host whose last label is numeric but
 *   does not decode is rejected.
 *
 * NOT covered (caller's responsibility): a public-looking DNS name that resolves to a private
 * address (DNS rebinding / split-horizon DNS — hostnames are never resolved here), redirects (check
 * every hop with this same function), and other special-purpose ranges that are not routable in
 * practice (TEST-NET, 198.18/15, 2001:db8::/32, Teredo).
 */
object PublicHostPolicy {

    /** `true` when [url] parses as an http(s) URL whose host passes the rules above. */
    fun isPublicHttpUrl(url: String): Boolean {
        val parsed = url.toHttpUrlOrNull() ?: return false
        return isPublicHttpUrl(parsed)
    }

    fun isPublicHttpUrl(url: HttpUrl): Boolean =
        (url.scheme == "http" || url.scheme == "https") && isPublicHost(url.host)

    /** Host-level rules (no scheme check). Accepts bracketed IPv6 (`[::1]`) and bare IPv6. */
    fun isPublicHost(rawHost: String): Boolean {
        var host = rawHost.lowercase()
        if (host.startsWith("[") && host.endsWith("]")) host = host.substring(1, host.length - 1)
        host = host.trimEnd('.')
        if (host.isEmpty() || host.length > MAX_HOST_LENGTH) return false

        // A URL parser may hand over a host that was percent-decoded (`%00`, `%2F`, `%20`, `%5C`) or
        // IDNA-mapped; anything beyond plain ASCII hostname / IPv6 characters is not a host to trust.
        val isIPv6 = host.contains(':')
        if (!host.all { if (isIPv6) it.isIPv6Char() else it.isHostnameChar() }) return false

        if (isIPv6) {
            val bytes = parseIPv6(host) ?: return false
            return isPublicIPv6(bytes)
        }
        if (host == "localhost" || NON_PUBLIC_SUFFIXES.any { host.endsWith(it) }) return false

        val lastLabel = host.substringAfterLast('.')
        if (isNumericLabel(lastLabel)) {
            val v4 = parseLegacyIPv4(host) ?: return false
            return isPublicIPv4(v4)
        }
        return host.contains('.')
    }

    /** Longest DNS name (without the trailing dot). */
    private const val MAX_HOST_LENGTH = 253

    /** Names that only ever resolve on a private network: `localhost`, mDNS, RFC 8375, RFC 6761-style and LAN conventions. */
    private val NON_PUBLIC_SUFFIXES = listOf(".localhost", ".local", ".home.arpa", ".internal", ".lan")

    private fun Char.isHostnameChar(): Boolean = this in 'a'..'z' || this in '0'..'9' || this == '.' || this == '-'

    private fun Char.isIPv6Char(): Boolean = this in '0'..'9' || this in 'a'..'f' || this == ':' || this == '.'

    // ── IPv4 ────────────────────────────────────────────────────────────────

    private fun isNumericLabel(label: String): Boolean {
        if (label.isEmpty()) return false
        if (label.startsWith("0x")) return label.drop(2).all { it.isAsciiHexDigit() }
        return label.all { it in '0'..'9' }
    }

    /**
     * `inet_aton` forms: 1-4 dot-separated parts, each decimal, `0`-prefixed octal or `0x` hex. The
     * last part fills the remaining bytes. Returns null when it does not decode.
     */
    private fun parseLegacyIPv4(host: String): Long? {
        val parts = host.split('.')
        if (parts.size !in 1..4) return null
        val values = parts.map { parseLegacyNumber(it) ?: return null }
        if (values.dropLast(1).any { it > 255 }) return null
        val lastLimit = 1L shl (8 * (5 - parts.size))
        if (values.last() >= lastLimit) return null
        var result = values.last()
        values.dropLast(1).forEachIndexed { index, value -> result = result or (value shl (8 * (3 - index))) }
        return result
    }

    private fun parseLegacyNumber(text: String): Long? {
        if (text.isEmpty() || text.length > 12) return null
        if (text.startsWith("0x")) return parseDigits(text.substring(2), 16)
        if (text.length > 1 && text.startsWith("0")) return parseDigits(text.substring(1), 8)
        return parseDigits(text, 10)
    }

    /** Strictly `radix` digits only — `toLongOrNull` alone would also accept a leading `+`/`-`. */
    private fun parseDigits(digits: String, radix: Int): Long? {
        if (digits.isEmpty() || !digits.all { it.isAsciiHexDigit() && Character.digit(it, 16) < radix }) return null
        return digits.toLongOrNull(radix)
    }

    private fun Char.isAsciiHexDigit(): Boolean = this in '0'..'9' || this in 'a'..'f' || this in 'A'..'F'

    private fun isPublicIPv4(value: Long): Boolean {
        val a = (value shr 24).toInt() and 0xff
        val b = (value shr 16).toInt() and 0xff
        return when (a) {
            0, 10, 127 -> false
            100 -> b !in 64..127
            169 -> b != 254
            172 -> b !in 16..31
            192 -> b != 168
            in 224..255 -> false
            else -> true
        }
    }

    // ── IPv6 ────────────────────────────────────────────────────────────────

    private fun parseIPv6(text: String): IntArray? {
        // Zone ids (`fe80::1%en0`) only occur on link-local addresses; reject outright.
        if (text.contains('%')) return null
        val halves = text.split("::")
        if (halves.size > 2) return null
        val compressed = halves.size == 2

        val head = parseGroups(halves[0], allowsDottedTail = !compressed) ?: return null
        val groups = head.toMutableList()
        if (compressed) {
            val tail = parseGroups(halves[1], allowsDottedTail = true) ?: return null
            if (head.size + tail.size > 7) return null
            repeat(8 - head.size - tail.size) { groups.add(0) }
            groups.addAll(tail)
        }
        if (groups.size != 8) return null
        return IntArray(16) { i -> if (i % 2 == 0) groups[i / 2] shr 8 else groups[i / 2] and 0xff }
    }

    private fun parseGroups(text: String, allowsDottedTail: Boolean): List<Int>? {
        if (text.isEmpty()) return emptyList()
        val pieces = text.split(':')
        val groups = mutableListOf<Int>()
        for ((index, piece) in pieces.withIndex()) {
            if (piece.contains('.')) {
                if (!allowsDottedTail || index != pieces.size - 1) return null
                val v4 = parseDottedQuad(piece) ?: return null
                groups.add((v4 shr 16).toInt())
                groups.add((v4 and 0xffff).toInt())
            } else {
                if (piece.length !in 1..4 || !piece.all { it.isAsciiHexDigit() }) return null
                groups.add(piece.toInt(16))
            }
        }
        return groups
    }

    /** Strict `a.b.c.d` (decimal, 0-255) as embedded in an IPv6 literal. */
    private fun parseDottedQuad(text: String): Long? {
        val parts = text.split('.')
        if (parts.size != 4) return null
        var result = 0L
        for (part in parts) {
            if (part.isEmpty() || part.length > 3 || !part.all { it in '0'..'9' }) return null
            val value = part.toInt()
            if (value > 255) return null
            result = (result shl 8) or value.toLong()
        }
        return result
    }

    private fun isPublicIPv6(b: IntArray): Boolean {
        fun embedded(offset: Int): Long =
            (b[offset].toLong() shl 24) or (b[offset + 1].toLong() shl 16) or (b[offset + 2].toLong() shl 8) or b[offset + 3].toLong()
        if ((0 until 12).all { b[it] == 0 }) return false
        if ((0 until 10).all { b[it] == 0 } && b[10] == 0xff && b[11] == 0xff) return isPublicIPv4(embedded(12))
        if (b[0] == 0x00 && b[1] == 0x64 && b[2] == 0xff && b[3] == 0x9b && (4 until 12).all { b[it] == 0 }) {
            return isPublicIPv4(embedded(12))
        }
        if (b[0] == 0x20 && b[1] == 0x02) return isPublicIPv4(embedded(2))
        if ((b[0] and 0xfe) == 0xfc) return false
        if (b[0] == 0xfe && (b[1] and 0x80) == 0x80) return false
        if (b[0] == 0xff) return false
        return true
    }
}
