package com.example.data.local

import org.json.JSONArray

/**
 * Canonical owner of the bookmark `tags` column encoding.
 *
 * Tags were historically stored as comma-separated CSV, which silently corrupts any tag that
 * itself contains a comma (LLM analyzers emit such tags regularly): "ml, transformers" stored
 * next to "ai" round-trips as three tags. New writes are JSON arrays; the decoder still reads
 * legacy CSV rows so no migration or data rewrite is needed.
 */
object TagCodec {

    /** Encodes tags as a JSON array; null for an effectively-empty list (column stays unset). */
    fun encode(tags: List<String>): String? {
        val cleaned = tags.map { replaceLoneSurrogates(it).trim(::isTrimmable) }.filter { it.isNotEmpty() }
        if (cleaned.isEmpty()) return null
        return JSONArray(cleaned).toString()
    }

    /**
     * A Kotlin string can hold an unpaired surrogate (a truncated emoji) and `org.json` writes it
     * through raw, but [decode] rejects one as an invalid Unicode string, which would wipe the whole
     * row's tags. U+FFFD is what Swift substitutes when iOS builds the same string.
     */
    private fun replaceLoneSurrogates(s: String): String {
        if (s.none { it.isSurrogate() }) return s
        val sb = StringBuilder(s.length)
        var i = 0
        while (i < s.length) {
            val c = s[i]
            if (c.isHighSurrogate() && i + 1 < s.length && s[i + 1].isLowSurrogate()) {
                sb.append(c).append(s[i + 1])
                i += 2
            } else {
                sb.append(if (c.isSurrogate()) '�' else c)
                i++
            }
        }
        return sb.toString()
    }

    /**
     * Decodes a stored value: a JSON array of strings first (current format), legacy CSV otherwise.
     *
     * A leading `[` does not make a value JSON — a legacy CSV row may start with a bracketed tag
     * (`[WIP],x`). [encode] only ever writes `["…"` or `[]`, so only a value that opens that way is
     * treated as JSON; if such a value is not then a well-formed JSON array whose elements are all
     * strings it is a truncated or corrupt write and degrades to an empty list rather than turning
     * JSON debris into tags.
     *
     * The array is parsed by [StrictStringArray], not `org.json`: that parser is lenient — it reads
     * `["a",1]` as `["a","1"]`, `["a",]` as `["a"]`, `["a" "b"]`, `["a"/*c*/]` and `["\x"]` as
     * tags — and iOS `TagCodec.decode` (Foundation `JSONDecoder`) rejects every one of them.
     */
    fun decode(raw: String?): List<String> {
        if (raw == null) return emptyList()
        val trimmed = raw.trim(::isTrimmable)
        if (trimmed.isEmpty()) return emptyList()
        if (looksLikeJsonArray(trimmed)) {
            return (StrictStringArray.parse(trimmed) ?: return emptyList())
                .map { it.trim(::isTrimmable) }.filter { it.isNotEmpty() }
        }
        return trimmed.split(",").map { it.trim(::isTrimmable) }.filter { it.isNotEmpty() }
    }

    /**
     * The trim set of iOS's `.whitespacesAndNewlines`: Unicode space, line and paragraph separators
     * plus U+0009..U+000D and U+0085. Kotlin's own `trim()` differs at both ends — it also strips
     * U+001C..U+001F and keeps U+0085 — so a value would decode differently on the two platforms.
     */
    private fun isTrimmable(c: Char): Boolean = when (Character.getType(c).toByte()) {
        Character.SPACE_SEPARATOR, Character.LINE_SEPARATOR, Character.PARAGRAPH_SEPARATOR -> true
        else -> c in '\u0009'..'\u000D' || c == '\u0085'
    }

    /** The shape [encode] writes: `[` followed by a quoted string, or an empty array. */
    private fun looksLikeJsonArray(trimmed: String): Boolean {
        if (!trimmed.startsWith("[")) return false
        val afterBracket = trimmed.drop(1).trimStart(::isTrimmable)
        return afterBracket.startsWith("\"") || afterBracket.startsWith("]")
    }
}

/**
 * RFC 8259 reader for exactly one thing: a JSON array whose elements are all strings. Returns null
 * for anything else — a non-string element, a trailing or doubled comma, a missing separator,
 * comments, single quotes, an unknown escape, a raw control character, a lone surrogate escape,
 * trailing content — so a caller can treat null as "corrupt" without depending on a lenient parser.
 * Only the four JSON whitespace characters are skipped between tokens.
 */
private class StrictStringArray private constructor(private val text: String) {
    private var pos = 0

    private fun skipWhitespace() {
        while (pos < text.length && text[pos].let { it == ' ' || it == '\t' || it == '\n' || it == '\r' }) pos++
    }

    private fun parseArray(): List<String>? {
        if (pos >= text.length || text[pos++] != '[') return null
        val out = ArrayList<String>()
        skipWhitespace()
        if (pos < text.length && text[pos] == ']') {
            pos++
        } else {
            while (true) {
                skipWhitespace()
                out += readString() ?: return null
                skipWhitespace()
                if (pos >= text.length) return null
                when (text[pos++]) {
                    ',' -> continue
                    ']' -> break
                    else -> return null
                }
            }
        }
        return if (pos == text.length) out else null
    }

    private fun readString(): String? {
        if (pos >= text.length || text[pos++] != '"') return null
        val sb = StringBuilder()
        while (true) {
            if (pos >= text.length) return null
            val c = text[pos++]
            when {
                c == '"' -> return sb.toString().takeIf(::hasNoLoneSurrogate)
                c < ' ' -> return null
                c != '\\' -> sb.append(c)
                else -> {
                    if (pos >= text.length) return null
                    when (text[pos++]) {
                        '"' -> sb.append('"')
                        '\\' -> sb.append('\\')
                        '/' -> sb.append('/')
                        'b' -> sb.append('\b')
                        'f' -> sb.append('\u000C')
                        'n' -> sb.append('\n')
                        'r' -> sb.append('\r')
                        't' -> sb.append('\t')
                        'u' -> sb.append(readHex4() ?: return null)
                        else -> return null
                    }
                }
            }
        }
    }

    private fun readHex4(): Char? {
        if (pos + 4 > text.length) return null
        var value = 0
        repeat(4) {
            val digit = when (val h = text[pos++]) {
                in '0'..'9' -> h - '0'
                in 'a'..'f' -> h - 'a' + 10
                in 'A'..'F' -> h - 'A' + 10
                else -> return null
            }
            value = value * 16 + digit
        }
        return value.toChar()
    }

    /** A `\ud800` escape without its low half is not a Unicode string; iOS rejects it too. */
    private fun hasNoLoneSurrogate(s: String): Boolean {
        var i = 0
        while (i < s.length) {
            val c = s[i]
            if (c.isHighSurrogate()) {
                if (i + 1 >= s.length || !s[i + 1].isLowSurrogate()) return false
                i += 2
            } else if (c.isLowSurrogate()) {
                return false
            } else {
                i++
            }
        }
        return true
    }

    companion object {
        fun parse(text: String): List<String>? = StrictStringArray(text).parseArray()
    }
}
