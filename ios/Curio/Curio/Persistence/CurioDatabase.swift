import Foundation
import SwiftData
import os

/// Owns the single `ModelContainer` for the app. Direct port of `AppDatabase`'s singleton wiring
/// (`data/local/AppDatabase.kt` `getDatabase`).
///
/// Mirrors the Android setup point-for-point:
/// - Store file named **`curio_database`** (same as the Room db name), placed in **Application
///   Support** (the iOS analogue of the app's internal database dir).
/// - The `Schema` carries the `@Model`s (`BookmarkModel`, `SpaceModel`, `SemanticCacheEntry`,
///   `SavedAtEpoch`) — see `makeSchema()`.
/// - The `CurioMigrationPlan` (v6→v11 lightweight stages) is applied — the analogue of Room's
///   `.addMigrations(MIGRATION_6_7 … MIGRATION_10_11)`.
/// - **DEBUG destructive fallback** (Room `fallbackToDestructiveMigration()` gated on
///   `BuildConfig.DEBUG`): on an incompatible store the store file is deleted and rebuilt, matching
///   the Android debug-only "wipe and continue" behaviour for fast iteration.
/// - **RELEASE propagation**: a real failure is fatal (`fatalError`) rather than silently wiping a
///   user's library — exactly the Android comment's intent ("a release build must crash … rather than
///   silently delete a user's bookmarks").
///
/// The container is a process-wide singleton (`shared`), mirroring Room's `@Volatile INSTANCE`
/// double-checked-locking. `CurioDatabase.shared` is one of the two sanctioned globals (CONVENTIONS
/// §2).
final class CurioDatabase: Sendable {
    /// Process-wide singleton (Room `INSTANCE` analogue). Safe to share: the only stored property is
    /// the immutable, `Sendable` `ModelContainer`.
    static let shared = CurioDatabase()

    /// The Room database file name, preserved verbatim.
    static let storeName = "curio_database"

    let container: ModelContainer

    private static let logger = Logger(subsystem: "com.example.curio", category: "Persistence")

    /// The container's schema: the same unversioned model list every shipped store was opened with.
    /// Deliberately NOT `Schema(versionedSchema: SchemaV13.self)` — that changes the version identity
    /// stamped on the store, and whether older (pre-savedAt) stores still open through the plan after
    /// that change is unproven; a failure there is a launch crash in Release.
    static func makeSchema() -> Schema {
        Schema([
            BookmarkModelSchema.persistentModel,
            SpaceModelSchema.persistentModel,
            SemanticCacheEntrySchema.persistentModel,
            SavedAtEpoch.self,
        ])
    }

    private init() {
        let schema = Self.makeSchema()
        if Self.isRunningUnderTesting {
            let url = Self.testingStoreURL()
            let configuration = ModelConfiguration(url: url)
            do {
                self.container = try ModelContainer(
                    for: schema,
                    migrationPlan: CurioMigrationPlan.self,
                    configurations: [configuration]
                )
            } catch {
                Self.deleteStore(at: url)
                do {
                    self.container = try ModelContainer(
                        for: schema,
                        migrationPlan: CurioMigrationPlan.self,
                        configurations: [configuration]
                    )
                } catch {
                    fatalError("Failed to open the temporary test store: \(error)")
                }
            }
            return
        }
        let storeURL = Self.storeURL()
        let configuration = ModelConfiguration(url: storeURL)

        do {
            self.container = try ModelContainer(
                for: schema,
                migrationPlan: CurioMigrationPlan.self,
                configurations: [configuration]
            )
        } catch {
            #if DEBUG
            // Debug-only destructive fallback: Room's `fallbackToDestructiveMigration()`. On an
            // incompatible / corrupt store, delete the store files and rebuild a fresh container.
            Self.logger.error(
                "Incompatible store — destructive rebuild (DEBUG only): \(String(describing: error))"
            )
            Self.deleteStore(at: storeURL)
            do {
                self.container = try ModelContainer(
                    for: schema,
                    migrationPlan: CurioMigrationPlan.self,
                    configurations: [configuration]
                )
            } catch {
                // If even a clean store cannot be created, there is nothing recoverable to do.
                fatalError("Failed to rebuild ModelContainer after destructive fallback: \(error)")
            }
            #else
            // Release: never silently wipe a user's library — propagate as a hard failure so a real
            // migration must be written (mirrors the Android release-build crash intent).
            fatalError("Failed to create ModelContainer (no destructive fallback in release): \(error)")
            #endif
        }
    }

    /// True when this process is an XCTest host. The library must not open Application Support.
    static var isRunningUnderTesting: Bool {
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil || env["XCTestBundlePath"] != nil { return true }
        return ProcessInfo.processInfo.arguments.contains { argument in
            argument.contains("XCTest") || argument.contains("xctest")
        }
    }

    /// A throwaway file under the temp directory, one folder per test process.
    private static func testingStoreURL() -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("curio-test-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent(storeName)
    }

    /// Resolves the on-disk store URL: `<Application Support>/curio_database`. Creates the Application
    /// Support directory if it does not yet exist (it is not guaranteed to exist on first launch).
    private static func storeURL() -> URL {
        let fm = FileManager.default
        let base: URL
        do {
            base = try fm.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
        } catch {
            // Application Support is effectively always available; fall back to the documents dir
            // rather than crashing the whole app over a directory lookup.
            base = (try? fm.url(
                for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true
            )) ?? fm.temporaryDirectory
        }
        return base.appendingPathComponent(storeName)
    }

    /// Deletes the SwiftData store and its sidecar files (`-wal`, `-shm`) for the destructive
    /// DEBUG fallback. Best-effort — missing files are ignored.
    static func deleteStore(at url: URL) {
        let target = url.standardizedFileURL.path
        let temp = FileManager.default.temporaryDirectory.standardizedFileURL.path
        if isRunningUnderTesting && !target.hasPrefix(temp) {
            logger.error("Refusing to delete a non-temporary store during tests: \(target, privacy: .public)")
            return
        }
        let fm = FileManager.default
        // SQLite names its sidecars by appending to the full file name (`<store>-wal`, `<store>-shm`),
        // not by swapping an extension.
        for suffix in ["", "-wal", "-shm"] {
            try? fm.removeItem(at: URL(fileURLWithPath: url.path + suffix))
        }
        // SwiftData may also create a same-named directory for external storage / journals; remove it
        // too if present so the rebuild starts from a truly clean slate.
        let alt = url.deletingLastPathComponent().appendingPathComponent(storeName)
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: alt.path, isDirectory: &isDir), isDir.boolValue {
            try? fm.removeItem(at: alt)
        }
    }
}
