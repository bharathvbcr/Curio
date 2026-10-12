import Foundation
import SwiftData
import Testing
@testable import Curio

@Suite("CurioDatabase", .serialized)
struct CurioDatabaseTests {

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("curio-db-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("deleteStore removes the store and its real SQLite sidecars (-wal / -shm)")
    func deleteStoreRemovesSqliteSidecars() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = dir.appendingPathComponent("curio_database")
        let names = ["curio_database", "curio_database-wal", "curio_database-shm"]
        for name in names {
            try Data("x".utf8).write(to: dir.appendingPathComponent(name))
        }
        // An unrelated neighbour must survive.
        let neighbour = dir.appendingPathComponent("other_database-wal")
        try Data("keep".utf8).write(to: neighbour)

        CurioDatabase.deleteStore(at: store)

        for name in names {
            #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path), "\(name) should be gone")
        }
        #expect(FileManager.default.fileExists(atPath: neighbour.path))
    }

    @Test("a current-shape store written with the unversioned Schema opens unchanged through SchemaV13")
    func versionedSchemaOpensAnExistingCurrentShapeStore() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent(CurioDatabase.storeName)

        let unversioned = Schema([
            BookmarkModelSchema.persistentModel,
            SpaceModelSchema.persistentModel,
            SemanticCacheEntrySchema.persistentModel,
            SavedAtEpoch.self,
        ])
        do {
            let container = try ModelContainer(
                for: unversioned,
                migrationPlan: CurioMigrationPlan.self,
                configurations: [ModelConfiguration(url: url)]
            )
            let context = ModelContext(container)
            context.insert(BookmarkModel(id: "kept", text: "survives", createdAt: 42, userId: "u1", tags: "a,b"))
            try context.save()
        }

        let container = try ModelContainer(
            for: CurioDatabase.makeSchema(),
            migrationPlan: CurioMigrationPlan.self,
            configurations: [ModelConfiguration(url: url)]
        )
        let rows = try ModelContext(container).fetch(FetchDescriptor<BookmarkModel>())
        #expect(rows.map(\.id) == ["kept"])
        #expect(rows.first?.text == "survives")
        #expect(rows.first?.tags == "a,b")
        #expect(rows.first?.createdAt == 42)
    }

    @Test("the container schema is the migration plan's current version")
    func containerSchemaIsThePlansLatestVersion() {
        let latest = CurioMigrationPlan.schemas.last
        #expect(latest is SchemaV13.Type)
        #expect(CurioDatabase.makeSchema().version == Schema.Version(13, 0, 0))
        let names = Set(CurioDatabase.makeSchema().entities.map(\.name))
        #expect(names == ["BookmarkModel", "SpaceModel", "SemanticCacheEntry", "SavedAtEpoch"])
    }

    @Test("deleteStore refuses a path outside the temp directory while under test")
    func deleteStoreRefusesNonTemporaryPaths() throws {
        // The test host's own (simulator-sandboxed) Documents directory: not under the temp directory.
        let docs = try FileManager.default.url(
            for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
        let outside = docs.appendingPathComponent("curio-guard-\(UUID().uuidString)")
        try Data("x".utf8).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        CurioDatabase.deleteStore(at: outside)
        #expect(FileManager.default.fileExists(atPath: outside.path))
    }
}
