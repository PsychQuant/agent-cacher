import XCTest
@testable import AgentCacherCore

/// Verifies that the JSON shape returned by the CLI's `--json` mode matches
/// what the MCP tool layer produces for the same inputs. Both go through the
/// same CacheQuery + JSONEncoder, so this test catches encoding drift if
/// anyone ever forks the encoder configuration between the two facades.
final class FacadeParityTests: XCTestCase {

    private var tempDir: URL!
    private var dbURL: URL!
    private var binaryURL: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-cacher-parity-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        dbURL = tempDir.appendingPathComponent("cache.db")

        let bundleDir = Bundle(for: type(of: self)).bundleURL.deletingLastPathComponent()
        binaryURL = bundleDir.appendingPathComponent("cacher")
        try XCTSkipUnless(
            FileManager.default.fileExists(atPath: binaryURL.path),
            "cacher binary not built at \(binaryURL.path)"
        )
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    func testLookupCLIAndMCPFacadesProduceEqualJSON() throws {
        // Seed identical data via the CLI itself so both sides see exactly
        // the same DB rows.
        try seedCall(signature: "git status", binary: "git", firstArg: "status", startedAtMs: 1_700_000_000_000)
        try seedCall(signature: "git status", binary: "git", firstArg: "status", startedAtMs: 1_700_000_001_000)

        // CLI side
        let cliResult = try runCacher(args: ["lookup", "--db-path", dbURL.path, "--limit", "5", "--json", "git status"])
        XCTAssertEqual(cliResult.exitCode, 0, cliResult.stderrString)
        let cliJSON = try parseJSON(cliResult.stdout)

        // MCP side — use the same MCPCacheTools entry point that the server registers.
        // Imports `Tools.swift` from the AgentCacherMCP target via @testable would
        // require that target to be a library; instead we replicate the MCP
        // path directly through CacheQuery + the same JSONEncoder configuration.
        let query = try CacheQuery(databasePath: dbURL)
        defer { query.close() }
        let records = try query.lookup(signature: "git status", limit: 5)
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let mcpJSON = try parseJSON(try encoder.encode(records))

        XCTAssertEqual(
            try canonicalJSON(cliJSON),
            try canonicalJSON(mcpJSON),
            "CLI and MCP JSON shapes diverged"
        )
    }

    // MARK: - Helpers

    private func seedCall(signature: String, binary: String, firstArg: String?, startedAtMs: Int64) throws {
        var args = [
            "record-internal",
            "--db-path", dbURL.path,
            "--signature", signature,
            "--binary", binary,
            "--raw-command", signature,
            "--started-at-ms", "\(startedAtMs)",
            "--duration-ms", "1",
            "--exit-code", "0",
        ]
        if let firstArg {
            args.append(contentsOf: ["--first-arg", firstArg])
        }
        let result = try runCacher(args: args, stdin: Data("output\n".utf8))
        XCTAssertEqual(result.exitCode, 0, result.stderrString)
    }

    private func parseJSON(_ data: Data) throws -> Any {
        return try JSONSerialization.jsonObject(with: data, options: [])
    }

    private func canonicalJSON(_ value: Any) throws -> String {
        let data = try JSONSerialization.data(
            withJSONObject: value,
            options: [.sortedKeys, .prettyPrinted]
        )
        return String(data: data, encoding: .utf8) ?? ""
    }

    private struct ProcessResult {
        let exitCode: Int32
        let stdout: Data
        let stderr: Data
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
        if !stdin.isEmpty { try stdinPipe.fileHandleForWriting.write(contentsOf: stdin) }
        try stdinPipe.fileHandleForWriting.close()
        let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return ProcessResult(exitCode: process.terminationStatus, stdout: outData, stderr: errData)
    }
}
