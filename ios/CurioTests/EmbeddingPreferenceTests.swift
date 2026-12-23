import XCTest
@testable import Curio

final class EmbeddingPreferenceTests: XCTestCase {

    private let backendKey = "embedding_backend"

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: backendKey)
        super.tearDown()
    }

    func testDefaultIsAuto() {
        UserDefaults.standard.removeObject(forKey: backendKey)
        XCTAssertEqual(EmbeddingPreference.get(), .auto)
    }

    func testRoundTripPersistence() {
        EmbeddingPreference.set(.onDevice)
        XCTAssertEqual(EmbeddingPreference.get(), .onDevice)
        EmbeddingPreference.set(.auto)
        XCTAssertEqual(EmbeddingPreference.get(), .auto)
    }

    func testLegacyStoredXaiFallsBackToAuto() {
        UserDefaults.standard.set("XAI", forKey: backendKey)
        XCTAssertEqual(EmbeddingPreference.get(), .auto)
    }

    func testInvalidStoredValueFallsBackToAuto() {
        UserDefaults.standard.set("NOT_A_BACKEND", forKey: backendKey)
        XCTAssertEqual(EmbeddingPreference.get(), .auto)
    }

    func testGlassTierPreferenceRoundTrip() {
        defer { UserDefaults.standard.removeObject(forKey: GlassTierPreference.key) }

        UserDefaults.standard.removeObject(forKey: GlassTierPreference.key)
        XCTAssertNil(GlassTierPreference.get())

        GlassTierPreference.set(.blur)
        XCTAssertEqual(GlassTierPreference.get(), .blur)

        GlassTierPreference.set(.solid)
        XCTAssertEqual(GlassTierPreference.get(), .solid)

        GlassTierPreference.set(nil)
        XCTAssertNil(GlassTierPreference.get())

        UserDefaults.standard.set("UNKNOWN", forKey: GlassTierPreference.key)
        XCTAssertNil(GlassTierPreference.get())
    }
}
