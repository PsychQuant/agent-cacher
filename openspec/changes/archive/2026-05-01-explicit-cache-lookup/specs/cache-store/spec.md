## ADDED Requirements

### Requirement: Normalized SQLite schema

The system SHALL store cache data in a single SQLite database using a normalized schema with three tables: `fingerprints`, `calls`, and `outputs`. Tables SHALL relate via integer ROWID foreign keys: `calls.fingerprint_id` references `fingerprints.ROWID`, and `calls.output_id` references `outputs.ROWID` (nullable until output is recorded).

The schema SHALL include the following columns at minimum:

- `fingerprints(ROWID, signature TEXT UNIQUE NOT NULL, binary TEXT NOT NULL, first_arg TEXT, created_at INTEGER NOT NULL)`
- `calls(ROWID, fingerprint_id INTEGER NOT NULL, raw_command TEXT NOT NULL, started_at INTEGER NOT NULL, duration_ms INTEGER NOT NULL, exit_code INTEGER NOT NULL, cwd TEXT, env_hash TEXT, output_id INTEGER)`
- `outputs(ROWID, sha256 TEXT UNIQUE NOT NULL, byte_size INTEGER NOT NULL, body BLOB, body_path TEXT)`

The schema SHALL include an index on `calls(fingerprint_id, started_at DESC)` and rely on the UNIQUE constraint on `outputs.sha256` for dedup lookups.

#### Scenario: First open creates schema

- **WHEN** the cache store opens a database file that does not exist
- **THEN** the store creates the file and applies the full schema with all three tables and required indexes before returning to the caller

#### Scenario: Existing database is reused without recreation

- **WHEN** the cache store opens a database file whose schema version matches the current code
- **THEN** the store reuses the existing tables without dropping or recreating them

### Requirement: Append-only call history

The system SHALL treat the `calls` table as append-only with one exception: the system SHALL update a call row's `output_id` at most once per row, transitioning the value from NULL to a concrete output ROWID after the corresponding output row is inserted. The system SHALL NOT modify any other column on `calls` after insertion. The system SHALL NOT expose any API that deletes rows from `calls`.

#### Scenario: Recording a new call inserts a fresh row

- **WHEN** a wrapper records a call with a given fingerprint, raw command, timestamps, and exit code
- **THEN** the store inserts a new row in `calls` and does not modify any existing call row

#### Scenario: Linking output to call updates only output_id

- **WHEN** the store records the output for a call whose row already exists with `output_id` NULL
- **THEN** the store updates only the `output_id` column on that row and leaves all other columns unchanged

### Requirement: Output dedup by SHA256

The system SHALL compute the SHA256 hash of every recorded output and use it as the deduplication key. When recording an output whose hash already exists in `outputs`, the store SHALL reuse the existing `outputs.ROWID` instead of inserting a duplicate row.

If the store encounters a hash collision where the existing row's `byte_size` differs from the new output's `byte_size`, the store SHALL abort the write and surface an error rather than silently reusing the row.

#### Scenario: Identical outputs share one row

- **WHEN** two different calls produce byte-identical outputs
- **THEN** both call rows reference the same `outputs.ROWID`, and the `outputs` table contains exactly one row for that hash

##### Example: same fingerprint run twice with identical output

- **GIVEN** a wrapper for `system_profiler SPFontsDataType` produces a 4 MiB output with hash `abc...`
- **WHEN** the wrapper runs twice in succession with the same output
- **THEN** `calls` contains 2 rows and `outputs` contains 1 row; both call rows have `output_id` pointing to the single output row

#### Scenario: Hash collision with different sizes aborts

- **WHEN** the store attempts to record an output whose SHA256 matches an existing row but whose `byte_size` differs
- **THEN** the store raises an error and does not insert the call's `output_id` link

### Requirement: Large output spill to filesystem

When an output's `byte_size` exceeds 1,048,576 bytes (1 MiB), the system SHALL write the output bytes to a file at `<cache-dir>/blobs/<sha256>` and store the absolute path in `outputs.body_path`, leaving `outputs.body` NULL. When `byte_size` is at or below the threshold, the system SHALL store the bytes in `outputs.body` and leave `outputs.body_path` NULL. Exactly one of `body` and `body_path` SHALL be non-NULL on every output row.

#### Scenario: Small output stored inline

- **WHEN** a wrapper records an output of 8 KiB
- **THEN** `outputs.body` contains the bytes and `outputs.body_path` is NULL

#### Scenario: Large output spilled to file

- **WHEN** a wrapper records an output of 5 MiB with hash `xyz...`
- **THEN** the store writes the bytes to `<cache-dir>/blobs/xyz...`, sets `outputs.body_path` to that path, and leaves `outputs.body` NULL

### Requirement: Concurrent write safety via WAL

The system SHALL configure the SQLite database in WAL (Write-Ahead Logging) journal mode at first open. The store SHALL permit multiple processes to open writer connections concurrently without data corruption; SQLite serializes writes internally and the store SHALL NOT add an external lock layer.

#### Scenario: Two wrappers write concurrently

- **WHEN** two wrapper processes invoke the store's record-call API at overlapping times
- **THEN** both calls are persisted as distinct rows with no data loss and no schema corruption

### Requirement: Schema migration on version mismatch

The system SHALL track the schema version in a dedicated `schema_version` table or PRAGMA. When the store opens a database whose schema version is older than the current code, the store SHALL apply forward migrations in version order. The store SHALL refuse to open a database whose schema version is newer than the current code and SHALL surface an error indicating that a newer cacher binary is required.

#### Scenario: Newer database refused

- **WHEN** the store opens a database whose `schema_version` is 5 while the current code supports up to version 3
- **THEN** the store returns an error indicating that the database was created by a newer cacher binary, and does not modify the database

#### Scenario: Older database migrated forward

- **WHEN** the store opens a database whose `schema_version` is 1 while the current code supports up to version 3
- **THEN** the store applies migrations 1 to 2 and 2 to 3 in order before returning to the caller, and the database's recorded `schema_version` is then 3
