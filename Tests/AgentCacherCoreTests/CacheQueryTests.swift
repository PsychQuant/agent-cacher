import XCTest
import CryptoKit
import SQLite3
@testable import AgentCacherCore

final class CacheQueryTests: XCTestCase {

    private var tempDir: URL!
    private var dbURL: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-cacher-query-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        dbURL = tempDir.appendingPathComponent("cache.db")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - lookup

    func testLookupReturnsRecentCallsDescending() throws {
        try withWriter { store in
            // Five calls at started_at 1000..5000
            for ms in stride(from: Int64(1000), through: 5000, by: 1000) {
                _ = try store.recordCall(
                    signature: "git status", binary: "git", firstArg: "status",
                    rawCommand: "git status", startedAtMs: ms, durationMs: 1, exitCode: 0,
                    cwd: nil, envHash: nil
                )
            }
        }
        let query = try CacheQuery(databasePath: dbURL)
        defer { query.close() }

        let result = try query.lookup(signature: "git status", limit: 3)
        XCTAssertEqual(result.map { $0.startedAtMs }, [5000, 4000, 3000])
    }

    func testLookupNoMatchReturnsEmptyList() throws {
        try withWriter { store in
            _ = try store.recordCall(
                signature: "git status", binary: "git", firstArg: "status",
                rawCommand: "git status", startedAtMs: 1, durationMs: 1, exitCode: 0,
                cwd: nil, envHash: nil
            )
        }
        let query = try CacheQuery(databasePath: dbURL)
        defer { query.close() }

        let result = try query.lookup(signature: "never-run-command", limit: 10)
        XCTAssertEqual(result.count, 0)
    }

    func testLookupRecordsIncludeBothTimestampForms() throws {
        try withWriter { store in
            _ = try store.recordCall(
                signature: "git status", binary: "git", firstArg: "status",
                rawCommand: "git status", startedAtMs: 1_746_080_647_000, durationMs: 1, exitCode: 0,
                cwd: nil, envHash: nil
            )
        }
        let query = try CacheQuery(databasePath: dbURL)
        defer { query.close() }

        let record = try XCTUnwrap(try query.lookup(signature: "git status", limit: 1).first)
        XCTAssertEqual(record.startedAtMs, 1_746_080_647_000)
        XCTAssertEqual(record.startedAtIso, "2025-05-01T06:24:07Z")
    }

    // MARK: - fetch

    func testFetchInlineOutput() throws {
        let bytes = Data(repeating: 0x42, count: 8 * 1024)
        var callId: Int64 = 0
        try withWriter { store in
            callId = try store.recordCall(
                signature: "echo", binary: "echo", firstArg: nil,
                rawCommand: "echo", startedAtMs: 1, durationMs: 1, exitCode: 0,
                cwd: nil, envHash: nil
            )
            _ = try store.recordOutput(callID: callId, bytes: bytes)
        }
        let query = try CacheQuery(databasePath: dbURL)
        defer { query.close() }

        let fetched = try XCTUnwrap(try query.fetch(callId: callId))
        XCTAssertEqual(fetched.bytes, bytes)
        XCTAssertEqual(fetched.byteSize, bytes.count)
        XCTAssertEqual(fetched.sha256.count, 64)
    }

    func testFetchSpilledOutput() throws {
        let bytes = Data(repeating: 0x37, count: 5 * 1024 * 1024)
        var callId: Int64 = 0
        try withWriter { store in
            callId = try store.recordCall(
                signature: "system_profiler SPFontsDataType", binary: "system_profiler", firstArg: "SPFontsDataType",
                rawCommand: "system_profiler SPFontsDataType", startedAtMs: 1, durationMs: 1, exitCode: 0,
                cwd: nil, envHash: nil
            )
            _ = try store.recordOutput(callID: callId, bytes: bytes)
        }
        let query = try CacheQuery(databasePath: dbURL)
        defer { query.close() }

        let fetched = try XCTUnwrap(try query.fetch(callId: callId))
        XCTAssertEqual(fetched.bytes.count, bytes.count)
        XCTAssertEqual(fetched.bytes, bytes)
    }

    func testFetchCallWithoutOutputReturnsNil() throws {
        var callId: Int64 = 0
        try withWriter { store in
            callId = try store.recordCall(
                signature: "ls", binary: "ls", firstArg: nil,
                rawCommand: "ls", startedAtMs: 1, durationMs: 1, exitCode: 0,
                cwd: nil, envHash: nil
            )
            // No recordOutput → output_id stays NULL
        }
        let query = try CacheQuery(databasePath: dbURL)
        defer { query.close() }

        XCTAssertNil(try query.fetch(callId: callId))
    }

