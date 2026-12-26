import AgentCacherCore
import Foundation
import CheMCPKit

/// Pure functions that produce the JSON text returned to MCP clients. Kept
/// independent of the Server actor / transport so the same encoding can be
/// driven directly from facade-parity tests against the CLI's `--json` output.
public enum MCPCacheTools {

    public static func makeJSONEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    public static func lookup(query: CacheQuery, signature: String, limit: Int) throws -> String {
        let records = try query.lookup(signature: signature, limit: limit)
        return try jsonString(records)
    }

    public static func fetch(query: CacheQuery, callId: Int64) throws -> String {
        guard let output = try query.fetch(callId: callId) else {
            return try jsonString(EmptyOutput(callId: callId))
        }
        return try jsonString(FetchedWire(
            sha256: output.sha256,
            byteSize: output.byteSize,
            bytesBase64: output.bytes.base64EncodedString()
        ))
    }

    public static func recent(query: CacheQuery, binary: String?, windowSeconds: Int) throws -> String {
        let records = try query.recent(binary: binary, windowSeconds: windowSeconds)
        return try jsonString(records)
    }

    public static func diff(query: CacheQuery, callA: Int64, callB: Int64) throws -> String {
        return try query.diff(callA: callA, callB: callB)
    }

    // MARK: - Tool descriptors

    /// One-line per-tool descriptions; the longer guidance lives in the README.
    /// The text intentionally points agents to look up before invoking the
    /// underlying command, framing Mode B explicit-lookup as the protocol.
    public static let toolDescriptors: [Tool] = [
        Tool(
            name: "cache.lookup",
            description: "Before invoking a shell command, call this with the command's fingerprint signature (e.g. \"git status\") to see the most recent N executions and their output hashes. Use the returned timestamps to decide whether the cached output is fresh enough to reuse via cache.fetch instead of re-running.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "signature": .object(["type": .string("string"), "description": .string("Fingerprint signature, e.g. 'git status'.")]),
                    "limit": .object(["type": .string("integer"), "description": .string("Max records to return."), "default": .int(10)]),
                ]),
                "required": .array([.string("signature")]),
            ])
        ),
        Tool(
            name: "cache.fetch",
            description: "Retrieve the captured output bytes for a specific call ROWID. Returns the bytes as base64. Combine with cache.lookup to identify which cached call to reuse instead of re-running the underlying command.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "call_id": .object(["type": .string("integer"), "description": .string("ROWID returned by cache.lookup.")]),
                ]),
                "required": .array([.string("call_id")]),
            ])
        ),
        Tool(
            name: "cache.recent",
            description: "List calls within a recent time window, optionally filtered by binary name. Useful for surveying what the agent has already run in this session before deciding whether to repeat work.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "binary": .object(["type": .string("string"), "description": .string("Optional binary name filter, e.g. 'gh'.")]),
                    "window_seconds": .object(["type": .string("integer"), "description": .string("Time window in seconds."), "default": .int(3600)]),
                ]),
            ])
        ),
        Tool(
            name: "cache.diff",
            description: "Unified diff between two cached calls' outputs. Empty string when both outputs share the same SHA256. Use after cache.lookup returns multiple recent calls to see what changed before deciding whether to re-run.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "call_a": .object(["type": .string("integer")]),
                    "call_b": .object(["type": .string("integer")]),
                ]),
                "required": .array([.string("call_a"), .string("call_b")]),
            ])
        ),
    ]

    // MARK: - Wire types

    private struct FetchedWire: Encodable {
        let sha256: String
        let byteSize: Int
        let bytesBase64: String
    }

    private struct EmptyOutput: Encodable {
        let callId: Int64
        let recorded: Bool = false
    }

    private static func jsonString<T: Encodable>(_ value: T) throws -> String {
        let data = try makeJSONEncoder().encode(value)
        return String(data: data, encoding: .utf8) ?? ""
    }
}
