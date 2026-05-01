import Foundation
import SQLite3

public enum CacheStoreError: Error, Equatable {
    case sqlite(message: String, code: Int32)
    case invalidCallID(Int64)
    case sizeMismatch(sha256: String, existingSize: Int, newSize: Int)
}

/// Writes calls and outputs into the cache database. Append-only on `calls`
/// (with the single allowed exception of linking `output_id` once); dedup on
/// `outputs` keyed by SHA256 with byte_size cross-check; ≤ 1 MiB inline,
/// > 1 MiB spilled to `<cacheDir>/blobs/<sha256>`.
public final class CacheStore {

    private let database: CacheDatabase
    private let cacheDir: URL

    public init(database: CacheDatabase, cacheDir: URL) {
        self.database = database
        self.cacheDir = cacheDir
    }

    /// Insert (or reuse) the fingerprint, then INSERT a fresh `calls` row.
    /// Returns the new call's ROWID.
    public func recordCall(
        signature: String,
        binary: String,
        firstArg: String?,
        rawCommand: String,
        startedAtMs: Int64,
        durationMs: Int,
        exitCode: Int32,
        cwd: String?,
        envHash: String?
    ) throws -> Int64 {
        let createdAt = Int64(Date().timeIntervalSince1970 * 1000)

        let upsertFingerprint = """
            INSERT INTO fingerprints (signature, binary, first_arg, created_at)
            VALUES (?, ?, ?, ?)
            ON CONFLICT(signature) DO NOTHING
            """
        try runWritingStatement(upsertFingerprint) { stmt in
            try bindText(stmt, index: 1, value: signature)
            try bindText(stmt, index: 2, value: binary)
            try bindOptionalText(stmt, index: 3, value: firstArg)
            try bindInt64(stmt, index: 4, value: createdAt)
        }

        let fingerprintID = try queryInt64(
            sql: "SELECT ROWID FROM fingerprints WHERE signature = ?",
            bindings: { stmt in try self.bindText(stmt, index: 1, value: signature) }
        )

        let insertCall = """
            INSERT INTO calls
                (fingerprint_id, raw_command, started_at, duration_ms, exit_code, cwd, env_hash, output_id)
            VALUES (?, ?, ?, ?, ?, ?, ?, NULL)
            """
        try runWritingStatement(insertCall) { stmt in
            try bindInt64(stmt, index: 1, value: fingerprintID)
            try bindText(stmt, index: 2, value: rawCommand)
            try bindInt64(stmt, index: 3, value: startedAtMs)
            try bindInt(stmt, index: 4, value: durationMs)
            try bindInt(stmt, index: 5, value: Int(exitCode))
            try bindOptionalText(stmt, index: 6, value: cwd)
            try bindOptionalText(stmt, index: 7, value: envHash)
        }

        return sqlite3_last_insert_rowid(database.handle)
    }

    /// Compute hash, dedup against `outputs.sha256`, write inline or spill,
    /// then UPDATE `calls.output_id`. On size-mismatch collision, throws and
    /// leaves the call's `output_id` NULL.
    @discardableResult
    public func recordOutput(callID: Int64, bytes: Data) throws -> Int64 {
        let stored = try OutputHasher.describe(bytes: bytes, cacheDir: cacheDir)

        // Dedup lookup BEFORE we touch `calls`, so a sizeMismatch leaves
        // the call row untouched (output_id remains NULL).
        let outputID: Int64
        if let existing = try lookupOutputBySHA(stored.sha256) {
            do {
                try OutputHasher.validateMatch(
                    existingSha256: existing.sha256,
                    existingSize: existing.byteSize,
                    newSha256: stored.sha256,
                    newSize: stored.byteSize
                )
            } catch let OutputHashError.sizeMismatch(sha, existingSize, newSize) {
                throw CacheStoreError.sizeMismatch(sha256: sha, existingSize: existingSize, newSize: newSize)
            }
            outputID = existing.rowID
        } else {
            outputID = try insertOutput(stored: stored)
        }

        try linkCallToOutput(callID: callID, outputID: outputID)
        return outputID
    }

    // MARK: - Output internals

    private struct ExistingOutput {
        let rowID: Int64
        let sha256: String
        let byteSize: Int
    }

