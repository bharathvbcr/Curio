import Foundation

/// Which backend computes embeddings. Mirrors `EmbeddingBackend` / `EmbeddingPreference` from
/// `data/embedding/EmbeddingPreference.kt`.
enum EmbeddingBackend: String, CaseIterable, Sendable {
    /// On-device EmbeddingGemma when downloaded, else the cloud fallback.
    case auto = "AUTO"
    /// Force on-device EmbeddingGemma; never falls back to the cloud.
    case onDevice = "ON_DEVICE"

    var settingsLabel: String {
        switch self {
        case .auto: return "Auto"
        case .onDevice: return "On-device"
        }
    }

    var settingsDescription: String {
        switch self {
        case .auto:
            return "Uses on-device EmbeddingGemma when downloaded, with automatic fallback."
        case .onDevice:
            return "Private, on-device only. Requires the EmbeddingGemma model (download below)."
        }
    }
}

/// Persists the chosen `EmbeddingBackend`. Uses the same UserDefaults key as Android
/// (`embedding_backend` in `curio_embedding_prefs`).
enum EmbeddingPreference {
    private static let backendKey = "embedding_backend"

    static func get() -> EmbeddingBackend {
        guard let raw = UserDefaults.standard.string(forKey: backendKey),
              raw != "XAI",
              let backend = EmbeddingBackend(rawValue: raw) else {
            return .auto
        }
        return backend
    }

    static func set(_ backend: EmbeddingBackend) {
        UserDefaults.standard.set(backend.rawValue, forKey: backendKey)
    }
}
