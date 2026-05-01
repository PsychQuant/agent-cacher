import Foundation
import SQLite3

public enum DatabaseError: Error, Equatable {
    case openFailed(path: String, code: Int32, message: String)
    case newerDatabaseVersion(found: Int, supported: Int)
    case migrationFailed(from: Int, to: Int, code: Int32, message: String)
    case migrationPathMissing(from: Int, to: Int)
    case statementFailed(sql: String, code: Int32, message: String)
}

/// Owns a single SQLite connection, applies the schema or required migrations
/// at open, and exposes the raw connection for higher layers (CacheStore /
/// CacheQuery) that do their own statement preparation.
public final class CacheDatabase {

    /// The opened SQLite handle. Higher layers use this to prepare statements.
    /// Closed via `close()` or on deinit.
    public private(set) var handle: OpaquePointer?

    /// The schema version of this database after open / migration.
    public let schemaVersion: Int

    /// Convenience: open with the shipped schema.
    public convenience init(path: URL) throws {
        try self.init(path: path, schema: .current)
    }

    public init(path: URL, schema: SchemaDefinition) throws {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let openRC = sqlite3_open_v2(path.path, &db, flags, nil)
        guard openRC == SQLITE_OK, let opened = db else {
            let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            sqlite3_close(db)
            throw DatabaseError.openFailed(path: path.path, code: openRC, message: msg)
        }
        self.handle = opened

        // Wait up to 5s when another connection holds the write lock — the
        // canonical "I have a multi-writer setup" knob.
        sqlite3_busy_timeout(opened, 5_000)

        do {
            // Enable WAL early so the schema/migration steps below also run
            // under WAL semantics. Idempotent: rerunning on a WAL DB is a no-op.
            try Self.runScript(opened, sql: "PRAGMA journal_mode = WAL")

            let userVersion = try Self.readUserVersion(opened)

            if userVersion == 0 {
                // Fresh DB: apply initial schema for the current version.
                try Self.runScript(opened, sql: schema.initialSchema)
                try Self.setUserVersion(opened, value: schema.currentVersion)
                self.schemaVersion = schema.currentVersion
            } else if userVersion == schema.currentVersion {
                self.schemaVersion = userVersion
            } else if userVersion > schema.currentVersion {
                throw DatabaseError.newerDatabaseVersion(
                    found: userVersion,
                    supported: schema.currentVersion
                )
            } else {
                // userVersion < currentVersion → migrate forward step-by-step.
                var current = userVersion
                while current < schema.currentVersion {
                    guard let migration = schema.migrations.first(where: {
                        $0.from == current && $0.to == current + 1
                    }) else {
                        throw DatabaseError.migrationPathMissing(
                            from: current,
                            to: current + 1
                        )
                    }
                    try Self.runMigration(opened, migration: migration)
                    current = migration.to
                }
                self.schemaVersion = current
            }
        } catch {
            sqlite3_close(opened)
            self.handle = nil
            throw error
        }
    }

    deinit {
        close()
    }

    public func close() {
        if let h = handle {
            sqlite3_close(h)
            handle = nil
        }
    }

    // MARK: - Internals

    private static func readUserVersion(_ db: OpaquePointer) throws -> Int {
        var stmt: OpaquePointer?
        let prepareRC = sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        guard prepareRC == SQLITE_OK else {
            throw DatabaseError.statementFailed(
                sql: "PRAGMA user_version",
                code: prepareRC,
                message: String(cString: sqlite3_errmsg(db))
            )
        }
        let stepRC = sqlite3_step(stmt)
        guard stepRC == SQLITE_ROW else {
            throw DatabaseError.statementFailed(
                sql: "PRAGMA user_version",
                code: stepRC,
                message: String(cString: sqlite3_errmsg(db))
            )
        }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private static func setUserVersion(_ db: OpaquePointer, value: Int) throws {
        try runScript(db, sql: "PRAGMA user_version = \(value)")
    }

    private static func runMigration(_ db: OpaquePointer, migration: SchemaMigration) throws {
        try runScript(db, sql: "BEGIN")
        do {
            try runScript(db, sql: migration.sql)
            try setUserVersion(db, value: migration.to)
            try runScript(db, sql: "COMMIT")
        } catch let DatabaseError.statementFailed(sql, code, message) {
            try? runScript(db, sql: "ROLLBACK")
            throw DatabaseError.migrationFailed(
                from: migration.from,
                to: migration.to,
                code: code,
                message: "\(message) (sql: \(sql))"
            )
        } catch {
            try? runScript(db, sql: "ROLLBACK")
            throw error
        }
    }

    /// Run a SQL script that may contain multiple `;`-separated statements.
    /// Uses `sqlite3_prepare_v2` repeatedly via the tail pointer so we never
    /// touch `sqlite3_exec`.
    private static func runScript(_ db: OpaquePointer, sql: String) throws {
        try sql.withCString { cString in
            var cursor: UnsafePointer<CChar>? = cString
            while let position = cursor, position.pointee != 0 {
                var stmt: OpaquePointer?
                var tail: UnsafePointer<CChar>?
                let prepareRC = sqlite3_prepare_v2(db, position, -1, &stmt, &tail)
                guard prepareRC == SQLITE_OK else {
                    sqlite3_finalize(stmt)
                    throw DatabaseError.statementFailed(
                        sql: String(cString: position),
                        code: prepareRC,
                        message: String(cString: sqlite3_errmsg(db))
                    )
                }
                if stmt != nil {
                    let stepRC = sqlite3_step(stmt)
                    sqlite3_finalize(stmt)
                    if stepRC != SQLITE_DONE && stepRC != SQLITE_ROW {
                        throw DatabaseError.statementFailed(
                            sql: String(cString: position),
                            code: stepRC,
                            message: String(cString: sqlite3_errmsg(db))
                        )
                    }
                }
                cursor = tail
            }
        }
    }
}
