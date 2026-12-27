import Foundation
import Testing
@testable import Curio

/// Citation-export tests.
///
/// Port of `app/src/test/java/com/example/BibtexExporterTest.kt` (JUnit + Robolectric — Robolectric
/// only supplied `org.json` there; on iOS the exporter is pure Foundation). Implementation under
/// test: `Curio/Intelligence/BibtexExporter.swift`, which claims **byte-faithful** output parity
/// with the Kotlin `data/export/BibtexExporter.kt` (CONVENTIONS §10 export byte-fidelity), so every
/// expected substring below — including the exact column-alignment padding — is carried over from
/// the Android test verbatim. A divergence caught here is signal, not a reason to weaken the test.
@Suite("BibtexExporter (mirrors BibtexExporterTest.kt)")
struct BibtexExporterTests {

    /// Mirrors the Kotlin `arxiv()` fixture.
    private func arxiv() -> Bookmark {
        Bookmark(
            id: "t1", text: "great paper", createdAt: 1_700_000_000_000, userId: "u1",
            sourceType: .ARXIV, sourceId: "2312.00752",
            sourceTitle: "Mamba: Linear-Time Sequence Modeling",
            sourceAuthors: "Albert Gu, Tri Dao",
            sourceAbstract: "We introduce a selective state space model.",
            sourceExtra: #"{"published":"2023-12-01","categories":["cs.LG","cs.AI"]}"#
        )
    }

    /// Mirrors the Kotlin `doi()` fixture.
    private func doi() -> Bookmark {
        Bookmark(
            id: "t2", text: "doi paper", createdAt: 1_700_000_000_000, userId: "u1",
            sourceType: .DOI, sourceId: "10.1038/s41586-021-03819-2",
            sourceTitle: "Highly accurate protein structure prediction with AlphaFold",
            sourceAuthors: "John Jumper, Demis Hassabis",
            sourceAbstract: "AlphaFold predicts structures.",
            sourceExtra: #"{"doi":"10.1038/s41586-021-03819-2","published":"2021-07-15","container":"Nature"}"#
        )
    }

    /// Kotlin: `arxiv bibtex includes enriched fields`.
    @Test("arxiv bibtex includes enriched fields")
    func arxivBibtexIncludesEnrichedFields() throws {
        let b = try #require(BibtexExporter.toBibtex(arxiv()))
        #expect(b.contains("@article{"))
        #expect(b.contains("eprint        = {2312.00752}"))
        #expect(b.contains("archivePrefix = {arXiv}"))
        #expect(b.contains("primaryClass  = {cs.LG}"))
        #expect(b.contains("month         = {dec}"))
        #expect(b.contains("author        = {Albert Gu and Tri Dao}"))
        #expect(b.contains("abstract      = {"))
        #expect(b.contains("year          = {2023}"))
    }

    /// Kotlin: `doi bibtex uses journal and doi`.
    @Test("doi bibtex uses journal and doi")
    func doiBibtexUsesJournalAndDoi() throws {
        let b = try #require(BibtexExporter.toBibtex(doi()))
        #expect(b.contains("journal = {Nature}"))
        #expect(b.contains("doi     = {10.1038/s41586-021-03819-2}"))
        #expect(b.contains("https://doi.org/10.1038/s41586-021-03819-2"))
        #expect(b.contains("year    = {2021}"))
    }

    /// Kotlin: `ris export marks papers as journal articles`.
    @Test("ris export marks papers as journal articles")
    func risExportMarksPapersAsJournalArticles() throws {
        let ris = try #require(BibtexExporter.toRis(arxiv()))
        #expect(ris.hasPrefix("TY  - JOUR"))
        #expect(ris.contains("AU  - Albert Gu"))
        #expect(ris.contains("AU  - Tri Dao"))
        #expect(ris.contains("UR  - https://arxiv.org/abs/2312.00752"))
        // Kotlin `ris.trimEnd().endsWith("ER  -")` (leading trim is a no-op — the RIS starts "TY").
        #expect(ris.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("ER  -"))
    }

    /// Kotlin: `csl json carries split author names and doi`.
    @Test("csl json carries split author names and doi")
    func cslJsonCarriesSplitAuthorNamesAndDoi() throws {
        let csl = try #require(BibtexExporter.toCslJson(doi()))
        #expect(csl.contains(#""family": "Jumper""#))
        #expect(csl.contains(#""given": "John""#))
        #expect(csl.contains(#""DOI": "10.1038/s41586-021-03819-2""#))
        #expect(csl.contains(#""type": "article-journal""#))
    }

