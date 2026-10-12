package com.example.data.local

import org.json.JSONArray
import org.json.JSONTokener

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
        val cleaned = tags.map { it.trim() }.filter { it.isNotEmpty() }
        if (cleaned.isEmpty()) return null
        return JSONArray(cleaned).toString()
    }

    /**
     * Decodes a stored value: a JSON array of strings first (current format), legacy CSV otherwise.
     *
     * A leading `[` does not make a value JSON — a legacy CSV row may start with a bracketed tag
     * (`[WIP],x`), and the lenient `org.json` parser reads that as `["WIP"]` (dropping `x`) or fails
     * outright. [encode] only ever writes `["…"` or `[]`, so only a value that opens that way is
     * treated as JSON; if such a value then fails to parse it is a truncated or corrupt write and
     * degrades to an empty list rather than turning JSON debris into tags.
     */
    fun decode(raw: String?): List<String> {
        if (raw.isNullOrBlank()) return emptyList()
        val trimmed = raw.trim()
        if (looksLikeJsonArray(trimmed)) {
            return runCatching {
                val tokener = JSONTokener(trimmed)
                val arr = tokener.nextValue() as JSONArray
                check(tokener.nextClean() == END_OF_INPUT) { "trailing content after the array" }
                (0 until arr.length()).map { arr.optString(it).trim() }.filter { it.isNotEmpty() }
            }.getOrDefault(emptyList())
        }
        return trimmed.split(",").map { it.trim() }.filter { it.isNotEmpty() }
    }

    private const val END_OF_INPUT = '\u0000'

    /** The shape [encode] writes: `[` followed by a quoted string, or an empty array. */
    private fun looksLikeJsonArray(trimmed: String): Boolean {
        if (!trimmed.startsWith("[")) return false
        val afterBracket = trimmed.drop(1).trimStart()
        return afterBracket.startsWith("\"") || afterBracket.startsWith("]")
    }
}