    func testFetchUnknownCallThrowsNotFound() throws {
        try withWriter { _ in } // bootstrap empty DB
        let query = try CacheQuery(databasePath: dbURL)
        defer { query.close() }

        XCTAssertThrowsError(try query.fetch(callId: 99_999)) { error in
            guard case CacheQueryError.callNotFound(let id) = error else {
                XCTFail("expected callNotFound, got \(error)")
                return
            }
            XCTAssertEqual(id, 99_999)
        }
    }

    // MARK: - recent

    func testRecentAcrossAllBinariesWithinWindow() throws {
        let nowMs: Int64 = 100_000
        try withWriter { store in
            _ = try store.recordCall(signature: "git status", binary: "git", firstArg: "status",
                                     rawCommand: "git status", startedAtMs: nowMs - 30_000,
                                     durationMs: 1, exitCode: 0, cwd: nil, envHash: nil)
            _ = try store.recordCall(signature: "gh api", binary: "gh", firstArg: "api",
                                     rawCommand: "gh api", startedAtMs: nowMs - 10_000,
                                     durationMs: 1, exitCode: 0, cwd: nil, envHash: nil)
            _ = try store.recordCall(signature: "old call", binary: "old", firstArg: nil,
                                     rawCommand: "old call", startedAtMs: nowMs - 600_000,
                                     durationMs: 1, exitCode: 0, cwd: nil, envHash: nil)
        }
        let query = try CacheQuery(databasePath: dbURL)
        defer { query.close() }

        let now = Date(timeIntervalSince1970: TimeInterval(nowMs) / 1000.0)
        let result = try query.recent(binary: nil, windowSeconds: 60, now: now)
        XCTAssertEqual(result.map { $0.fingerprintSignature }, ["gh api", "git status"])
    }

    func testRecentFilteredByBinary() throws {
        let nowMs: Int64 = 100_000
        try withWriter { store in
            _ = try store.recordCall(signature: "git status", binary: "git", firstArg: "status",
                                     rawCommand: "git status", startedAtMs: nowMs - 5_000,
                                     durationMs: 1, exitCode: 0, cwd: nil, envHash: nil)
            _ = try store.recordCall(signature: "gh api", binary: "gh", firstArg: "api",
                                     rawCommand: "gh api", startedAtMs: nowMs - 2_000,
                                     durationMs: 1, exitCode: 0, cwd: nil, envHash: nil)
        }
        let query = try CacheQuery(databasePath: dbURL)
        defer { query.close() }

        let now = Date(timeIntervalSince1970: TimeInterval(nowMs) / 1000.0)
        let result = try query.recent(binary: "gh", windowSeconds: 600, now: now)
        XCTAssertEqual(result.map { $0.fingerprintSignature }, ["gh api"])
    }

    // MARK: - diff

    func testDiffIdenticalOutputsReturnsEmpty() throws {
        let bytes = Data("hello\n".utf8)
        var idA: Int64 = 0, idB: Int64 = 0
        try withWriter { store in
            idA = try store.recordCall(signature: "echo", binary: "echo", firstArg: nil,
                                       rawCommand: "echo a", startedAtMs: 1, durationMs: 1, exitCode: 0,
                                       cwd: nil, envHash: nil)
            _ = try store.recordOutput(callID: idA, bytes: bytes)
            idB = try store.recordCall(signature: "echo", binary: "echo", firstArg: nil,
                                       rawCommand: "echo b", startedAtMs: 2, durationMs: 1, exitCode: 0,
                                       cwd: nil, envHash: nil)
            _ = try store.recordOutput(callID: idB, bytes: bytes)
        }
        let query = try CacheQuery(databasePath: dbURL)
        defer { query.close() }

        XCTAssertEqual(try query.diff(callA: idA, callB: idB), "")
    }

    func testDiffDifferentTextOutputsReturnsUnifiedDiff() throws {
        var idA: Int64 = 0, idB: Int64 = 0
        try withWriter { store in
            idA = try store.recordCall(signature: "x", binary: "x", firstArg: nil,
                                       rawCommand: "x", startedAtMs: 1, durationMs: 1, exitCode: 0,
                                       cwd: nil, envHash: nil)
            _ = try store.recordOutput(callID: idA, bytes: Data("alpha\nbeta\n".utf8))
            idB = try store.recordCall(signature: "x", binary: "x", firstArg: nil,
                                       rawCommand: "x", startedAtMs: 2, durationMs: 1, exitCode: 0,
                                       cwd: nil, envHash: nil)
            _ = try store.recordOutput(callID: idB, bytes: Data("alpha\ngamma\n".utf8))
        }
        let query = try CacheQuery(databasePath: dbURL)
        defer { query.close() }

        let result = try query.diff(callA: idA, callB: idB)
        XCTAssertTrue(result.contains("---"))
        XCTAssertTrue(result.contains("+++"))
        XCTAssertTrue(result.contains("@@"))
        XCTAssertTrue(result.contains("-beta"))
        XCTAssertTrue(result.contains("+gamma"))
    }