    /// Kotlin: `markdown export is a single linked bullet`.
    @Test("markdown export is a single linked bullet")
    func markdownExportIsASingleLinkedBullet() throws {
        let md = try #require(BibtexExporter.toMarkdown(arxiv()))
        #expect(md.hasPrefix("- "))
        #expect(md.contains("(2023)"))
        #expect(md.contains("[Mamba: Linear-Time Sequence Modeling](https://arxiv.org/abs/2312.00752)"))
    }

    /// Kotlin: `tweets and unresolved bookmarks have no citation`.
    @Test("tweets and unresolved bookmarks have no citation")
    func tweetsAndUnresolvedBookmarksHaveNoCitation() {
        let tweet = Bookmark(id: "x", text: "just a tweet", createdAt: 1_700_000_000_000, userId: "u1")
        #expect(BibtexExporter.toBibtex(tweet) == nil)
        #expect(BibtexExporter.toRis(tweet) == nil)
        #expect(BibtexExporter.toMarkdown(tweet) == nil)
    }

    /// Kotlin: `list export concatenates and skips non-sources`.
    @Test("list export concatenates and skips non-sources")
    func listExportConcatenatesAndSkipsNonSources() {
        let tweet = Bookmark(id: "x", text: "tweet", createdAt: 1_700_000_000_000, userId: "u1")
        let list = BibtexExporter.toBibtexList([arxiv(), tweet, doi()])
        // Kotlin: Regex("@article\\{").findAll(list).count() == 2.
        let occurrences = list.components(separatedBy: "@article{").count - 1
        #expect(occurrences == 2)
    }

    @Test("latex special characters including backslash and braces are escaped without double-escaping")
    func latexSpecialCharactersAreEscaped() throws {
        let bm = Bookmark(
            id: "h1", text: "body", createdAt: 1_700_000_000_000, userId: "u1",
            sourceType: .ARXIV, sourceId: "2312.00752",
            sourceTitle: #"Scaling Laws \& Robustness: 100% {curly} #tags _under_ $p$"#,
            sourceAuthors: "Ada Lovelace",
            sourceExtra: #"{"published":"2023-12-01","categories":["cs.LG"]}"#
        )
        let b = try #require(BibtexExporter.toBibtex(bm))
        #expect(b.contains(#"Scaling Laws \textbackslash{}\&"#))
        #expect(b.contains(#"100\%"#))
        #expect(!b.contains("{curly}"))
        #expect(b.contains(#"\{curly\}"#))
        #expect(b.contains(##"\#tags"##))
        #expect(b.contains(#"\_under\_"#))
        #expect(b.contains(#"\$p\$"#))
    }

    @Test("doi and arxiv bibtex escape authors id primaryClass doi url and newlines")
    func bibtexEscapesAllUntrustedFields() throws {
        let doiBm = Bookmark(
            id: "d1", text: "body", createdAt: 1_700_000_000_000, userId: "u1",
            sourceType: .DOI,
            sourceId: "10.1000/test}, custom = {DOI_MARKER",
            sourceTitle: "Normal\r\nTitle",
            sourceAuthors: #"Alice}\marker{INJECTED_AUTHOR, Bob_Smith"#,
            sourceAbstract: "Line 1\nLine 2",
            sourceExtra: #"{"published":"2024-01-15"}"#
        )
        let doiBib = try #require(BibtexExporter.toBibtex(doiBm))
        #expect(!doiBib.contains(#"author  = {Alice}\marker{INJECTED_AUTHOR}"#))
        #expect(!doiBib.contains("doi     = {10.1000/test}, custom = {DOI_MARKER}"))
        #expect(doiBib.contains("title   = {Normal Title},"))
        #expect(doiBib.contains(#"author  = {Alice\}\textbackslash{}marker\{INJECTED\_AUTHOR and Bob\_Smith},"#))
        #expect(doiBib.contains(#"doi     = {10.1000/test\}, custom = \{DOI\_MARKER},"#))
        #expect(doiBib.contains("abstract= {Line 1 Line 2},"))
        #expect(doiBib.contains(#"url     = {https://doi.org/10.1000/test\}, custom = \{DOI\_MARKER}"#))

        let arxivBm = Bookmark(
            id: "a1", text: "body", createdAt: 1_700_000_000_000, userId: "u1",
            sourceType: .ARXIV,
            sourceId: #"2401.00001}\cmd{ID"#,
            sourceTitle: "Paper\nTitle",
            sourceAuthors: #"Ada\Lovelace, Grace {Hopper}"#,
            sourceAbstract: "First\r\nSecond",
            sourceExtra: #"{"published":"2024-01-15","categories":["cs.LG}\\cat{X"],"doi":"10.1000/a}\\d{B"}"#
        )
        let arxivBib = try #require(BibtexExporter.toBibtex(arxivBm))
        #expect(arxivBib.contains(#"author        = {Ada\textbackslash{}Lovelace and Grace \{Hopper\}},"#))
        #expect(arxivBib.contains(#"journal       = {arXiv preprint arXiv:2401.00001\}\textbackslash{}cmd\{ID},"#))
        #expect(arxivBib.contains(#"eprint        = {2401.00001\}\textbackslash{}cmd\{ID},"#))
        #expect(arxivBib.contains(#"primaryClass  = {cs.LG\}\textbackslash{}cat\{X},"#))
        #expect(arxivBib.contains(#"doi           = {10.1000/a\}\textbackslash{}d\{B},"#))
        #expect(arxivBib.contains(#"url           = {https://arxiv.org/abs/2401.00001\}\textbackslash{}cmd\{ID}"#))
    }

