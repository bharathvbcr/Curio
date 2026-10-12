import Foundation
import Testing
@testable import Curio

/// Golden vectors for `PublicHostPolicy`. The SAME vectors live in the Kotlin twin's test
/// (`app/src/test/java/com/example/PublicHostPolicyTest.kt`) — keep the two lists identical.
@Suite("PublicHostPolicy")
struct PublicHostPolicyTests {

    static let urlVectors: [(String, Bool)] = [
        // Public.
        ("https://example.com/a", true),
        ("http://example.com", true),
        ("HTTPS://Example.COM/x", true),
        ("https://sub.domain.example.co.uk:8443/p?q=1#f", true),
        ("http://example.com.:80/", true),
        ("https://8.8.8.8/", true),
        ("http://1.1.1.1:8080/x", true),
        ("https://172.15.0.1/", true),
        ("https://172.32.0.1/", true),
        ("https://100.63.255.255/", true),
        ("https://100.128.0.1/", true),
        ("https://11.0.0.1/", true),
        ("https://169.255.0.1/", true),
        ("https://192.169.0.1/", true),
        ("https://[2606:4700:4700::1111]/", true),
        ("https://[::ffff:8.8.8.8]/", true),
        ("https://[64:ff9b::808:808]/", true),
        ("https://[2002:808:808::]/", true),
        ("http://127.0.0.1@example.com/", true),
        // Scheme.
        ("ftp://example.com/", false),
        ("file:///etc/passwd", false),
        ("javascript:alert(1)", false),
        ("mailto:a@b.example", false),
        // Names.
        ("http://localhost/", false),
        ("http://LOCALHOST:8080/", false),
        ("http://localhost./", false),
        ("http://foo.localhost/", false),
        ("http://printer.local/", false),
        ("http://printer.local./", false),
        ("http://nas/", false),
        ("http://foo.123/", false),
        // IPv4 literals.
        ("http://127.0.0.1/", false),
        ("http://127.1.2.3/", false),
        ("http://0.0.0.0/", false),
        ("http://10.0.0.1/", false),
        ("http://10.255.255.255/", false),
        ("http://172.16.0.1/", false),
        ("http://172.31.255.255/", false),
        ("http://192.168.1.1/", false),
        ("http://169.254.169.254/", false),
        ("http://100.64.0.1/", false),
        ("http://100.127.255.255/", false),
        ("http://224.0.0.1/", false),
        ("http://255.255.255.255/", false),
        ("http://user@127.0.0.1/", false),
        ("http://example.com@127.0.0.1/", false),
        // Legacy IPv4 spellings.
        ("http://2130706433/", false),
        ("http://0x7f.0.0.1/", false),
        ("http://017700000001/", false),
        ("http://127.1/", false),
        ("http://0177.0.0.1/", false),
        ("http://192.168.1/", false),
        ("http://10.1/", false),
        ("http://0xa9fea9fe/", false),
        ("http://0x7f.1/", false),
        ("http://134744072/", true),
        // IPv6 literals.
        ("http://[::1]/", false),
        ("http://[::]/", false),
        ("http://[fc00::1]/", false),
        ("http://[fd12:3456::1]/", false),
        ("http://[fe80::1]/", false),
        ("http://[febf::1]/", false),
        ("http://[fec0::1]/", false),
        ("http://[ff02::1]/", false),
        ("http://[::ffff:127.0.0.1]/", false),
        ("http://[::ffff:7f00:1]/", false),
        ("http://[::ffff:10.0.0.1]/", false),
        ("http://[::127.0.0.1]/", false),
        ("http://[64:ff9b::7f00:1]/", false),
        ("http://[2002:7f00:1::]/", false),
        // Private-network suffixes (RFC 8375 home.arpa, .internal, and the .lan convention).
        ("http://printer.home.arpa/", false),
        ("http://nas.internal/", false),
        ("http://router.lan/", false),
        ("http://ROUTER.LAN./", false),
        // Spellings that decode to a private host or to a host with illegal characters.
        ("https://127.0.0.1./", false),
        ("http://[0:0:0:0:0:0:0:1]/", false),
        ("http://[64:ff9b::a00:1]/", false),
        ("https://[fe80::1%25en0]/", false),
        ("http://127.0.0.1%00.example.com/", false),
        ("http://127.0.0.1%2F.example.com/", false),
        ("http://127.0.0.1%20.example.com/", false),
        ("http://127.0.0.1%09.example.com/", false),
        ("http://127.0.0.1%5C.example.com/", false),
        ("http://%31%32%37.0.0.1/", false),
        ("http://%6c%6f%63%61%6c%68%6f%73%74/", false),
        ("http://\\\\127.0.0.1/", false),
        ("http://\u{FF11}\u{FF12}\u{FF17}.\u{FF10}.\u{FF10}.\u{FF11}/", false),
        ("http://127\u{3002}0\u{3002}0\u{3002}1/", false),
        // Public hosts spelled with escapes or as IDNs (punycode).
        ("http://exa%6dple.com/", true),
        ("https://xn--bcher-kva.example/", true),
        ("https://b\u{FC}cher.example/", true),
        // Longer than a DNS name can be (253).
        ("http://" + String(repeating: "a.", count: 126) + "com/", false),
        // Unusable input.
        ("", false),
        ("not a url", false),
        ("http://", false),
    ]

