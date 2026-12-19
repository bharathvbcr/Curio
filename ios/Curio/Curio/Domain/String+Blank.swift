import Foundation

// MARK: - String blankness helpers (Kotlin parity)

extension String {
    /// Kotlin `String.isBlank()`: `true` when empty or containing only whitespace/newlines.
    var isBlank: Bool {
        trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Returns the original untrimmed string when non-blank, or `nil` when empty or
    /// whitespace-only (Kotlin `takeIf { it.isNotBlank() }`).
    var nonBlank: String? {
        isBlank ? nil : self
    }
}

extension Optional where Wrapped == String {
    /// Returns the unwrapped original untrimmed string when present and non-blank, or `nil`
    /// when `nil`, empty, or whitespace-only (Kotlin `?.takeIf { it.isNotBlank() }`).
    var nonBlank: String? {
        guard let self, !self.isBlank else { return nil }
        return self
    }
}
