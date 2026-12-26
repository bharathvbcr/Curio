import Foundation
import SwiftData

/// SwiftData migration plan for `curio_database`.
///
/// Android's Room schema evolved through additive migrations up to v11 (`BookmarkModel` /
/// `SpaceModel` already carry all of those columns and `#Index` declarations). On Apple platforms,
/// `SchemaV11` is the baseline schema (`BookmarkModel` + `SpaceModel`), `SchemaV12` adds the
/// on-device semantic response cache (`SemanticCacheEntry`), and `SchemaV13` adds
/// `BookmarkModel.savedAt`; each step is a `.lightweight` stage.
///
/// Indices are declared on the models (`#Index`), not via raw CREATE INDEX — SwiftData recreates them
/// from the model definition (CONVENTIONS §6). The empty-string sentinels and nil defaults are
/// preserved by the model definitions themselves (`description=""`, `isPinned=false`, `sortIndex=0`,
/// `rulesJson=""`, `spaceId=nil`, `notes=nil`).
///
/// Store file `curio_database` lives in Application Support; DEBUG destructive-rebuild / RELEASE
/// propagate is handled by `CurioDatabase` (CONVENTIONS §6).
enum CurioMigrationPlan: SchemaMigrationPlan {
    // Only genuinely-distinct schema shapes may appear here: SwiftData throws
    // "Duplicate version checksums across stages detected" if two versioned schemas hash
    // identically. Earlier Room-era column/index additions are already baked into `BookmarkModel` /
    // `SpaceModel`, so the only shape changes on Apple platforms are the semantic cache (V12) and
    // `savedAt` (V13).
    static var schemas: [any VersionedSchema.Type] {
        [
            SchemaV11.self,
            SchemaV12.self,
            SchemaV13.self
        ]
    }

    static var stages: [MigrationStage] {
        [
            // v11 → v12: + semantic_cache table (new on-device response cache model).
            .lightweight(fromVersion: SchemaV11.self, toVersion: SchemaV12.self),
            // v12 → v13: bookmarks.savedAt (default 0) + index [userId, savedAt].
            // SavedAtEpoch exists only so this stage's checksum differs from V12: both
            // versions otherwise list the same model types, which SwiftData rejects.
            .lightweight(fromVersion: SchemaV12.self, toVersion: SchemaV13.self)
        ]
    }
}

// MARK: - Versioned schemas
//
// The V11 → V12 delta only adds a new model (`SemanticCacheEntry`) and V12 → V13 only adds a
// defaulted column plus a marker model, so the lightweight stages need no custom
// willMigrate/didMigrate closures.

/// Room v11 baseline: `BookmarkModel` and `SpaceModel` (including all additive columns and indices).
enum SchemaV11: VersionedSchema {
    static var versionIdentifier: Schema.Version { Schema.Version(11, 0, 0) }
    static var models: [any PersistentModel.Type] { [BookmarkModel.self, SpaceModel.self] }
}

/// Room v12: adds the on-device semantic response cache (`SemanticCacheEntry`).
enum SchemaV12: VersionedSchema {
    static var versionIdentifier: Schema.Version { Schema.Version(12, 0, 0) }
    static var models: [any PersistentModel.Type] {
        [BookmarkModel.self, SpaceModel.self, SemanticCacheEntry.self]
    }
}

/// v13: `bookmarks.savedAt` plus the `[userId, savedAt]` index. `SavedAtEpoch` is a checksum
/// marker so this schema is not identical to V12.
enum SchemaV13: VersionedSchema {
    static var versionIdentifier: Schema.Version { Schema.Version(13, 0, 0) }
    static var models: [any PersistentModel.Type] {
        [BookmarkModel.self, SpaceModel.self, SemanticCacheEntry.self, SavedAtEpoch.self]
    }
}

/// Empty marker model. Its only job is to give SchemaV13 a checksum distinct from SchemaV12.
@Model
final class SavedAtEpoch {
    @Attribute(.unique) var id: String
    init(id: String = "saved-at") { self.id = id }
}
