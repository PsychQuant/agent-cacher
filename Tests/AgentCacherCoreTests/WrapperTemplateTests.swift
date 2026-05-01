import XCTest
@testable import AgentCacherCore

/// End-to-end exercise of wrapper-template.sh: spawn it wrapping a known
/// binary, verify stdin/stdout/stderr/exit-code passthrough, and confirm
/// the cache store recorded the call.
final class WrapperTemplateTests: XCTestCase {

    private var tempDir: URL!
    private var dbURL: URL!
    private var binaryURL: URL!
    private var templatePath: String!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-cacher-wrapper-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        dbURL = tempDir.appendingPathComponent("cache.db")

        let bundleDir = Bundle(for: type(of: self)).bundleURL.deletingLastPathComponent()
        binaryURL = bundleDir.appendingPathComponent("cacher")
        try XCTSkipUnless(
            FileManager.default.fileExists(atPath: binaryURL.path),
            "cacher binary not built at \(binaryURL.path)"
        )

        // Locate wrapper-template.sh relative to this source file (package root).
        let sourceURL = URL(fileURLWithPath: #filePath)
        let packageRoot = sourceURL
            .deletingLastPathComponent() // AgentCacherCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // package root
        templatePath = packageRoot
            .appendingPathComponent("Sources/AgentCacherWrappers/wrapper-template.sh")
            .path
        try XCTSkipUnless(
            FileManager.default.fileExists(atPath: templatePath),
            "wrapper-template.sh not found at \(templatePath ?? "")"
        )
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    func testWrapperPassesThroughExitZero() throws {
        let result = try runWrapped(
            underlying: "/bin/echo",
            signature: "echo hello",
            binary: "echo",
            firstArg: "hello",
            args: ["hello", "world"]
        )
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.stdoutString, "hello world\n")

        // Cache should have one row for this call
        let query = try CacheQuery(databasePath: dbURL)
        defer { query.close() }
        let records = try query.lookup(signature: "echo hello", limit: 5)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].exitCode, 0)
        XCTAssertEqual(records[0].outputByteSize, 12) // "hello world\n"
    }

    func testWrapperPassesThroughNonZeroExit() throws {
        let result = try runWrapped(
            underlying: "/usr/bin/false",
            signature: "false",
            binary: "false",
            firstArg: nil,
            args: []
        )
        XCTAssertEqual(result.exitCode, 1, "wrapper must propagate /usr/bin/false's non-zero exit")

        let query = try CacheQuery(databasePath: dbURL)
        defer { query.close() }
        let records = try query.lookup(signature: "false", limit: 5)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].exitCode, 1, "exit code must also be recorded as 1")
    }

    func testWrapperFailOpenWhenCacherCLIMissing() throws {
        // Point AGENT_CACHER_CLI at a nonexistent path. The underlying command
        // must still succeed and the wrapper must exit 0 with a stderr warning.
        let result = try runWrapped(
            underlying: "/bin/echo",
            signature: "echo fail-open",
            binary: "echo",
            firstArg: "fail-open",
            args: ["fail-open"],
            cacherCLI: "/nonexistent/cacher-binary-that-does-not-exist"
        )
        XCTAssertEqual(result.exitCode, 0, "underlying echo succeeded; wrapper must not propagate cache failure")
        XCTAssertEqual(result.stdoutString, "fail-open\n")
        XCTAssertTrue(
            result.stderrString.contains("agent-cacher: warning"),
            "expected fail-open stderr warning; got: \(result.stderrString)"
        )
    }

    // MARK: - Helpers

    private struct ProcessResult {
        let exitCode: Int32
        let stdout: Data
        let stderr: Data
        var stdoutString: String { String(data: stdout, encoding: .utf8) ?? "" }
        var stderrString: String { String(data: stderr, encoding: .utf8) ?? "" }
    }

    private func runWrapped(
        underlying: String,
        signature: String,
        binary: String,
        firstArg: String?,
        args: [String],
        cacherCLI: String? = nil
    ) throws -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [templatePath] + args

        var env: [String: String] = [
            "AGENT_CACHER_BIN": underlying,
            "AGENT_CACHER_SIGNATURE": signature,
            "AGENT_CACHER_BINARY": binary,
            "AGENT_CACHER_DB_PATH": dbURL.path,
            "AGENT_CACHER_CLI": cacherCLI ?? binaryURL.path,
            "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin",
        ]
        if let firstArg {
            env["AGENT_CACHER_FIRST_ARG"] = firstArg
        }
        process.environment = env

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        let stdinPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = stdinPipe
        try process.run()
        try stdinPipe.fileHandleForWriting.close()
        let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return ProcessResult(exitCode: process.terminationStatus, stdout: outData, stderr: errData)
    }
}