    func testDiffBinaryOutputThrows() throws {
        let textBytes = Data("hello\n".utf8)
        let binaryBytes = Data([0xFF, 0xFE, 0x00, 0x80, 0x81]) // not valid UTF-8
        var idA: Int64 = 0, idB: Int64 = 0
        try withWriter { store in
            idA = try store.recordCall(signature: "x", binary: "x", firstArg: nil,
                                       rawCommand: "x", startedAtMs: 1, durationMs: 1, exitCode: 0,
                                       cwd: nil, envHash: nil)
            _ = try store.recordOutput(callID: idA, bytes: binaryBytes)
            idB = try store.recordCall(signature: "x", binary: "x", firstArg: nil,
                                       rawCommand: "x", startedAtMs: 2, durationMs: 1, exitCode: 0,
                                       cwd: nil, envHash: nil)
            _ = try store.recordOutput(callID: idB, bytes: textBytes)
        }
        let query = try CacheQuery(databasePath: dbURL)
        defer { query.close() }

        XCTAssertThrowsError(try query.diff(callA: idA, callB: idB)) { error in
            guard case CacheQueryError.diffOutputNotUTF8(let side, let id) = error else {
                XCTFail("expected diffOutputNotUTF8, got \(error)")
                return
            }
            XCTAssertEqual(side, "A")
            XCTAssertEqual(id, idA)
        }
    }

    // MARK: - Read-only access guarantees

    func testReadonlyConnectionRejectsWrites() throws {
        try withWriter { _ in }
        let query = try CacheQuery(databasePath: dbURL)
        defer { query.close() }

        // Try to INSERT via the readonly handle directly — must fail with SQLITE_READONLY.
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(
            sqliteHandle(of: query),
            "INSERT INTO fingerprints(signature, binary, first_arg, created_at) VALUES('x','x','x',1)",
            -1, &stmt, nil
        )
        defer { sqlite3_finalize(stmt) }
        XCTAssertEqual(rc, SQLITE_OK, "prepare should succeed; the write attempt fails at step")
        let stepRC = sqlite3_step(stmt)
        XCTAssertEqual(stepRC, SQLITE_READONLY, "write must be rejected on readonly connection (rc=\(stepRC))")
    }

    func testQueryDoesNotModifyMainDatabaseFile() throws {
        let bytes = Data(repeating: 0x42, count: 8 * 1024)
        var callId: Int64 = 0
        try withWriter { store in
            callId = try store.recordCall(signature: "echo", binary: "echo", firstArg: nil,
                                          rawCommand: "echo", startedAtMs: 1, durationMs: 1, exitCode: 0,
                                          cwd: nil, envHash: nil)
            _ = try store.recordOutput(callID: callId, bytes: bytes)
        }
        // After writer close + checkpoint, snapshot main DB hash + mtime.
        try checkpointMainFile()
        let beforeHash = try sha256OfFile(dbURL)
        let beforeMtime = try mtime(dbURL)

        let query = try CacheQuery(databasePath: dbURL)
        defer { query.close() }
        _ = try query.lookup(signature: "echo", limit: 5)
        _ = try query.fetch(callId: callId)
        _ = try query.recent(binary: nil, windowSeconds: 86_400, now: Date(timeIntervalSince1970: 1000))

        XCTAssertEqual(try sha256OfFile(dbURL), beforeHash)
        XCTAssertEqual(try mtime(dbURL), beforeMtime)
    }

    // MARK: - Helpers

    private func withWriter(_ body: (CacheStore) throws -> Void) throws {
        let db = try CacheDatabase(path: dbURL)
        let store = CacheStore(database: db, cacheDir: tempDir)
        try body(store)
        db.close()
    }

    private func checkpointMainFile() throws {
        // Open a writer connection just to checkpoint, then close. Ensures
        // -wal is fully merged into the main DB before we hash it.
        let db = try CacheDatabase(path: dbURL)
        defer { db.close() }
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db.handle, "PRAGMA wal_checkpoint(TRUNCATE)", -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        _ = sqlite3_step(stmt)
    }

    private func sha256OfFile(_ url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func mtime(_ url: URL) throws -> Date {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs[.modificationDate] as? Date) ?? .distantPast
    }

    /// Test-only access to the readonly handle for SQLite-level assertions.
    private func sqliteHandle(of query: CacheQuery) -> OpaquePointer? {
        // Use Mirror to read the private `handle` property without exposing it publicly.
        let mirror = Mirror(reflecting: query)
        for child in mirror.children where child.label == "handle" {
            return child.value as? OpaquePointer
        }
        return nil
    }
}
