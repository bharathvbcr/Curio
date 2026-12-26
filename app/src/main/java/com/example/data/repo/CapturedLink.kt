package com.example.data.repo

/**
 * First http(s) link in free text. Swift twin: `CapturedLink.first`.
 * The decision is `ios/CurioTests/Fixtures/captured-urls.txt`, not `java.net.URI`
 * (it throws on a second `#` and on some non-ASCII hosts, and it disagrees with
 * `URLComponents` about backslash and `%40`). The returned text is the matched token
 * with the fragment removed, not a parser's rewrite.
 */
internal fun firstCapturedLink(text: String): String? {
    val token = httpToken(text) ?: return null
    // U+0000 is not a boundary. One anywhere in the token, including the fragment, rejects it.
    if (token.indexOf('\u0000') >= 0) return null
    val hash = token.indexOf('#')
    val defrag = if (hash >= 0) token.substring(0, hash) else token
    return if (accepted(defrag)) defrag else null
}

private const val MAX_HOST_CODE_POINTS = 2048

private fun httpToken(text: String): String? {
    val https = indexOfScheme(text, "https://")
    val http = indexOfScheme(text, "http://")
    val start = when {
        https == null -> http
        http == null -> https
        else -> minOf(https, http)
    } ?: return null
    var end = start
    while (end < text.length && !isBoundary(text[end])) end++
    if (end == start) return null
    return text.substring(start, end)
}

private fun indexOfScheme(text: String, scheme: String): Int? {
    if (text.length < scheme.length) return null
    val last = text.length - scheme.length
    var i = 0
    while (i <= last) {
        if (text.regionMatches(i, scheme, 0, scheme.length, ignoreCase = true)) return i
        i++
    }
    return null
}

/** Unicode White_Space. Java's `isWhitespace` excludes `U+00A0` and includes `U+001C`. */
private fun isBoundary(c: Char): Boolean = isUnicodeSpace(c.code)

private fun isUnicodeSpace(cp: Int): Boolean = when (cp) {
    0x0009, 0x000A, 0x000B, 0x000C, 0x000D, 0x0020, 0x0085, 0x00A0, 0x1680,
    0x2028, 0x2029, 0x202F, 0x205F, 0x3000 -> true
    in 0x2000..0x200A -> true
    else -> false
}

private fun accepted(url: String): Boolean {
    val scheme = schemeLength(url) ?: return false
    if (scheme >= url.length) return false
    val rest = url.substring(scheme)
    val authEnd = authorityEnd(rest) ?: return false
    if (authEnd == 0) return false
    val authority = rest.substring(0, authEnd)
    if (authority.indexOf('@') >= 0 || authority.indexOf('\u0000') >= 0) return false
    if (authority.startsWith("[")) return ipv6Authority(authority)
    if (authority.indexOf('%') >= 0 || authority.indexOf('\\') >= 0) return false
    val host = dnsHost(authority) ?: return false
    return isDnsHost(host)
}

private fun schemeLength(url: String): Int? = when {
    url.regionMatches(0, "https://", 0, 8, ignoreCase = true) -> 8
    url.regionMatches(0, "http://", 0, 7, ignoreCase = true) -> 7
    else -> null
}

/** Index of `/` or `?`, or the end. A backslash before either rejects the link. */
private fun authorityEnd(rest: String): Int? {
    var i = 0
    while (i < rest.length) {
        val c = rest[i]
        if (c == '/' || c == '?') return i
        if (c == '\\') return null
        i++
    }
    return rest.length
}

private fun ipv6Authority(authority: String): Boolean {
    val close = authority.indexOf(']')
    if (close < 2) return false
    val inner = authority.substring(1, close)
    val after = authority.substring(close + 1)
    if (after.isNotEmpty() && !isPortSuffix(after)) return false
    return isIPv6Literal(inner)
}

private fun dnsHost(authority: String): String? {
    val colon = authority.lastIndexOf(':')
    if (colon > 0 && isDigits(authority.substring(colon + 1))) {
        val host = authority.substring(0, colon)
        if (host.isEmpty() || host.indexOf(':') >= 0) return null
        return host
    }
    if (authority.indexOf(':') >= 0) return null
    return authority
}

private fun isPortSuffix(text: String): Boolean {
    if (text.length < 2 || text[0] != ':') return false
    return isDigits(text.substring(1))
}

private fun isDigits(text: String): Boolean =
    text.isNotEmpty() && text.all { it in '0'..'9' }

private fun isDnsHost(host: String): Boolean {
    if (host.isEmpty() || host.codePointCount(0, host.length) > MAX_HOST_CODE_POINTS) return false
    var check = host
    if (check.endsWith(".")) {
        check = check.dropLast(1)
        if (check.isEmpty() || check.endsWith(".")) return false
    }
    val labels = labelsOf(check)
    if (labels.isEmpty()) return false
    for (label in labels) {
        if (!labelOk(label)) return false
    }
    return true
}

private fun labelsOf(host: String): List<String> {
    val out = ArrayList<String>()
    var start = 0
    for (i in host.indices) {
        if (host[i] == '.') {
            out.add(host.substring(start, i))
            start = i + 1
        }
    }
    out.add(host.substring(start))
    return out
}

private fun labelOk(label: String): Boolean {
    if (label.isEmpty()) return false
    if (label.codePointAt(0) == '-'.code) return false
    var i = 0
    while (i < label.length) {
        val cp = label.codePointAt(i)
        if (!isHostCodePoint(cp)) return false
        i += Character.charCount(cp)
    }
    return true
}

private fun isHostCodePoint(cp: Int): Boolean {
    if (cp < 0x80) {
        return cp in '0'.code..'9'.code || cp in 'A'.code..'Z'.code ||
            cp in 'a'.code..'z'.code || cp == '-'.code
    }
    return Character.isLetter(cp)
}

private fun isIPv6Literal(inner: String): Boolean {
    val mark = inner.indexOf('%')
    val address = if (mark >= 0) {
        val zone = inner.substring(mark + 1)
        if (zone.isEmpty() || !zone.all(::isZoneChar)) return false
        inner.substring(0, mark)
    } else {
        inner
    }
    return isIPv6(address)
}

private fun isZoneChar(c: Char): Boolean =
    c in '0'..'9' || c in 'A'..'Z' || c in 'a'..'z'

private fun isIPv6(address: String): Boolean {
    if (address.isEmpty() || address.contains(":::")) return false
    val marker = address.indexOf("::")
    if (marker >= 0 && address.indexOf("::", marker + 2) >= 0) return false
    val compressed = marker >= 0
    val left = hexSide(if (compressed) address.substring(0, marker) else address) ?: return false
    val right = if (compressed) hexSide(address.substring(marker + 2)) ?: return false else 0
    val total = left + right
    return if (compressed) total <= 7 else total == 8
}

private fun hexSide(side: String): Int? {
    if (side.isEmpty()) return 0
    if (side.startsWith(":") || side.endsWith(":")) return null
    val parts = side.split(':')
    for (part in parts) {
        if (!isHexGroup(part)) return null
    }
    return parts.size
}

private fun isHexGroup(text: String): Boolean {
    if (text.length !in 1..4) return false
    return text.all { it in '0'..'9' || it in 'a'..'f' || it in 'A'..'F' }
}
