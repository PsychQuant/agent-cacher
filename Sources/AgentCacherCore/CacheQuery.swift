import Foundation
import SQLite3

/// One call's projection for facade output. Field names match the
/// `<name>_iso` / `<name>_ms` convention required by the spec; with
/// `JSONEncoder.keyEncodingStrategy = .convertToSnakeCase`, the wire form
/// becomes `started_at_iso` / `started_at_ms` for callers.
public struct CallRecord: Sendable, Equatable, Encodable {
    public let callId: Int64
    public let fingerprintSignature: String
    public let rawCommand: String
    public let startedAtIso: String
    public let startedAtMs: Int64
    public let durationMs: Int
    public let exitCode: Int
    public let outputSha256: String?
    public let outputByteSize: Int?
}

public struct FetchedOutput: Sendable, Equatable {
    public let sha256: String
    public let byteSize: Int
    public let bytes: Data
}

public enum CacheQueryError: Error, Equatable {
    case callNotFound(Int64)
    case sqlite(message: String, code: Int32)
    case outputFileMissing(path: String)
    case diffOutputNotUTF8(side: String, callId: Int64)
    case diffToolFailed(message: String)
}

/// Read-only API surface: lookup by fingerprint, fetch output, recent within
/// window, diff two outputs. Opens its own SQLITE_OPEN_READONLY connection so
/// no query path can ever write — the type system itself can't statically
/// guarantee this, but the SQLite handle does (write attempts return
/// SQLITE_READONLY).
public final class CacheQuery {

    private var handle: OpaquePointer?

    public init(databasePath: URL) throws {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
        let openRC = sqlite3_open_v2(databasePath.path, &db, flags, nil)
        guard openRC == SQLITE_OK, let opened = db else {
            let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            sqlite3_close(db)
            throw CacheQueryError.sqlite(message: msg, code: openRC)
        }
        self.handle = opened
        sqlite3_busy_timeout(opened, 5_000)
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

    // MARK: - lookup

    /// Most recent N calls matching the fingerprint signature, newest first.
    /// Returns empty list (not error) when nothing matches.
    public func lookup(signature: String, limit: Int) throws -> [CallRecord] {
        let sql = """
            SELECT c.ROWID, f.signature, c.raw_command, c.started_at,
                   c.duration_ms, c.exit_code, o.sha256, o.byte_size
            FROM calls c
            JOIN fingerprints f ON f.ROWID = c.fingerprint_id
            LEFT JOIN outputs o ON o.ROWID = c.output_id
            WHERE f.signature = ?
            ORDER BY c.started_at DESC
            LIMIT ?
            """
        return try collectRecords(sql: sql) { stmt in
            sqlite3_bind_text(stmt, 1, signature, -1, Self.SQLITE_TRANSIENT)
            sqlite3_bind_int64(stmt, 2, Int64(limit))
        }
    }

    // MARK: - fetch

    /// Returns the output bytes recorded for `callId`. nil when the call
    /// exists but has no recorded output. Throws callNotFound when no row
    /// with that ROWID exists.
    public func fetch(callId: Int64) throws -> FetchedOutput? {
        let sql = """
            SELECT c.output_id, o.sha256, o.byte_size, o.body, o.body_path
            FROM calls c
            LEFT JOIN outputs o ON o.ROWID = c.output_id
            WHERE c.ROWID = ?
            """
        var stmt: OpaquePointer?
        let prepareRC = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        try ensureOK(prepareRC)
        sqlite3_bind_int64(stmt, 1, callId)

        let stepRC = sqlite3_step(stmt)
        if stepRC == SQLITE_DONE {
            throw CacheQueryError.callNotFound(callId)
        }
        guard stepRC == SQLITE_ROW else {
            try ensureOK(stepRC)
            return nil
        }

        // output_id NULL → call has no recorded output
        if sqlite3_column_type(stmt, 0) == SQLITE_NULL {
            return nil
        }

        let sha256 = String(cString: sqlite3_column_text(stmt, 1))
        let byteSize = Int(sqlite3_column_int64(stmt, 2))

        if sqlite3_column_type(stmt, 3) != SQLITE_NULL {
            // inline body
            let n = Int(sqlite3_column_bytes(stmt, 3))
            let bytes: Data
            if n > 0, let ptr = sqlite3_column_blob(stmt, 3) {
                bytes = Data(bytes: ptr, count: n)
            } else {
                bytes = Data()
            }
            return FetchedOutput(sha256: sha256, byteSize: byteSize, bytes: bytes)
        } else {
            // spilled — read from path
            let path = String(cString: sqlite3_column_text(stmt, 4))
            let url = URL(fileURLWithPath: path)
            guard FileManager.default.fileExists(atPath: path) else {
                throw CacheQueryError.outputFileMissing(path: path)
            }
            let bytes = try Data(contentsOf: url)
            return FetchedOutput(sha256: sha256, byteSize: byteSize, bytes: bytes)
        }
    }

    // MARK: - recent

    /// Calls whose `started_at` falls within `[now - windowSeconds, now]`,
    /// optionally filtered by `binary` (exact match). Newest first.
    public func recent(binary: String?, windowSeconds: Int, now: Date = Date()) throws -> [CallRecord] {
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let lowerMs = nowMs - Int64(windowSeconds) * 1000

        var sql = """
            SELECT c.ROWID, f.signature, c.raw_command, c.started_at,
                   c.duration_ms, c.exit_code, o.sha256, o.byte_size
            FROM calls c
            JOIN fingerprints f ON f.ROWID = c.fingerprint_id
            LEFT JOIN outputs o ON o.ROWID = c.output_id
            WHERE c.started_at BETWEEN ? AND ?
            """
        if binary != nil {
            sql += " AND f.binary = ?"
        }
        sql += " ORDER BY c.started_at DESC"

        return try collectRecords(sql: sql) { stmt in
            sqlite3_bind_int64(stmt, 1, lowerMs)
            sqlite3_bind_int64(stmt, 2, nowMs)
            if let binary {
                sqlite3_bind_text(stmt, 3, binary, -1, Self.SQLITE_TRANSIENT)
            }
        }
    }

    // MARK: - diff

    /// Unified diff between two calls' outputs. Empty string when both
    /// outputs share the same sha256. Throws diffOutputNotUTF8 when either
    /// side is not valid UTF-8.
    public func diff(callA: Int64, callB: Int64) throws -> String {
        guard let outputA = try fetch(callId: callA) else {
            throw CacheQueryError.callNotFound(callA)
        }
        guard let outputB = try fetch(callId: callB) else {
            throw CacheQueryError.callNotFound(callB)
        }

        if outputA.sha256 == outputB.sha256 {
            return ""
        }

        guard String(data: outputA.bytes, encoding: .utf8) != nil else {
            throw CacheQueryError.diffOutputNotUTF8(side: "A", callId: callA)
        }
        guard String(data: outputB.bytes, encoding: .utf8) != nil else {
            throw CacheQueryError.diffOutputNotUTF8(side: "B", callId: callB)
        }

        return try runUnifiedDiff(a: outputA.bytes, b: outputB.bytes,
                                  labelA: "call \(callA)", labelB: "call \(callB)")
    }

    // MARK: - Internals

    private func collectRecords(sql: String, bind: (OpaquePointer?) -> Void) throws -> [CallRecord] {
        var stmt: OpaquePointer?
        let prepareRC = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        try ensureOK(prepareRC)
        bind(stmt)

        var records: [CallRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let callId = sqlite3_column_int64(stmt, 0)
            let signature = String(cString: sqlite3_column_text(stmt, 1))
            let rawCommand = String(cString: sqlite3_column_text(stmt, 2))
            let startedAt = sqlite3_column_int64(stmt, 3)
            let durationMs = Int(sqlite3_column_int64(stmt, 4))
            let exitCode = Int(sqlite3_column_int64(stmt, 5))

            let sha256: String? = sqlite3_column_type(stmt, 6) == SQLITE_NULL
                ? nil : String(cString: sqlite3_column_text(stmt, 6))
            let byteSize: Int? = sqlite3_column_type(stmt, 7) == SQLITE_NULL
                ? nil : Int(sqlite3_column_int64(stmt, 7))

            records.append(CallRecord(
                callId: callId,
                fingerprintSignature: signature,
                rawCommand: rawCommand,
                startedAtIso: Timestamps.iso8601UTC(epochMs: startedAt),
                startedAtMs: startedAt,
                durationMs: durationMs,
                exitCode: exitCode,
                outputSha256: sha256,
                outputByteSize: byteSize
            ))
        }
        return records
    }

    private func ensureOK(_ rc: Int32) throws {
        guard rc == SQLITE_OK || rc == SQLITE_DONE || rc == SQLITE_ROW else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            throw CacheQueryError.sqlite(message: msg, code: rc)
        }
    }