    @Test("github and huggingface bibtex preserve outer double braces and escape url")
    func githubAndHfBibtexEscapeFields() throws {
        let gh = Bookmark(
            id: "g1", text: "body", createdAt: 1_700_000_000_000, userId: "u1",
            sourceType: .GITHUB,
            sourceId: "org/repo}, note = {INJECTED",
            sourceTitle: #"Repo {Core}\v1"#,
            sourceAuthors: "Dev One, Dev {Two}",
            sourceExtra: #"{"published":"2024-05-01"}"#
        )
        let ghBib = try #require(BibtexExporter.toBibtex(gh))
        #expect(ghBib.contains(#"title  = {{Repo \{Core\}\textbackslash{}v1}},"#))
        #expect(ghBib.contains(#"author = {Dev One and Dev \{Two\}},"#))
        #expect(ghBib.contains(#"url    = {https://github.com/org/repo\}, note = \{INJECTED},"#))

        let hf = Bookmark(
            id: "h1", text: "body", createdAt: 1_700_000_000_000, userId: "u1",
            sourceType: .HUGGING_FACE,
            sourceId: #"org/model}\cmd{X"#,
            sourceTitle: #"Repo {Core}\v1"#,
            sourceAuthors: "Dev One, Dev {Two}",
            sourceExtra: #"{"published":"2024-05-01"}"#
        )
        let hfBib = try #require(BibtexExporter.toBibtex(hf))
        #expect(hfBib.contains(#"title  = {{Repo \{Core\}\textbackslash{}v1}},"#))
        #expect(hfBib.contains(#"url    = {https://huggingface.co/org/model\}\textbackslash{}cmd\{X},"#))
    }

    @Test("ris export sanitizes newlines and control chars to prevent tag injection")
    func risExportSanitizesNewlinesAndControlChars() throws {
        let bm = Bookmark(
            id: "r1", text: "body", createdAt: 1_700_000_000_000, userId: "u1",
            sourceType: .DOI,
            sourceId: "10.1000/ris-test\nUR  - https://evil.invalid",
            sourceTitle: "Paper Title\nUR  - https://example.invalid/marker",
            sourceAuthors: "Alice\r\nTY  - COMP, Bob\u{0007}Smith",
            sourceAbstract: "Abstract line 1\r\nER  - \r\nTY  - JOUR\r\nTI  - Forged Record",
            sourceExtra: "{\"published\":\"2024-01-15\",\"doi\":\"10.1000/x\\r\\nTI  - Forged\"}"
        )
        let ris = try #require(BibtexExporter.toRis(bm))
        let lines = ris.components(separatedBy: "\n")
        #expect(!lines.contains("UR  - https://example.invalid/marker"))
        #expect(!lines.contains("TI  - Forged Record"))
        #expect(!lines.contains("TI  - Forged"))
        #expect(!lines.contains("TY  - COMP"))
        #expect(lines.filter { $0.hasPrefix("TY  - ") }.count == 1)
        #expect(lines.filter { $0.hasPrefix("TI  - ") }.count == 1)
        #expect(lines.filter { $0.hasPrefix("UR  - ") }.count == 1)
        #expect(lines.filter { $0.trimmingCharacters(in: .whitespaces) == "ER  -" }.count == 1)
        #expect(lines.contains("AU  - Alice TY  - COMP"))
        #expect(lines.contains("AU  - BobSmith"))
    }
}
