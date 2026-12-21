import Foundation
import Testing
@testable import Curio

/// Pure formatting helpers used across the feed/cards.
///
/// Port of `app/src/test/java/com/example/CurioFormatTest.kt` (JUnit + Robolectric). The iOS
/// implementation under test is `Curio/Screens/CurioFormat.swift`, which claims byte-faithful
/// parity with the Kotlin `ui/CurioFormat.kt` helpers — every expected value below is carried
/// over from the Android test verbatim.
@Suite("CurioFormat (mirrors CurioFormatTest.kt)")
struct CurioFormatTests {

    /// Mirrors the Kotlin `bm(...)` factory: only the fields the formatting helpers inspect.
    private func bm(
        sourceType: SourceType? = nil,
        authorName: String? = nil,
        url: String? = nil
    ) -> Bookmark {
        Bookmark(
            id: "1", text: "t", createdAt: 1_700_000_000_000, userId: "u",
            url: url, sourceType: sourceType, authorName: authorName
        )
    }

    /// Mirrors Kotlin `words(n)` — n copies of "word" joined by single spaces.
    private func words(_ n: Int) -> String {
        (1...n).map { _ in "word" }.joined(separator: " ")
    }

    /// Kotlin: `readingTime null for short posts, scales by word count`.
    @Test("readingTime nil for short posts, scales by word count")
    func readingTimeScalesByWordCount() {
        #expect(CurioFormat.readingTime("a short note") == nil)
        #expect(CurioFormat.readingTime(words(39)) == nil)
        // 50/200 -> round 0 -> floored to 1
        #expect(CurioFormat.readingTime(words(50)) == "1 min read")
        // 600/200 -> 3
        #expect(CurioFormat.readingTime(words(600)) == "3 min read")
    }

    /// Kotlin: `cleanSnippet strips urls but keeps a pure-url post intact`.
    @Test("cleanSnippet strips urls but keeps a pure-url post intact")
    func cleanSnippetStripsUrls() {
        let s = CurioFormat.cleanSnippet("read this https://example.com/x/y now")
        #expect(s.contains("read this"))
        #expect(s.contains("now"))
        #expect(!s.contains("http"))
        // Stripping a URL-only post would blank it, so it falls back to the original.
        #expect(CurioFormat.cleanSnippet("https://example.com") == "https://example.com")
    }

    /// Kotlin: `sourceDisplayName maps known sources and falls back to host`.
    @Test("sourceDisplayName maps known sources and falls back to host")
    func sourceDisplayNameMapsKnownSources() {
        #expect(CurioFormat.sourceDisplayName(bm(sourceType: .ARXIV)) == "arXiv")
        #expect(CurioFormat.sourceDisplayName(bm(sourceType: .GITHUB)) == "GitHub")
        #expect(CurioFormat.sourceDisplayName(bm(sourceType: .HUGGING_FACE)) == "Hugging Face")
        #expect(CurioFormat.sourceDisplayName(bm(sourceType: .DOI)) == "DOI")
        #expect(CurioFormat.sourceDisplayName(bm(url: "https://www.example.com/post/1")) == "example.com")
        #expect(CurioFormat.sourceDisplayName(bm()) == "Curio")
    }

    /// Kotlin: `authorInitial only for tweet-like entries`.
    @Test("authorInitial only for tweet-like entries")
    func authorInitialOnlyForTweets() {
        #expect(CurioFormat.authorInitial(bm(sourceType: .ARXIV, authorName: "Albert Gu")) == nil)
        #expect(CurioFormat.authorInitial(bm(authorName: "elon")) == Character("E"))
        #expect(CurioFormat.authorInitial(bm()) == nil) // no author
    }

    /// JVM `String.hashCode` over UTF-16 units, including the `Int.MIN_VALUE` overflow string.
    /// Category colours do not use this hash; the store-test `createdAt` default does.
    @Test("javaStringHashCode matches JVM String.hashCode")
    func javaStringHashCodeMatchesJvm() {
        #expect(CurioFormat.javaStringHashCode("") == 0)
        #expect(CurioFormat.javaStringHashCode("a") == 97)
        #expect(CurioFormat.javaStringHashCode("1") == 49)
        #expect(CurioFormat.javaStringHashCode("polygenelubricants") == Int32.min)
    }

    /// Kotlin: `displayAuthor prefers real author then source`.
    @Test("displayAuthor prefers real author then source")
    func displayAuthorPrefersRealAuthor() {
        #expect(CurioFormat.displayAuthor(bm(authorName: "Ada Lovelace")) == "Ada Lovelace")
        #expect(CurioFormat.displayAuthor(bm(sourceType: .GITHUB)) == "GitHub")
    }

    @Test("safeWebURL allows http and https with non-empty host and blocks non-web schemes")
    func safeWebURLAllowlist() {
        #expect(CurioFormat.safeWebURL("https://example.com/a?b=1")?.absoluteString == "https://example.com/a?b=1")
        #expect(CurioFormat.safeWebURL(" http://example.com ")?.absoluteString == "http://example.com")
        #expect(CurioFormat.safeWebURL("HTTPS://example.com/upper")?.scheme?.lowercased() == "https")
        #expect(CurioFormat.safeWebURL("example.com") == nil)

        let hostile: [String?] = [
            nil,
            "",
            "   ",
            "https://",
            "http://",
            "https:example.com",
            "curio-test-scheme://example/action",
            "tel:5550100",
            "tel:911",
            "file:///etc/passwd",
            "intent://scan/#Intent;scheme=zxing;end",
            "javascript:alert(1)",
            "data:text/html,hi",
            "ftp://x.test",
            "x-apple.systempreferences:",
            "curio-oauth://callback"
        ]
        for candidate in hostile {
            #expect(CurioFormat.safeWebURL(candidate) == nil, "Expected nil for \(String(describing: candidate))")
        }
    }

    @Test("resolveOpenableWebURL normalizes bare hosts and host:port while blocking non-HTTP(S) schemes")
    func resolveOpenableWebURLBehavior() {
        #expect(CurioFormat.resolveOpenableWebURL("https://example.com/a?b=1")?.absoluteString == "https://example.com/a?b=1")
        #expect(CurioFormat.resolveOpenableWebURL("  HTTPS://example.com/path  ")?.scheme?.lowercased() == "https")
        #expect(CurioFormat.resolveOpenableWebURL("example.com")?.absoluteString == "https://example.com")
        #expect(CurioFormat.resolveOpenableWebURL("example.com/a?b=c:d")?.absoluteString == "https://example.com/a?b=c:d")
        #expect(CurioFormat.resolveOpenableWebURL("example.com:8080/path")?.absoluteString == "https://example.com:8080/path")
        #expect(CurioFormat.resolveOpenableWebURL("localhost:3000/docs")?.absoluteString == "https://localhost:3000/docs")

        let hostile: [String?] = [
            nil,
            "",
            "   ",
            "https://",
            "https:example.com",
            "curio-test-scheme://example/action",
            "tel:5550100",
            "tel:911",
            "file:///etc/passwd",
            "intent://scan/#Intent;scheme=zxing;end",
            "javascript:alert(1)",
            "data:text/html,hi",
            "ftp://x.test",
            "x-apple.systempreferences:",
            "not a url"
        ]
        for candidate in hostile {
            #expect(CurioFormat.resolveOpenableWebURL(candidate) == nil, "Expected nil for \(String(describing: candidate))")
        }
    }
}