    static let hostVectors: [(String, Bool)] = [
        ("example.com", true),
        ("EXAMPLE.com", true),
        ("example.com.", true),
        ("8.8.8.8", true),
        ("2606:4700:4700::1111", true),
        ("[2606:4700:4700::1111]", true),
        ("", false),
        (".", false),
        ("localhost", false),
        ("[::1]", false),
        ("::1", false),
        ("fe80::1%en0", false),
        ("1::2::3", false),
        (":::", false),
        ("1:2:3:4:5:6:7:8:9", false),
        ("1:2:3:4:5:6:7", false),
        ("12345::1", false),
        ("g::1", false),
        ("+1::1", false),
        ("::1.2.3", false),
        ("::256.1.1.1", false),
        ("1.2.3.4.5", false),
        ("0x.0.0.1", false),
        ("0x7f.1", false),
        ("+1.2.3.4", false),
        ("nas", false),
        ("134744072", true),
        ("0.0.0.256", false),
        ("256.0.0.1", false),
        ("999999999999", false),
        ("4294967296", false),
        ("4294967295", false),
        ("1.16777215", true),
        ("1.16777216", false),
        // Only [a-z0-9.-] (hostnames) or hex digits, ':' and '.' (IPv6) are hosts at all.
        ("127.0.0.1\u{0}.example.com", false),
        ("127.0.0.1/.example.com", false),
        ("127.0.0.1 .example.com", false),
        ("127.0.0.1\t.example.com", false),
        ("127.0.0.1\\.example.com", false),
        ("exa_mple.com", false),
        ("exa mple.com", false),
        ("b\u{FC}cher.example", false),
        ("xn--bcher-kva.example", true),
        ("\u{FF11}\u{FF12}\u{FF17}.0.0.1", false),
        ("fe80::1%25en0", false),
        ("\u{FF11}:2::3", false),
        ("0:0:0:0:0:0:0:1", false),
        ("64:ff9b::a00:1", false),
        ("::ffff:a00:1", false),
        // Private-network suffixes.
        ("printer.home.arpa", false),
        ("nas.internal", false),
        ("router.lan", false),
        ("ROUTER.LAN.", false),
        ("lan.example.com", true),
        // The 253-character DNS limit.
        (String(repeating: "a.", count: 125) + "com", true),
        (String(repeating: "a.", count: 126) + "com", false),
    ]

    @Test("URL golden vectors")
    func urlVectorsMatch() {
        for (text, expected) in Self.urlVectors {
            let actual = URL(string: text).map(PublicHostPolicy.isPublicHTTPURL) ?? false
            #expect(actual == expected, "\(text) expected public=\(expected) got \(actual)")
        }
    }

    /// `http://127.0.0.1\@example.com/` is the one input the two platforms parse differently, so it is
    /// deliberately NOT a shared vector (the Kotlin twin pins the opposite host). Foundation's `URL`
    /// keeps `127.0.0.1\` as user-info and connects to example.com; OkHttp ends the authority at the
    /// backslash and connects to 127.0.0.1. Each platform's policy must judge the host ITS client
    /// dials: here `URL.host`, which is what URLSession connects to.
    @Test("Backslash before '@' is judged on the host URLSession dials")
    func backslashBeforeAtSignIsJudgedOnTheDialledHost() throws {
        let url = try #require(URL(string: "http://127.0.0.1\\@example.com/"))

        #expect(url.host == "example.com")
        #expect(PublicHostPolicy.isPublicHTTPURL(url) == PublicHostPolicy.isPublicHost("example.com"))
        #expect(PublicHostPolicy.isPublicHTTPURL(url))
    }

    @Test("Host golden vectors")
    func hostVectorsMatch() {
        for (host, expected) in Self.hostVectors {
            #expect(PublicHostPolicy.isPublicHost(host) == expected, "\(host) expected public=\(expected)")
        }
    }
}
