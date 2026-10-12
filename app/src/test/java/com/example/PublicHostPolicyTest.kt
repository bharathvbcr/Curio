package com.example

import com.example.data.net.PublicHostPolicy
import okhttp3.HttpUrl.Companion.toHttpUrl
import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * Golden vectors for [PublicHostPolicy]. The SAME vectors live in the iOS twin's test
 * (`ios/CurioTests/PublicHostPolicyTests.swift`) — keep the two lists identical.
 */
class PublicHostPolicyTest {

    private val urlVectors: List<Pair<String, Boolean>> = listOf(
        // Public.
        "https://example.com/a" to true,
        "http://example.com" to true,
        "HTTPS://Example.COM/x" to true,
        "https://sub.domain.example.co.uk:8443/p?q=1#f" to true,
        "http://example.com.:80/" to true,
        "https://8.8.8.8/" to true,
        "http://1.1.1.1:8080/x" to true,
        "https://172.15.0.1/" to true,
        "https://172.32.0.1/" to true,
        "https://100.63.255.255/" to true,
        "https://100.128.0.1/" to true,
        "https://11.0.0.1/" to true,
        "https://169.255.0.1/" to true,
        "https://192.169.0.1/" to true,
        "https://[2606:4700:4700::1111]/" to true,
        "https://[::ffff:8.8.8.8]/" to true,
        "https://[64:ff9b::808:808]/" to true,
        "https://[2002:808:808::]/" to true,
        "http://127.0.0.1@example.com/" to true,
        // Scheme.
        "ftp://example.com/" to false,
        "file:///etc/passwd" to false,
        "javascript:alert(1)" to false,
        "mailto:a@b.example" to false,
        // Names.
        "http://localhost/" to false,
        "http://LOCALHOST:8080/" to false,
        "http://localhost./" to false,
        "http://foo.localhost/" to false,
        "http://printer.local/" to false,
        "http://printer.local./" to false,
        "http://nas/" to false,
        "http://foo.123/" to false,
        // IPv4 literals.
        "http://127.0.0.1/" to false,
        "http://127.1.2.3/" to false,
        "http://0.0.0.0/" to false,
        "http://10.0.0.1/" to false,
        "http://10.255.255.255/" to false,
        "http://172.16.0.1/" to false,
        "http://172.31.255.255/" to false,
        "http://192.168.1.1/" to false,
        "http://169.254.169.254/" to false,
        "http://100.64.0.1/" to false,
        "http://100.127.255.255/" to false,
        "http://224.0.0.1/" to false,
        "http://255.255.255.255/" to false,
        "http://user@127.0.0.1/" to false,
        "http://example.com@127.0.0.1/" to false,
        // Legacy IPv4 spellings.
        "http://2130706433/" to false,
        "http://0x7f.0.0.1/" to false,
        "http://017700000001/" to false,
        "http://127.1/" to false,
        "http://0177.0.0.1/" to false,
        "http://192.168.1/" to false,
        "http://10.1/" to false,
        "http://0xa9fea9fe/" to false,
        "http://0x7f.1/" to false,
        "http://134744072/" to true,
        // IPv6 literals.
        "http://[::1]/" to false,
        "http://[::]/" to false,
        "http://[fc00::1]/" to false,
        "http://[fd12:3456::1]/" to false,
        "http://[fe80::1]/" to false,
        "http://[febf::1]/" to false,
        "http://[fec0::1]/" to false,
        "http://[ff02::1]/" to false,
        "http://[::ffff:127.0.0.1]/" to false,
        "http://[::ffff:7f00:1]/" to false,
        "http://[::ffff:10.0.0.1]/" to false,
        "http://[::127.0.0.1]/" to false,
        "http://[64:ff9b::7f00:1]/" to false,
        "http://[2002:7f00:1::]/" to false,
        // Private-network suffixes (RFC 8375 home.arpa, .internal, and the .lan convention).
        "http://printer.home.arpa/" to false,
        "http://nas.internal/" to false,
        "http://router.lan/" to false,
        "http://ROUTER.LAN./" to false,
        // Spellings that decode to a private host or to a host with illegal characters.
        "https://127.0.0.1./" to false,
        "http://[0:0:0:0:0:0:0:1]/" to false,
        "http://[64:ff9b::a00:1]/" to false,
        "https://[fe80::1%25en0]/" to false,
        "http://127.0.0.1%00.example.com/" to false,
        "http://127.0.0.1%2F.example.com/" to false,
        "http://127.0.0.1%20.example.com/" to false,
        "http://127.0.0.1%09.example.com/" to false,
        "http://127.0.0.1%5C.example.com/" to false,
        "http://%31%32%37.0.0.1/" to false,
        "http://%6c%6f%63%61%6c%68%6f%73%74/" to false,
        "http://\\\\127.0.0.1/" to false,
        "http://１２７.０.０.１/" to false,
        "http://127。0。0。1/" to false,
        // Public hosts spelled with escapes or as IDNs (punycode).
        "http://exa%6dple.com/" to true,
        "https://xn--bcher-kva.example/" to true,
        "https://bücher.example/" to true,
        // Longer than a DNS name can be (253).
        ("http://" + "a.".repeat(126) + "com/") to false,
        // Unusable input.
        "" to false,
        "not a url" to false,
        "http://" to false,
    )

