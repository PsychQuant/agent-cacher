## ADDED Requirements

### Requirement: Lookup by fingerprint returns recent calls

The system SHALL provide a `lookup` operation that, given a fingerprint signature and an integer limit `N`, returns the `N` most recent calls matching that fingerprint, ordered by `started_at` descending. Each returned record SHALL include at least: `call_id`, `fingerprint_signature`, `raw_command`, `started_at` (ISO 8601 string and epoch milliseconds), `duration_ms`, `exit_code`, `output_sha256` (or NULL if no output recorded), and `output_byte_size` (or NULL).

If no calls match the fingerprint, the operation SHALL return an empty list, NOT an error.

#### Scenario: Recent calls returned in descending order

- **WHEN** the caller invokes `lookup(signature="git status", limit=3)` and the store contains 5 matching calls
- **THEN** the operation returns the 3 most recent calls ordered with the newest first

##### Example: lookup with mixed timestamps

- **GIVEN** five `git status` calls recorded at epoch ms 1000, 2000, 3000, 4000, 5000
- **WHEN** the caller invokes `lookup(signature="git status", limit=3)`
- **THEN** the result contains calls with `started_at` 5000, 4000, 3000 in that order

#### Scenario: No matches returns empty list

- **WHEN** the caller invokes `lookup(signature="never-run-command", limit=10)` and no matching calls exist
- **THEN** the operation returns an empty list and does not raise an error

### Requirement: Fetch retrieves output bytes by call ID

The system SHALL provide a `fetch` operation that, given a call ROWID, returns the output bytes recorded for that call along with metadata: `sha256`, `byte_size`, and the bytes themselves. The bytes SHALL be returned regardless of whether the underlying output is stored inline (`body` BLOB) or spilled to a file (`body_path`); the facade SHALL transparently read from disk when the output is spilled.

If the call has no output recorded (`output_id` is NULL), `fetch` SHALL return a `null` result, not an error. If the call ROWID does not exist, `fetch` SHALL raise a not-found error.

#### Scenario: Fetch inline output

- **WHEN** the caller invokes `fetch(call_id=42)` and call 42's output is stored inline
- **THEN** the operation returns the bytes from `outputs.body` together with `sha256` and `byte_size`

#### Scenario: Fetch spilled output

- **WHEN** the caller invokes `fetch(call_id=42)` and call 42's output is spilled to `body_path`
- **THEN** the operation reads the file at `body_path` and returns its bytes together with `sha256` and `byte_size`

#### Scenario: Fetch missing output returns null

- **WHEN** the caller invokes `fetch(call_id=42)` and call 42 has `output_id` NULL
- **THEN** the operation returns null and does not raise an error

#### Scenario: Fetch nonexistent call raises not-found

- **WHEN** the caller invokes `fetch(call_id=999999)` and no call with that ROWID exists
- **THEN** the operation raises a not-found error

### Requirement: Recent operation aggregates within time window

The system SHALL provide a `recent` operation that, given an optional binary name and a time window in seconds, returns all calls whose `started_at` falls within `[now - window_seconds, now]`. When the binary parameter is supplied, results SHALL be filtered to fingerprints whose `binary` column matches exactly. Results SHALL be ordered by `started_at` descending.

Each result record SHALL match the shape returned by `lookup`.

#### Scenario: Recent across all binaries

- **WHEN** the caller invokes `recent(binary=null, window_seconds=3600)`
- **THEN** the operation returns every call whose `started_at` is within the past 3600 seconds, ordered newest first

#### Scenario: Recent filtered by binary

- **WHEN** the caller invokes `recent(binary="gh", window_seconds=600)`
- **THEN** the operation returns only calls whose fingerprint `binary` is exactly `gh` within the past 600 seconds

### Requirement: Diff computes unified diff between two outputs

The system SHALL provide a `diff` operation that, given two call ROWIDs A and B, returns a UTF-8 unified diff string comparing the output bytes of A against B. The operation SHALL treat output bytes as UTF-8 text; if either output is not valid UTF-8, the operation SHALL return an error with a clear message indicating which side failed to decode.

If both call ROWIDs reference outputs with identical SHA256 hashes, the operation SHALL return an empty string without computing the diff.

#### Scenario: Diff identical outputs returns empty

- **WHEN** the caller invokes `diff(call_a=10, call_b=11)` and both calls reference outputs with the same SHA256
- **THEN** the operation returns an empty string

#### Scenario: Diff text outputs returns unified diff

- **WHEN** the caller invokes `diff(call_a=10, call_b=11)` and both outputs are valid UTF-8 with differences
- **THEN** the operation returns a unified diff string with `---` and `+++` headers and `@@` hunk markers

#### Scenario: Diff binary output errors

- **WHEN** the caller invokes `diff(call_a=10, call_b=11)` and call 10's output is not valid UTF-8
- **THEN** the operation returns an error message identifying that call 10's output is not text-decodable

### Requirement: Read-only access guarantees

All `cache-query` operations SHALL open the SQLite database in read-only mode. No query operation SHALL modify any table, file blob, or schema row. The operations SHALL be safe to invoke concurrently from multiple processes alongside writers.

#### Scenario: Query does not modify database

- **WHEN** any query operation completes
- **THEN** the database modification time and content checksums are unchanged from before the operation

### Requirement: Stable response shape across MCP and CLI facades

The MCP server and the CLI SHALL expose the same set of operations (`lookup`, `fetch`, `recent`, `diff`) with semantically identical results for identical inputs. Field names, types, and ordering rules SHALL match between the two facades. The CLI SHALL emit results as JSON when invoked with a `--json` flag.

#### Scenario: Identical lookup output across facades

- **WHEN** the caller invokes the same `lookup` query against the MCP server and against the CLI with `--json`
- **THEN** the resulting JSON documents have identical structure, field names, types, and ordering of records

### Requirement: Timestamps reported in both ISO 8601 and epoch milliseconds

Every timestamp field returned by query operations SHALL include both an ISO 8601 string in UTC (e.g., `2026-05-01T06:24:07Z`) and an integer epoch milliseconds value. Field names SHALL follow the convention `<name>_iso` for the string form and `<name>_ms` for the integer form.

#### Scenario: Lookup result includes both timestamp forms

- **WHEN** a `lookup` result includes a call started at epoch ms 1746080647000
- **THEN** the result record contains `started_at_iso` equal to `2025-05-01T06:24:07Z` and `started_at_ms` equal to 1746080647000
