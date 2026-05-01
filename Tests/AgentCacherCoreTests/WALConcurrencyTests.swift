import XCTest
import SQLite3
@testable import AgentCacherCore

final class WALConcurrencyTests: XCTestCase {

    private var tempDir: URL!
    private var dbURL: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-cacher-wal-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        dbURL = tempDir.appendingPathComponent("cache.db")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    func testWALIsEnabledAtFirstOpen() throws {
        let db = try CacheDatabase(path: dbURL)
        defer { db.close() }

        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db.handle, "PRAGMA journal_mode", -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        XCTAssertEqual(rc, SQLITE_OK)
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        let mode = String(cString: sqlite3_column_text(stmt, 0)).lowercased()
        XCTAssertEqual(mode, "wal")
    }

    func testTwoConcurrentConnectionsBothPersistAllRows() throws {
        // Open two independent connections (the Swift-process equivalent of
        // two separate wrapper processes — SQLite serializes via OS file locks).
        let dbA = try CacheDatabase(path: dbURL)
        let dbB = try CacheDatabase(path: dbURL)
        let storeA = CacheStore(database: dbA, cacheDir: tempDir)
        let storeB = CacheStore(database: dbB, cacheDir: tempDir)

        let writesPerConnection = 50
        let errorBox = ErrorBox()

        DispatchQueue.concurrentPerform(iterations: 2) { idx in
            let store = idx == 0 ? storeA : storeB
            let label = idx == 0 ? "writer-a" : "writer-b"
            for i in 0..<writesPerConnection {
                do {
                    _ = try store.recordCall(
                        signature: "\(label) \(i)",
                        binary: label,
                        firstArg: "\(i)",
                        rawCommand: "\(label) \(i)",
                        startedAtMs: Int64(i),
                        durationMs: 1,
                        exitCode: 0,
                        cwd: nil,
                        envHash: nil
                    )
                } catch {
                    errorBox.append(error)
                    return
                }
            }
        }
        XCTAssertEqual(errorBox.snapshot().count, 0, "concurrent writers errored: \(errorBox.snapshot())")

        dbA.close()
        dbB.close()

        // Verification connection: schema intact, all rows present.
        let verify = try CacheDatabase(path: dbURL)
        defer { verify.close() }

        XCTAssertEqual(try queryScalar(verify, "SELECT COUNT(*) FROM calls"), 2 * writesPerConnection)
        XCTAssertEqual(try queryScalar(verify, "SELECT COUNT(*) FROM fingerprints"), 2 * writesPerConnection)

        // PRAGMA integrity_check returns "ok" if the DB is consistent.
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(verify.handle, "PRAGMA integrity_check", -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        XCTAssertEqual(String(cString: sqlite3_column_text(stmt, 0)).lowercased(), "ok")
    }

    // MARK: - Helpers

    private func queryScalar(_ db: CacheDatabase, _ sql: String) throws -> Int {
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db.handle, sql, -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return -1 }
        return Int(sqlite3_column_int64(stmt, 0))
    }
}

private final class ErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var errors: [Error] = []

    func append(_ error: Error) {
        lock.lock()
        errors.append(error)
        lock.unlock()
    }

    func snapshot() -> [Error] {
        lock.lock()
        defer { lock.unlock() }
        return errors
    }
}