    private static let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func runUnifiedDiff(a: Data, b: Data, labelA: String, labelB: String) throws -> String {
        // Use /usr/bin/diff -u; ubiquitous on macOS and Linux. Both inputs
        // written to private temp files (mode 0600) and removed on exit.
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-cacher-diff-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tmp) }

        let pathA = tmp.appendingPathComponent("a")
        let pathB = tmp.appendingPathComponent("b")
        guard FileManager.default.createFile(atPath: pathA.path, contents: a,
                                             attributes: [.posixPermissions: 0o600]),
              FileManager.default.createFile(atPath: pathB.path, contents: b,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CacheQueryError.diffToolFailed(message: "could not write temp diff inputs")
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/diff")
        process.arguments = ["-u", "--label", labelA, "--label", labelB, pathA.path, pathB.path]
        process.environment = [:]

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        do {
            try process.run()
        } catch {
            throw CacheQueryError.diffToolFailed(message: "spawn diff: \(error.localizedDescription)")
        }
        process.waitUntilExit()

        // diff(1) exit code: 0 = identical, 1 = differ, 2 = error.
        let outData = stdout.fileHandleForReading.readDataToEndOfFile()
        let errData = stderr.fileHandleForReading.readDataToEndOfFile()
        switch process.terminationStatus {
        case 0, 1:
            return String(data: outData, encoding: .utf8) ?? ""
        default:
            let msg = String(data: errData, encoding: .utf8) ?? "rc=\(process.terminationStatus)"
            throw CacheQueryError.diffToolFailed(message: msg)
        }
    }
}
