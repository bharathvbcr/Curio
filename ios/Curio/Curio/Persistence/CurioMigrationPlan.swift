import Foundation
import SwiftData

/// SwiftData migration plan for `curio_database`.
///
/// Android's Room schema evolved through additive migrations up to v11 (`BookmarkModel` /
/// `SpaceModel` already carry all of those columns and `#Index` declarations). On Apple platforms,
/// `SchemaV11` is the baseline schema (`BookmarkModel` + `SpaceModel`), and `SchemaV12` adds the
/// on-device semantic response cache (`SemanticCacheEntry`) via a `.lightweight` stage.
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
    // `SpaceModel`, so the only real shape change on Apple platforms is adding the semantic cache.
    // We therefore stage just V11 → V12.
    static var schemas: [any VersionedSchema.Type] {
        [
            SchemaV11.self,
            SchemaV12.self
        ]
    }

    static var stages: [MigrationStage] {
        [
            // v11 → v12: + semantic_cache table (new on-device response cache model).
            .lightweight(fromVersion: SchemaV11.self, toVersion: SchemaV12.self)
        ]
    }
}

// MARK: - Versioned schemas
//
// Each schema's `versionIdentifier` mirrors the corresponding Room database version. Because the
// V11 → V12 delta only adds a new model (`SemanticCacheEntry`), the lightweight stage needs no
// custom willMigrate/didMigrate closures.

/// Room v11 baseline: `BookmarkModel` and `SpaceModel` (including all additive columns and indices).
enum SchemaV11: VersionedSchema {
    static var versionIdentifier: Schema.Version { Schema.Version(11, 0, 0) }
    static var models: [any PersistentModel.Type] { [BookmarkModel.self, SpaceModel.self] }
}

/// Room v12 (current): adds the on-device semantic response cache (`SemanticCacheEntry`).
enum SchemaV12: VersionedSchema {
    static var versionIdentifier: Schema.Version { Schema.Version(12, 0, 0) }
    static var models: [any PersistentModel.Type] {
        [BookmarkModel.self, SpaceModel.self, SemanticCacheEntry.self]
    }
}
