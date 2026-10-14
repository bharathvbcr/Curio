package com.example.data.repo

import java.net.IDN
import java.net.URI
import java.net.URISyntaxException

/**
 * First http(s) link in free text. Swift twin: `CapturedLink.first`.
 * Port, path and query stay as written. The fragment is removed. Userinfo is not a link.
 *
 * `java.net.URI` leaves a non-ASCII host null instead of cutting it. [IDN.toASCII] then accepts
 * the whole label or the link is dropped — never a prefix such as `https://caf`. The saved
 * spelling is the matched token (so a title snippet can still find it), not punycode.
 */
internal fun firstCapturedLink(text: String): String? {
    val token = httpToken(text) ?: return null
    val uri = try {
        URI(token)
    } catch (_: URISyntaxException) {
        return null
    }
    val scheme = uri.scheme?.lowercase() ?: return null
    if (scheme != "http" && scheme != "https") return null
    if (uri.userInfo != null) return null
    if (uri.host.isNullOrEmpty() && !acceptedUnicodeHost(token)) return null
    val hash = token.indexOf('#')
    return if (hash >= 0) token.substring(0, hash) else token
}

private fun httpToken(text: String): String? {
    val https = indexOfScheme(text, "https://")
    val http = indexOfScheme(text, "http://")
    val start = when {
        https == null -> http
        http == null -> https
        else -> minOf(https, http)
    } ?: return null
    var end = start
    while (end < text.length && !text[end].isWhitespace()) end++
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

/** True when the authority host is a non-ASCII name [IDN] accepts in full. */
private fun acceptedUnicodeHost(token: String): Boolean {
    val host = authorityHost(token) ?: return false
    if (host.none { it.code > 127 }) return false
    return try {
        IDN.toASCII(host).isNotEmpty()
    } catch (_: IllegalArgumentException) {
        false
    }
}

private fun authorityHost(token: String): String? {
    val sep = token.indexOf("://")
    if (sep < 0 || sep + 3 >= token.length) return null
    var rest = token.substring(sep + 3)
    val cut = rest.indexOfAny(charArrayOf('/', '?', '#'))
    if (cut >= 0) rest = rest.substring(0, cut)
    if (rest.isEmpty() || '@' in rest) return null
    if (rest.startsWith("[")) {
        val end = rest.indexOf(']')
        if (end < 1) return null
        return rest.substring(1, end)
    }
    val colon = rest.lastIndexOf(':')
    if (colon > 0 && rest.substring(colon + 1).all { it.isDigit() }) {
        return rest.substring(0, colon)
    }
    return rest
}
