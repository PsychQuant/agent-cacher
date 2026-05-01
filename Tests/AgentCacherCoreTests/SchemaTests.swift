import XCTest
import SQLite3
@testable import AgentCacherCore

final class SchemaTests: XCTestCase {

    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-cacher-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func dbPath() -> URL {
        tempDir.appendingPathComponent("cache.db")
    }

    // MARK: - Scenario: First open creates schema

    func testFirstOpenCreatesSchemaWithAllTablesAndIndex() throws {
        let path = dbPath()
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))

        let db = try CacheDatabase(path: path, schema: .current)
        defer { db.close() }

        XCTAssertTrue(FileManager.default.fileExists(atPath: path.path))
        XCTAssertEqual(db.schemaVersion, SchemaDefinition.current.currentVersion)

        let tables = try inspectTables(at: path)
        XCTAssertTrue(tables.contains("fingerprints"))
        XCTAssertTrue(tables.contains("calls"))
        XCTAssertTrue(tables.contains("outputs"))

        let indexes = try inspectIndexes(at: path)
        XCTAssertTrue(
            indexes.contains(where: { $0.tableName == "calls" && $0.sql.contains("fingerprint_id") && $0.sql.uppercased().contains("STARTED_AT") }),
            "expected index on calls(fingerprint_id, started_at DESC); got: \(indexes)"
        )
    }

    // MARK: - Scenario: Existing database is reused without recreation

    func testExistingDatabaseReusedWithoutRecreation() throws {
        let path = dbPath()
        do {
            let db = try CacheDatabase(path: path, schema: .current)
            try runStatement(at: path, sql: "INSERT INTO fingerprints(signature, binary, first_arg, created_at) VALUES('git status', 'git', 'status', 1000)")
            db.close()
        }

        let firstMtime = try fileMtime(path)

        let db2 = try CacheDatabase(path: path, schema: .current)
        defer { db2.close() }

        let count = try queryScalar(at: path, sql: "SELECT COUNT(*) FROM fingerprints")
        XCTAssertEqual(count, 1, "rows must survive reopen — schema must not be recreated")
        XCTAssertEqual(try fileMtime(path), firstMtime, "DB mtime must not change on reopen of same-version schema")
    }

    // MARK: - Scenario: Newer database refused

    func testNewerDatabaseRefused() throws {
        let path = dbPath()
        // Pre-create a DB with PRAGMA user_version = 5 (no schema applied — irrelevant to the version check).
        try runStatement(at: path, sql: "PRAGMA user_version = 5")

        // Code only supports up to version 3.
        let pretendV3 = SchemaDefinition(
            currentVersion: 3,
            initialSchema: SchemaDefinition.current.initialSchema,
            migrations: []
        )

        do {
            _ = try CacheDatabase(path: path, schema: pretendV3)
            XCTFail("expected DatabaseError.newerDatabaseVersion")
        } catch DatabaseError.newerDatabaseVersion(let found, let supported) {
            XCTAssertEqual(found, 5)
            XCTAssertEqual(supported, 3)
        }

        // DB must not have been modified.
        let userVersion = try queryScalar(at: path, sql: "PRAGMA user_version")
        XCTAssertEqual(userVersion, 5)
    }

    // MARK: - Scenario: Older database migrated forward

    func testOlderDatabaseMigratedForward() throws {
        let path = dbPath()

        // Bootstrap a v1 DB with the current initial schema.
        let v1 = SchemaDefinition(
            currentVersion: 1,
            initialSchema: SchemaDefinition.current.initialSchema,
            migrations: []
        )
        let bootstrap = try CacheDatabase(path: path, schema: v1)
        bootstrap.close()
        XCTAssertEqual(try queryScalar(at: path, sql: "PRAGMA user_version"), 1)

        // Now open with a pretend v3 schema that has 1→2 and 2→3 migrations.
        let v3 = SchemaDefinition(
            currentVersion: 3,
            initialSchema: SchemaDefinition.current.initialSchema,
            migrations: [
                SchemaMigration(from: 1, to: 2, sql: "CREATE TABLE _migration_marker_v2 (id INTEGER PRIMARY KEY)"),
                SchemaMigration(from: 2, to: 3, sql: "CREATE TABLE _migration_marker_v3 (id INTEGER PRIMARY KEY)"),
            ]
        )

        let migrated = try CacheDatabase(path: path, schema: v3)
        defer { migrated.close() }

        XCTAssertEqual(migrated.schemaVersion, 3)
        XCTAssertEqual(try queryScalar(at: path, sql: "PRAGMA user_version"), 3)
        let tables = try inspectTables(at: path)
        XCTAssertTrue(tables.contains("_migration_marker_v2"))
        XCTAssertTrue(tables.contains("_migration_marker_v3"))
    }

    // MARK: - Helpers (test-only direct sqlite3 access)

    private func inspectTables(at path: URL) throws -> Set<String> {
        var tables = Set<String>()
        try withRawConnection(at: path) { db in
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master WHERE type='table'", -1, &stmt, nil)
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let cstr = sqlite3_column_text(stmt, 0) {
                    tables.insert(String(cString: cstr))
                }
            }
        }
        return tables
    }

    private struct IndexInfo {
        let name: String
        let tableName: String
        let sql: String
    }

    private func inspectIndexes(at path: URL) throws -> [IndexInfo] {
        var indexes: [IndexInfo] = []
        try withRawConnection(at: path) { db in
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(db, "SELECT name, tbl_name, IFNULL(sql, '') FROM sqlite_master WHERE type='index'", -1, &stmt, nil)
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                let name = String(cString: sqlite3_column_text(stmt, 0))
                let table = String(cString: sqlite3_column_text(stmt, 1))
                let sql = String(cString: sqlite3_column_text(stmt, 2))
                indexes.append(IndexInfo(name: name, tableName: table, sql: sql))
            }
        }
        return indexes
    }

    private func runStatement(at path: URL, sql: String) throws {
        try withRawConnection(at: path) { db in
            var stmt: OpaquePointer?
            let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
            defer { sqlite3_finalize(stmt) }
            if rc != SQLITE_OK {
                XCTFail("prepare failed: rc=\(rc) sql=\(sql)")
                return
            }
            let stepRC = sqlite3_step(stmt)
            if stepRC != SQLITE_DONE && stepRC != SQLITE_ROW {
                XCTFail("step failed: rc=\(stepRC) sql=\(sql)")
            }
        }
    }

    private func queryScalar(at path: URL, sql: String) throws -> Int {
        var value: Int = -1
        try withRawConnection(at: path) { db in
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
            defer { sqlite3_finalize(stmt) }
            if sqlite3_step(stmt) == SQLITE_ROW {
                value = Int(sqlite3_column_int64(stmt, 0))
            }
        }
        return value
    }

    private func withRawConnection(at path: URL, _ body: (OpaquePointer?) throws -> Void) throws {
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(path.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        if rc != SQLITE_OK {
            sqlite3_close(db)
            XCTFail("sqlite3_open_v2 failed at \(path.path): rc=\(rc)")
            return
        }
        defer { sqlite3_close(db) }
        try body(db)
    }

    private func fileMtime(_ url: URL) throws -> Date {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs[.modificationDate] as? Date) ?? .distantPast
    }
}
