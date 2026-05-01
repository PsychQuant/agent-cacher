import AgentCacherCore
import ArgumentParser
import Foundation

@main
struct CacherCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "cacher",
        abstract: "Explicit cache layer for AI agent shell calls.",
        version: AgentCacherCore.version,
        subcommands: [
            RecordInternal.self,
            Lookup.self,
            Fetch.self,
            Recent.self,
            DiffCommand.self,
        ]
    )
}

// MARK: - Shared options

struct DBOptions: ParsableArguments {
    @Option(name: .customLong("db-path"),
            help: "Path to the cache.db file. Defaults to <Application Support>/agent-cacher/cache.db")
    var dbPath: String = defaultDatabasePath()

    var dbURL: URL { URL(fileURLWithPath: dbPath) }
    var cacheDir: URL { dbURL.deletingLastPathComponent() }
}

private func defaultDatabasePath() -> String {
    let base = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)
        .first ?? URL(fileURLWithPath: NSHomeDirectory())
    return base.appendingPathComponent("agent-cacher/cache.db").path
}

private func ensureCacheDirExists(_ url: URL) throws {
    try FileManager.default.createDirectory(
        at: url, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
    )
}

private func makeJSONEncoder() -> JSONEncoder {
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return encoder
}

// MARK: - record-internal

struct RecordInternal: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "record-internal",
        abstract: "Internal entry point used by wrappers to record one call. Reads output bytes from stdin."
    )

    @OptionGroup var db: DBOptions

    @Option var signature: String
    @Option var binary: String
    @Option(name: .customLong("first-arg")) var firstArg: String?
    @Option(name: .customLong("raw-command")) var rawCommand: String
    @Option(name: .customLong("started-at-ms")) var startedAtMs: Int64
    @Option(name: .customLong("duration-ms")) var durationMs: Int
    @Option(name: .customLong("exit-code")) var exitCode: Int32
    @Option var cwd: String?
    @Option(name: .customLong("env-hash")) var envHash: String?

    func run() throws {
        try ensureCacheDirExists(db.cacheDir)
        let database = try CacheDatabase(path: db.dbURL)
        defer { database.close() }
        let store = CacheStore(database: database, cacheDir: db.cacheDir)

        let callId = try store.recordCall(
            signature: signature, binary: binary, firstArg: firstArg,
            rawCommand: rawCommand, startedAtMs: startedAtMs,
            durationMs: durationMs, exitCode: exitCode,
            cwd: cwd, envHash: envHash
        )

        let bytes = FileHandle.standardInput.readDataToEndOfFile()
        if !bytes.isEmpty {
            _ = try store.recordOutput(callID: callId, bytes: bytes)
        }
        FileHandle.standardOutput.write(Data("\(callId)\n".utf8))
    }
}

// MARK: - lookup

struct Lookup: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "lookup",
        abstract: "Most recent N calls matching a fingerprint signature."
    )

    @OptionGroup var db: DBOptions

    @Argument(help: "Fingerprint signature, e.g. \"git status\".")
    var signature: String

    @Option(name: .shortAndLong) var limit: Int = 10
    @Flag(name: .long) var json: Bool = false

    func run() throws {
        let query = try CacheQuery(databasePath: db.dbURL)
        defer { query.close() }
        let records = try query.lookup(signature: signature, limit: limit)
        emitRecords(records, asJSON: json)
    }
}

// MARK: - fetch

struct Fetch: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "fetch",
        abstract: "Output bytes for a call. Defaults to raw stdout; --json wraps in base64."
    )

    @OptionGroup var db: DBOptions

    @Argument(help: "Call ROWID.")
    var callId: Int64

    @Flag(name: .long) var json: Bool = false

    func run() throws {
        let query = try CacheQuery(databasePath: db.dbURL)
        defer { query.close() }
        guard let output = try query.fetch(callId: callId) else {
            FileHandle.standardError.write(Data("call \(callId) has no recorded output\n".utf8))
            throw ExitCode(2)
        }

        if json {
            struct Wire: Encodable {
                let sha256: String
                let byteSize: Int
                let bytesBase64: String
            }
            let wire = Wire(
                sha256: output.sha256,
                byteSize: output.byteSize,
                bytesBase64: output.bytes.base64EncodedString()
            )
            let data = try makeJSONEncoder().encode(wire)
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data("\n".utf8))
        } else {
            FileHandle.standardOutput.write(output.bytes)
        }
    }
}

// MARK: - recent

struct Recent: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "recent",
        abstract: "Calls within a time window, optionally filtered by binary."
    )

    @OptionGroup var db: DBOptions

    @Option var binary: String?
    @Option(name: .customLong("window-seconds")) var windowSeconds: Int = 3600
    @Flag(name: .long) var json: Bool = false

    func run() throws {
        let query = try CacheQuery(databasePath: db.dbURL)
        defer { query.close() }
        let records = try query.recent(binary: binary, windowSeconds: windowSeconds)
        emitRecords(records, asJSON: json)
    }
}

// MARK: - diff

struct DiffCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "diff",
        abstract: "Unified diff between two calls' outputs. Empty when SHAs match."
    )

    @OptionGroup var db: DBOptions

    @Argument(help: "First call ROWID.")
    var callA: Int64

    @Argument(help: "Second call ROWID.")
    var callB: Int64

    func run() throws {
        let query = try CacheQuery(databasePath: db.dbURL)
        defer { query.close() }
        let result = try query.diff(callA: callA, callB: callB)
        FileHandle.standardOutput.write(Data(result.utf8))
    }
}

// MARK: - Output helpers

private func emitRecords(_ records: [CallRecord], asJSON: Bool) {
    if asJSON {
        do {
            let data = try makeJSONEncoder().encode(records)
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data("\n".utf8))
        } catch {
            FileHandle.standardError.write(Data("json encode failed: \(error)\n".utf8))
        }
    } else {
        for record in records {
            let line = "\(record.callId)\t\(record.startedAtIso)\t\(record.fingerprintSignature)\texit=\(record.exitCode)\tdur=\(record.durationMs)ms\toutput=\(record.outputSha256?.prefix(12) ?? "—")\n"
            FileHandle.standardOutput.write(Data(line.utf8))
        }
    }
}
