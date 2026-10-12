import Foundation
import Testing
@testable import Curio

/// The JSON backup export must be valid JSON for ANY library content. Before the fix it escaped
/// only `"` in text/ocr/summary and folded `\n`, so a backslash or any other control character
/// produced an unparseable file, and quotes in category / tags / id were not escaped at all.
///
/// The golden vectors below are shared verbatim with the Android twin
/// (`app/src/test/java/com/example/BackupJsonExportTest.kt`); both platforms must emit these exact
/// bytes. Format contract: RFC 8259 escaping; `\n` in text/ocr/summary is still folded to a space
/// (the long-standing backup format), so inputs that were already valid export byte-identically.
@Suite("BackupJsonExport (shared golden vectors)")
struct BackupJsonExportTests {

    // MARK: - Golden vectors (mirrored in BackupJsonExportTest.kt)

    private static let plain = Bookmark(
        id: "a1", text: #"plain "quoted" text"#, createdAt: 1_700_000_000_000, userId: "u",
        summary: "sum", tags: ["x", "y"], category: "AI"
    )

    private static let plainExpected = #"""
    [
      {
        "id": "a1",
        "text": "plain \"quoted\" text",
        "createdAt": 1700000000000,
        "ocrText": "",
        "summary": "sum",
        "category": "AI",
        "tags": ["x","y"]
      }
    ]
    """#

    private static let hostile = Bookmark(
        id: "b\\\"1",
        text: "C:\\dir\\n \"q\" tab\there cr\r end \u{01} \u{1f} 😀",
        createdAt: 1_700_000_000_001, userId: "u",
        tags: ["a\"b", "c\\d", "new\nline"],
        category: "R&D \"x\"\\",
        ocrText: "line1\nline2\u{0}"
    )

    private static let hostileExpected = #"""
    [
      {
        "id": "b\\\"1",
        "text": "C:\\dir\\n \"q\" tab\there cr\r end \u0001 \u001f 😀",
        "createdAt": 1700000000001,
        "ocrText": "line1 line2\u0000",
        "summary": "",
        "category": "R&D \"x\"\\",
        "tags": ["a\"b","c\\d","new\nline"]
      }
    ]
    """#

    @Test("already-valid input exports byte-identically to the old format")
    func plainInputIsByteIdentical() {
        #expect(CurioFormat.exportBackupJson([Self.plain]) == Self.plainExpected)
    }

    @Test("backslashes, control characters and quotes everywhere are escaped per RFC 8259")
    func hostileInputGolden() {
        #expect(CurioFormat.exportBackupJson([Self.hostile]) == Self.hostileExpected)
    }

    @Test("several entries keep the comma/newline layout")
    func layoutOfMultipleEntries() {
        let out = CurioFormat.exportBackupJson([Self.plain, Self.hostile])
        let a = Self.plainExpected.dropFirst(2).dropLast(2)   // strip "[\n" and "\n]"
        let b = Self.hostileExpected.dropFirst(2).dropLast(2)
        #expect(out == "[\n" + a + ",\n" + b + "\n]")
        #expect(CurioFormat.exportBackupJson([]) == "[\n]")
    }

    // MARK: - Round trip through a real JSON parser

    private func parse(_ json: String) throws -> [[String: Any]] {
        let data = Data(json.utf8)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
    }

    @Test("the hostile export parses and every string round-trips")
    func hostileRoundTrip() throws {
        let rows = try parse(CurioFormat.exportBackupJson([Self.hostile]))
        let row = try #require(rows.first)
        #expect(row["id"] as? String == Self.hostile.id)
        #expect(row["text"] as? String == Self.hostile.text)
        #expect(row["category"] as? String == Self.hostile.category)
        #expect(row["tags"] as? [String] == Self.hostile.tags)
        // `\n` in text/ocr/summary is folded to a space by the backup format.
        #expect(row["ocrText"] as? String == "line1 line2\u{0}")
        #expect(row["summary"] as? String == "")
        #expect(row["createdAt"] as? Int64 == 1_700_000_000_001)
    }

    @Test("every control character U+0000-U+001F, quote, backslash, slash and emoji round-trips in every string field")
    func controlCharacterSweep() throws {
        var specials: [String] = (0...0x1F).compactMap { Unicode.Scalar($0).map(String.init) }
        specials += ["\"", "\\", "/", "\u{7f}", "\u{2028}", "\u{2029}", "😀", "é", "\\u0041", "\"}],[", "\r\n"]
        for special in specials {
            let value = "a\(special)b"
            let b = Bookmark(
                id: value, text: value, createdAt: 1, userId: "u", summary: value,
                tags: [value, value], category: value, ocrText: value
            )
            let rows = try parse(CurioFormat.exportBackupJson([b]))
            let row = try #require(rows.first, "unparseable export for \(special.unicodeScalars.map(\.value))")
            // LF is folded to a space in text/ocr/summary (format contract); everything else is exact.
            let folded = value.replacingOccurrences(of: "\n", with: " ")
            #expect(row["id"] as? String == value)
            #expect(row["text"] as? String == folded)
            #expect(row["ocrText"] as? String == folded)
            #expect(row["summary"] as? String == folded)
            #expect(row["category"] as? String == value)
            #expect(row["tags"] as? [String] == [value, value])
        }
    }

    @Test("a nil category and no tags still produce valid JSON")
    func emptyOptionalFields() throws {
        let b = Bookmark(id: "x", text: "t", createdAt: 5, userId: "u")
        let rows = try parse(CurioFormat.exportBackupJson([b]))
        #expect(rows.first?["category"] as? String == "")
        #expect((rows.first?["tags"] as? [String])?.isEmpty == true)
    }
}
