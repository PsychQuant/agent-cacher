import XCTest
import SQLite3
@testable import AgentCacherCore

final class CLIEndToEndTests: XCTestCase {

    private var tempDir: URL!
    private var dbURL: URL!
    private var binaryURL: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-cacher-cli-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        dbURL = tempDir.appendingPathComponent("cache.db")

        // Locate the built `cacher` binary alongside the test bundle in .build/<config>/.
        let bundleDir = Bundle(for: type(of: self)).bundleURL.deletingLastPathComponent()
        binaryURL = bundleDir.appendingPathComponent("cacher")
        try XCTSkipUnless(
            FileManager.default.fileExists(atPath: binaryURL.path),
            "cacher binary not built at \(binaryURL.path); run `swift build` first"
        )
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - record-internal

    func testRecordInternalWritesCallAndOutput() throws {
        let result = try runCacher(
            args: [
                "record-internal",
                "--db-path", dbURL.path,
                "--signature", "git status",
                "--binary", "git",
                "--first-arg", "status",
                "--raw-command", "git status -s",
                "--started-at-ms", "5000",
                "--duration-ms", "12",
                "--exit-code", "0",
            ],
            stdin: Data("M  README.md\n".utf8)
        )
        XCTAssertEqual(result.exitCode, 0, "stderr=\(result.stderrString)")
        let stdoutTrimmed = result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(stdoutTrimmed, "1", "first call ROWID should be 1; got \(stdoutTrimmed)")

        // Verify directly via a CacheQuery
        let query = try CacheQuery(databasePath: dbURL)
        defer { query.close() }
        let records = try query.lookup(signature: "git status", limit: 5)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].rawCommand, "git status -s")
        XCTAssertEqual(records[0].startedAtMs, 5000)
        XCTAssertEqual(records[0].outputByteSize, 13) // "M  README.md\n" = 13 bytes
    }

    // MARK: - lookup --json

    func testLookupJSONShape() throws {
        try seedTwoCalls()
        let result = try runCacher(args: [
            "lookup", "--db-path", dbURL.path, "--limit", "5", "--json", "git status",
        ])
        XCTAssertEqual(result.exitCode, 0, result.stderrString)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: result.stdout) as? [[String: Any]])
        XCTAssertEqual(json.count, 2)
        let first = json[0]
        XCTAssertNotNil(first["call_id"])
        XCTAssertNotNil(first["fingerprint_signature"])
        XCTAssertNotNil(first["raw_command"])
        XCTAssertNotNil(first["started_at_iso"])
        XCTAssertNotNil(first["started_at_ms"])
        XCTAssertNotNil(first["duration_ms"])
        XCTAssertNotNil(first["exit_code"])
    }

    // MARK: - fetch

    func testFetchRawDumpsBytes() throws {
        try seedTwoCalls(outputBytes: Data("hello world\n".utf8))
        let result = try runCacher(args: ["fetch", "--db-path", dbURL.path, "1"])
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.stdoutString, "hello world\n")
    }

    func testFetchJSONIncludesBase64() throws {
        let bytes = Data("hello\n".utf8)
        try seedTwoCalls(outputBytes: bytes)
        let result = try runCacher(args: ["fetch", "--db-path", dbURL.path, "--json", "1"])
        XCTAssertEqual(result.exitCode, 0)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: result.stdout) as? [String: Any])
        XCTAssertEqual(json["byte_size"] as? Int, bytes.count)
        let base64 = try XCTUnwrap(json["bytes_base64"] as? String)
        XCTAssertEqual(Data(base64Encoded: base64), bytes)
        XCTAssertEqual((json["sha256"] as? String)?.count, 64)
    }

    // MARK: - recent --json

    func testRecentJSONStructure() throws {
        try seedTwoCalls()
        let result = try runCacher(args: [
            "recent", "--db-path", dbURL.path, "--window-seconds", "86400000", "--json",
        ])
        XCTAssertEqual(result.exitCode, 0)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: result.stdout) as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(json.count, 2)
    }

    // MARK: - diff

    func testDiffEmitsUnifiedDiff() throws {
        try writeCallWithOutput(signature: "echo a", binary: "echo", started: 1, output: Data("alpha\n".utf8))
        try writeCallWithOutput(signature: "echo a", binary: "echo", started: 2, output: Data("beta\n".utf8))
        let result = try runCacher(args: ["diff", "--db-path", dbURL.path, "1", "2"])
        XCTAssertEqual(result.exitCode, 0, result.stderrString)
        XCTAssertTrue(result.stdoutString.contains("-alpha"))
        XCTAssertTrue(result.stdoutString.contains("+beta"))
    }

    // MARK: - Helpers

    private func seedTwoCalls(outputBytes: Data = Data("default\n".utf8)) throws {
        // Use now-relative timestamps so `recent` (which filters on real wall clock) can find them.
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        try writeCallWithOutput(signature: "git status", binary: "git", started: nowMs - 5_000, output: outputBytes)
        try writeCallWithOutput(signature: "git status", binary: "git", started: nowMs - 1_000, output: outputBytes)
    }

    private func writeCallWithOutput(signature: String, binary: String, started: Int64, output: Data) throws {
        let result = try runCacher(
            args: [
                "record-internal",
                "--db-path", dbURL.path,
                "--signature", signature,
                "--binary", binary,
                "--first-arg", signature.split(separator: " ").dropFirst().first.map(String.init) ?? "",
                "--raw-command", signature,
                "--started-at-ms", "\(started)",
                "--duration-ms", "1",
                "--exit-code", "0",
            ],
            stdin: output
        )
        XCTAssertEqual(result.exitCode, 0, "seed failed: \(result.stderrString)")
    }

    private struct ProcessResult {
        let exitCode: Int32
        let stdout: Data
        let stderr: Data
        var stdoutString: String { String(data: stdout, encoding: .utf8) ?? "" }
        var stderrString: String { String(data: stderr, encoding: .utf8) ?? "" }
    }

    private func runCacher(args: [String], stdin: Data = Data()) throws -> ProcessResult {
        let process = Process()
        process.executableURL = binaryURL
        process.arguments = args
        process.environment = ProcessInfo.processInfo.environment

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()
        if !stdin.isEmpty {
            try stdinPipe.fileHandleForWriting.write(contentsOf: stdin)
        }
        try stdinPipe.fileHandleForWriting.close()
        let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return ProcessResult(exitCode: process.terminationStatus, stdout: outData, stderr: errData)
    }
}
