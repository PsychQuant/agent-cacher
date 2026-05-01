import Foundation

/// One ordered, idempotent step that promotes the cache database from
/// `from` to `to`. Migrations must form a step-by-step chain (`to == from + 1`).
public struct SchemaMigration: Sendable {
    public let from: Int
    public let to: Int
    public let sql: String

    public init(from: Int, to: Int, sql: String) {
        self.from = from
        self.to = to
        self.sql = sql
    }
}

/// Immutable description of the cache database schema and the migrations
/// available to bring older databases forward.
public struct SchemaDefinition: Sendable {
    public let currentVersion: Int
    public let initialSchema: String
    public let migrations: [SchemaMigration]

    public init(currentVersion: Int, initialSchema: String, migrations: [SchemaMigration]) {
        self.currentVersion = currentVersion
        self.initialSchema = initialSchema
        self.migrations = migrations
    }

    /// The schema shipped with this build of agent-cacher. v1 contains the
    /// three normalized tables (`fingerprints`, `calls`, `outputs`) plus the
    /// `(fingerprint_id, started_at DESC)` index that serves "recent N" queries.
    public static let current = SchemaDefinition(
        currentVersion: 1,
        initialSchema: """
            CREATE TABLE fingerprints (
                signature  TEXT NOT NULL UNIQUE,
                binary     TEXT NOT NULL,
                first_arg  TEXT,
                created_at INTEGER NOT NULL
            );

            CREATE TABLE outputs (
                sha256    TEXT NOT NULL UNIQUE,
                byte_size INTEGER NOT NULL,
                body      BLOB,
                body_path TEXT
            );

            CREATE TABLE calls (
                fingerprint_id INTEGER NOT NULL REFERENCES fingerprints(ROWID),
                raw_command    TEXT NOT NULL,
                started_at     INTEGER NOT NULL,
                duration_ms    INTEGER NOT NULL,
                exit_code      INTEGER NOT NULL,
                cwd            TEXT,
                env_hash       TEXT,
                output_id      INTEGER REFERENCES outputs(ROWID)
            );

            CREATE INDEX idx_calls_fingerprint_started_at
                ON calls (fingerprint_id, started_at DESC);
            """,
        migrations: []
    )
}