    private func lookupOutputBySHA(_ sha256: String) throws -> ExistingOutput? {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(
            database.handle,
            "SELECT ROWID, sha256, byte_size FROM outputs WHERE sha256 = ?",
            -1, &stmt, nil
        )
        defer { sqlite3_finalize(stmt) }
        try ensureOK(rc)
        try bindText(stmt, index: 1, value: sha256)

        let stepRC = sqlite3_step(stmt)
        if stepRC == SQLITE_DONE { return nil }
        guard stepRC == SQLITE_ROW else { try ensureOK(stepRC); return nil }

        return ExistingOutput(
            rowID: sqlite3_column_int64(stmt, 0),
            sha256: String(cString: sqlite3_column_text(stmt, 1)),
            byteSize: Int(sqlite3_column_int64(stmt, 2))
        )
    }

    private func insertOutput(stored: StoredOutput) throws -> Int64 {
        let sql = """
            INSERT INTO outputs (sha256, byte_size, body, body_path)
            VALUES (?, ?, ?, ?)
            """
        try runWritingStatement(sql) { stmt in
            try self.bindText(stmt, index: 1, value: stored.sha256)
            try self.bindInt(stmt, index: 2, value: stored.byteSize)
            switch stored.storage {
            case .inline(let data):
                try self.bindBlob(stmt, index: 3, value: data)
                try self.bindNull(stmt, index: 4)
            case .spilled(let url):
                try self.bindNull(stmt, index: 3)
                try self.bindText(stmt, index: 4, value: url.path)
            }
        }
        return sqlite3_last_insert_rowid(database.handle)
    }

    private func linkCallToOutput(callID: Int64, outputID: Int64) throws {
        let sql = "UPDATE calls SET output_id = ? WHERE ROWID = ?"
        try runWritingStatement(sql) { stmt in
            try self.bindInt64(stmt, index: 1, value: outputID)
            try self.bindInt64(stmt, index: 2, value: callID)
        }
        let changed = sqlite3_changes(database.handle)
        if changed == 0 {
            throw CacheStoreError.invalidCallID(callID)
        }
    }

    // MARK: - Statement helpers

    private func runWritingStatement(_ sql: String, bind: (OpaquePointer?) throws -> Void) throws {
        var stmt: OpaquePointer?
        let prepareRC = sqlite3_prepare_v2(database.handle, sql, -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        try ensureOK(prepareRC)
        try bind(stmt)
        let stepRC = sqlite3_step(stmt)
        guard stepRC == SQLITE_DONE || stepRC == SQLITE_ROW else {
            try ensureOK(stepRC)
            return
        }
    }

    private func queryInt64(sql: String, bindings: (OpaquePointer?) throws -> Void) throws -> Int64 {
        var stmt: OpaquePointer?
        let prepareRC = sqlite3_prepare_v2(database.handle, sql, -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        try ensureOK(prepareRC)
        try bindings(stmt)
        let stepRC = sqlite3_step(stmt)
        guard stepRC == SQLITE_ROW else {
            try ensureOK(stepRC)
            return 0
        }
        return sqlite3_column_int64(stmt, 0)
    }

    private func ensureOK(_ rc: Int32) throws {
        guard rc == SQLITE_OK || rc == SQLITE_DONE || rc == SQLITE_ROW else {
            let msg = String(cString: sqlite3_errmsg(database.handle))
            throw CacheStoreError.sqlite(message: msg, code: rc)
        }
    }

    // SQLite needs SQLITE_TRANSIENT so it copies the buffer rather than holding the Swift pointer.
    private static let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func bindText(_ stmt: OpaquePointer?, index: Int32, value: String) throws {
        let rc = sqlite3_bind_text(stmt, index, value, -1, Self.SQLITE_TRANSIENT)
        try ensureOK(rc)
    }

    private func bindOptionalText(_ stmt: OpaquePointer?, index: Int32, value: String?) throws {
        if let value {
            try bindText(stmt, index: index, value: value)
        } else {
            try bindNull(stmt, index: index)
        }
    }

    private func bindInt(_ stmt: OpaquePointer?, index: Int32, value: Int) throws {
        try ensureOK(sqlite3_bind_int64(stmt, index, Int64(value)))
    }

    private func bindInt64(_ stmt: OpaquePointer?, index: Int32, value: Int64) throws {
        try ensureOK(sqlite3_bind_int64(stmt, index, value))
    }

    private func bindBlob(_ stmt: OpaquePointer?, index: Int32, value: Data) throws {
        let rc = value.withUnsafeBytes { raw -> Int32 in
            sqlite3_bind_blob(stmt, index, raw.baseAddress, Int32(value.count), Self.SQLITE_TRANSIENT)
        }
        try ensureOK(rc)
    }

    private func bindNull(_ stmt: OpaquePointer?, index: Int32) throws {
        try ensureOK(sqlite3_bind_null(stmt, index))
    }
}
