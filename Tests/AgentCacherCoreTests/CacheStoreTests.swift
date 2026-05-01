import XCTest
import SQLite3
@testable import AgentCacherCore

final class CacheStoreTests: XCTestCase {

    private var tempDir: URL!
    private var dbURL: URL!
    private var db: CacheDatabase!
    private var store: CacheStore!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-cacher-store-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        dbURL = tempDir.appendingPathComponent("cache.db")
        db = try CacheDatabase(path: dbURL, schema: .current)
        store = CacheStore(database: db, cacheDir: tempDir)
    }

    override func tearDownWithError() throws {
        store = nil
        db?.close()
        db = nil
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - recordCall

    func testRecordCallInsertsFingerprintAndCallRow() throws {
        let callID = try store.recordCall(
            signature: "git status",
            binary: "git",
            firstArg: "status",
            rawCommand: "git status",
            startedAtMs: 1_000_000,
            durationMs: 12,
            exitCode: 0,
            cwd: "/tmp",
            envHash: "abc"
        )
        XCTAssertGreaterThan(callID, 0)

        XCTAssertEqual(try queryScalar("SELECT COUNT(*) FROM fingerprints"), 1)
        XCTAssertEqual(try queryScalar("SELECT COUNT(*) FROM calls"), 1)
        XCTAssertEqual(try queryString("SELECT signature FROM fingerprints"), "git status")
        XCTAssertEqual(try queryString("SELECT binary FROM fingerprints"), "git")
        XCTAssertEqual(try queryString("SELECT first_arg FROM fingerprints"), "status")
        XCTAssertNil(try queryNullableInt("SELECT output_id FROM calls WHERE rowid=\(callID)"))
    }

    func testRecordCallReusesExistingFingerprint() throws {
        let id1 = try store.recordCall(
            signature: "git status", binary: "git", firstArg: "status",
            rawCommand: "git status", startedAtMs: 1, durationMs: 5, exitCode: 0,
            cwd: nil, envHash: nil
        )
        let id2 = try store.recordCall(
            signature: "git status", binary: "git", firstArg: "status",
            rawCommand: "git status -s", startedAtMs: 2, durationMs: 7, exitCode: 0,
            cwd: nil, envHash: nil
        )
        XCTAssertNotEqual(id1, id2)

        XCTAssertEqual(try queryScalar("SELECT COUNT(*) FROM fingerprints"), 1)
        XCTAssertEqual(try queryScalar("SELECT COUNT(*) FROM calls"), 2)
        let fp1 = try queryScalar("SELECT fingerprint_id FROM calls WHERE rowid=\(id1)")
        let fp2 = try queryScalar("SELECT fingerprint_id FROM calls WHERE rowid=\(id2)")
        XCTAssertEqual(fp1, fp2)
    }

    func testRecordCallWithNoFirstArgStoresNull() throws {
        let callID = try store.recordCall(
            signature: "ls", binary: "ls", firstArg: nil,
            rawCommand: "ls", startedAtMs: 1, durationMs: 1, exitCode: 0,
            cwd: nil, envHash: nil
        )
        XCTAssertGreaterThan(callID, 0)
        XCTAssertNil(try queryNullableString("SELECT first_arg FROM fingerprints"))
    }

    // MARK: - recordOutput inline

    func testRecordOutputInlineSetsBodyAndLinksCall() throws {
        let callID = try recordSimpleCall()
        let bytes = Data(repeating: 0x42, count: 8 * 1024)

        let outputID = try store.recordOutput(callID: callID, bytes: bytes)
        XCTAssertGreaterThan(outputID, 0)

        XCTAssertEqual(try queryScalar("SELECT COUNT(*) FROM outputs"), 1)
        let body = try queryBlob("SELECT body FROM outputs WHERE rowid=\(outputID)")
        XCTAssertEqual(body, bytes)
        XCTAssertNil(try queryNullableString("SELECT body_path FROM outputs WHERE rowid=\(outputID)"))
        XCTAssertEqual(try queryScalar("SELECT byte_size FROM outputs WHERE rowid=\(outputID)"), bytes.count)

        let linked = try queryScalar("SELECT output_id FROM calls WHERE rowid=\(callID)")
        XCTAssertEqual(linked, Int(outputID))
    }

    // MARK: - recordOutput spilled

    func testRecordOutputSpilledSetsBodyPathAndLinksCall() throws {
        let callID = try recordSimpleCall()
        let bytes = Data(repeating: 0x37, count: 5 * 1024 * 1024) // 5 MiB

        let outputID = try store.recordOutput(callID: callID, bytes: bytes)
        XCTAssertGreaterThan(outputID, 0)

        XCTAssertNil(try queryNullableBlob("SELECT body FROM outputs WHERE rowid=\(outputID)"))
        let path = try XCTUnwrap(try queryNullableString("SELECT body_path FROM outputs WHERE rowid=\(outputID)"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        let onDisk = try Data(contentsOf: URL(fileURLWithPath: path))
        XCTAssertEqual(onDisk, bytes)
    }

    // MARK: - Dedup (Identical outputs share one row)

    func testTwoCallsWithIdenticalOutputShareOneOutputRow() throws {
        let callA = try recordSimpleCall(signature: "system_profiler SPFontsDataType", binary: "system_profiler", firstArg: "SPFontsDataType", startedAtMs: 1)
        let callB = try recordSimpleCall(signature: "system_profiler SPFontsDataType", binary: "system_profiler", firstArg: "SPFontsDataType", startedAtMs: 2)

        let bytes = Data(repeating: 0x99, count: 4 * 1024 * 1024) // 4 MiB
        let outputA = try store.recordOutput(callID: callA, bytes: bytes)
        let outputB = try store.recordOutput(callID: callB, bytes: bytes)

        XCTAssertEqual(outputA, outputB, "identical outputs must share one row")
        XCTAssertEqual(try queryScalar("SELECT COUNT(*) FROM outputs"), 1)
        XCTAssertEqual(try queryScalar("SELECT COUNT(*) FROM calls"), 2)

        XCTAssertEqual(try queryScalar("SELECT output_id FROM calls WHERE rowid=\(callA)"), Int(outputA))
        XCTAssertEqual(try queryScalar("SELECT output_id FROM calls WHERE rowid=\(callB)"), Int(outputB))
    }

    // MARK: - Hash collision with different sizes aborts

    func testHashCollisionWithDifferentSizesAborts() throws {
        let callA = try recordSimpleCall()
        let bytes = Data(repeating: 0x77, count: 100)
        let outputA = try store.recordOutput(callID: callA, bytes: bytes)

        // Manually corrupt the existing row to simulate a collision (same sha256, different size).
        try execStmt("UPDATE outputs SET byte_size = 200 WHERE rowid = \(outputA)")

        let callB = try recordSimpleCall(startedAtMs: 99)
        XCTAssertThrowsError(try store.recordOutput(callID: callB, bytes: bytes)) { error in
            guard case CacheStoreError.sizeMismatch(_, let existing, let new) = error else {
                XCTFail("expected sizeMismatch, got \(error)")
                return
            }
            XCTAssertEqual(existing, 200)
            XCTAssertEqual(new, 100)
        }

        // call B's output_id must remain NULL on abort
        XCTAssertNil(try queryNullableInt("SELECT output_id FROM calls WHERE rowid=\(callB)"))
    }

    // MARK: - Invalid call ID

    func testRecordOutputForUnknownCallIDThrows() {
        let bytes = Data(repeating: 0x01, count: 16)
        XCTAssertThrowsError(try store.recordOutput(callID: 99_999, bytes: bytes)) { error in
            guard case CacheStoreError.invalidCallID(let id) = error else {
                XCTFail("expected invalidCallID, got \(error)")
                return
            }
            XCTAssertEqual(id, 99_999)
        }
    }

    // MARK: - Helpers

    @discardableResult
    private func recordSimpleCall(
        signature: String = "git status",
        binary: String = "git",
        firstArg: String? = "status",
        startedAtMs: Int64 = 1
    ) throws -> Int64 {
        try store.recordCall(
            signature: signature, binary: binary, firstArg: firstArg,
            rawCommand: signature, startedAtMs: startedAtMs, durationMs: 1, exitCode: 0,
            cwd: nil, envHash: nil
        )
    }

    private func execStmt(_ sql: String) throws {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db.handle, sql, -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        XCTAssertEqual(rc, SQLITE_OK, "prepare \(sql)")
        let stepRC = sqlite3_step(stmt)
        XCTAssertTrue(stepRC == SQLITE_DONE || stepRC == SQLITE_ROW, "step \(sql) rc=\(stepRC)")
    }

    private func queryScalar(_ sql: String) throws -> Int {
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db.handle, sql, -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return -1 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private func queryString(_ sql: String) throws -> String {
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db.handle, sql, -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW, let cstr = sqlite3_column_text(stmt, 0) else { return "" }
        return String(cString: cstr)
    }

    private func queryNullableInt(_ sql: String) throws -> Int? {
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db.handle, sql, -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        if sqlite3_column_type(stmt, 0) == SQLITE_NULL { return nil }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private func queryNullableString(_ sql: String) throws -> String? {
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db.handle, sql, -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        if sqlite3_column_type(stmt, 0) == SQLITE_NULL { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) }
    }

    private func queryBlob(_ sql: String) throws -> Data {
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db.handle, sql, -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return Data() }
        let n = Int(sqlite3_column_bytes(stmt, 0))
        guard n > 0, let ptr = sqlite3_column_blob(stmt, 0) else { return Data() }
        return Data(bytes: ptr, count: n)
    }

    private func queryNullableBlob(_ sql: String) throws -> Data? {
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db.handle, sql, -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        if sqlite3_column_type(stmt, 0) == SQLITE_NULL { return nil }
        let n = Int(sqlite3_column_bytes(stmt, 0))
        guard n > 0, let ptr = sqlite3_column_blob(stmt, 0) else { return nil }
        return Data(bytes: ptr, count: n)
    }
}
