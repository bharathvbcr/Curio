import Foundation
import Testing
@testable import Curio

@Suite("String+Blank helpers")
struct StringBlankTests {

    @Test("String.isBlank returns true for empty, whitespace-only, and newline-only strings")
    func stringIsBlankForBlankInputs() {
        #expect("".isBlank)
        #expect("   ".isBlank)
        #expect("\t  \t".isBlank)
        #expect("\n".isBlank)
        #expect("\r\n\n".isBlank)
        #expect(" \t\r\n ".isBlank)
    }

    @Test("String.isBlank returns false for non-blank and padded strings")
    func stringIsBlankForNonBlankInputs() {
        #expect(!"Curio".isBlank)
        #expect(!"  Curio  ".isBlank)
        #expect(!"\nCurio\t".isBlank)
        #expect(!"a".isBlank)
    }

    @Test("String.nonBlank returns nil for blank strings and preserves original untrimmed text")
    func stringNonBlankBehavior() {
        #expect("".nonBlank == nil)
        #expect("   \t  ".nonBlank == nil)
        #expect("\n\r\n".nonBlank == nil)
        #expect("Curio".nonBlank == "Curio")
        #expect("  Curio \n ".nonBlank == "  Curio \n ")
    }

    @Test("Optional<String>.nonBlank handles nil, blank, and padded non-blank values")
    func optionalStringNonBlankBehavior() {
        let nilString: String? = nil
        let empty: String? = ""
        let spaces: String? = "   \t "
        let newlines: String? = "\n\r\n"
        let plain: String? = "Curio"
        let padded: String? = "  Curio \n "

        #expect(nilString.nonBlank == nil)
        #expect(empty.nonBlank == nil)
        #expect(spaces.nonBlank == nil)
        #expect(newlines.nonBlank == nil)
        #expect(plain.nonBlank == "Curio")
        #expect(padded.nonBlank == "  Curio \n ")
    }
}