    private val hostVectors: List<Pair<String, Boolean>> = listOf(
        "example.com" to true,
        "EXAMPLE.com" to true,
        "example.com." to true,
        "8.8.8.8" to true,
        "2606:4700:4700::1111" to true,
        "[2606:4700:4700::1111]" to true,
        "" to false,
        "." to false,
        "localhost" to false,
        "[::1]" to false,
        "::1" to false,
        "fe80::1%en0" to false,
        "1::2::3" to false,
        ":::" to false,
        "1:2:3:4:5:6:7:8:9" to false,
        "1:2:3:4:5:6:7" to false,
        "12345::1" to false,
        "g::1" to false,
        "+1::1" to false,
        "::1.2.3" to false,
        "::256.1.1.1" to false,
        "1.2.3.4.5" to false,
        "0x.0.0.1" to false,
        "0x7f.1" to false,
        "+1.2.3.4" to false,
        "nas" to false,
        "134744072" to true,
        "0.0.0.256" to false,
        "256.0.0.1" to false,
        "999999999999" to false,
        "4294967296" to false,
        "4294967295" to false,
        "1.16777215" to true,
        "1.16777216" to false,
        // Only [a-z0-9.-] (hostnames) or hex digits, ':' and '.' (IPv6) are hosts at all.
        "127.0.0.1\u0000.example.com" to false,
        "127.0.0.1/.example.com" to false,
        "127.0.0.1 .example.com" to false,
        "127.0.0.1\t.example.com" to false,
        "127.0.0.1\\.example.com" to false,
        "exa_mple.com" to false,
        "exa mple.com" to false,
        "bücher.example" to false,
        "xn--bcher-kva.example" to true,
        "１２７.0.0.1" to false,
        "fe80::1%25en0" to false,
        "１:2::3" to false,
        "0:0:0:0:0:0:0:1" to false,
        "64:ff9b::a00:1" to false,
        "::ffff:a00:1" to false,
        // Private-network suffixes.
        "printer.home.arpa" to false,
        "nas.internal" to false,
        "router.lan" to false,
        "ROUTER.LAN." to false,
        "lan.example.com" to true,
        // The 253-character DNS limit.
        ("a.".repeat(125) + "com") to true,
        ("a.".repeat(126) + "com") to false,
    )

    @Test
    fun urlGoldenVectors() {
        for ((url, expected) in urlVectors) {
            assertEquals("$url expected public=$expected", expected, PublicHostPolicy.isPublicHttpUrl(url))
        }
    }

    /**
     * `http://127.0.0.1\@example.com/` is the one input the two platforms parse differently, so it
     * is deliberately NOT a shared vector (the iOS twin pins the opposite host). OkHttp follows the
     * WHATWG rule that `\` ends the authority of an http(s) URL, so the connection goes to
     * 127.0.0.1 and `@example.com/` is path; Foundation's `URL` keeps `127.0.0.1\` as user-info and
     * connects to example.com. Each platform's policy must judge the host ITS client dials: here
     * that is loopback, so the URL is refused.
     */
    @Test
    fun backslashBeforeAtSignIsJudgedOnTheHostOkHttpDials() {
        val text = "http://127.0.0.1\\@example.com/"

        assertEquals("127.0.0.1", text.toHttpUrl().host)
        assertEquals(false, PublicHostPolicy.isPublicHttpUrl(text))
        assertEquals(false, PublicHostPolicy.isPublicHttpUrl(text.toHttpUrl()))
    }

    @Test
    fun hostGoldenVectors() {
        for ((host, expected) in hostVectors) {
            assertEquals("$host expected public=$expected", expected, PublicHostPolicy.isPublicHost(host))
        }
    }
}
