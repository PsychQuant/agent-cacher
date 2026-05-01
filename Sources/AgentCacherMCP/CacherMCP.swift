import AgentCacherCore
import Foundation
import MCP

@main
struct CacherMCP {
    static func main() async throws {
        let dbPath = ProcessInfo.processInfo.environment["AGENT_CACHER_DB_PATH"]
            ?? defaultDatabasePath()
        let dbURL = URL(fileURLWithPath: dbPath)
        let cacheDir = dbURL.deletingLastPathComponent()

        try FileManager.default.createDirectory(
            at: cacheDir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        // Apply schema migration on startup so the readonly query connection
        // sees a usable database. Discard the writer connection immediately —
        // queries open their own readonly handle.
        let bootstrap = try CacheDatabase(path: dbURL)
        bootstrap.close()

        let server = Server(
            name: "agent-cacher",
            version: AgentCacherCore.version,
            capabilities: .init(tools: .init(listChanged: false))
        )

        // Tool registration
        await server.withMethodHandler(ListTools.self) { _ in
            return .init(tools: MCPCacheTools.toolDescriptors)
        }

        await server.withMethodHandler(CallTool.self) { params in
            do {
                let query = try CacheQuery(databasePath: dbURL)
                defer { query.close() }

                switch params.name {
                case "cache.lookup":
                    let signature = params.arguments?["signature"]?.stringValue ?? ""
                    let limit = params.arguments?["limit"]?.intValue ?? 10
                    let json = try MCPCacheTools.lookup(query: query, signature: signature, limit: limit)
                    return .init(content: [.text(json)], isError: false)

                case "cache.fetch":
                    let callId = Int64(params.arguments?["call_id"]?.intValue ?? 0)
                    let json = try MCPCacheTools.fetch(query: query, callId: callId)
                    return .init(content: [.text(json)], isError: false)

                case "cache.recent":
                    let binary = params.arguments?["binary"]?.stringValue
                    let windowSeconds = params.arguments?["window_seconds"]?.intValue ?? 3600
                    let json = try MCPCacheTools.recent(query: query, binary: binary, windowSeconds: windowSeconds)
                    return .init(content: [.text(json)], isError: false)

                case "cache.diff":
                    let callA = Int64(params.arguments?["call_a"]?.intValue ?? 0)
                    let callB = Int64(params.arguments?["call_b"]?.intValue ?? 0)
                    let result = try MCPCacheTools.diff(query: query, callA: callA, callB: callB)
                    return .init(content: [.text(result.isEmpty ? "(no diff — outputs are byte-identical)" : result)], isError: false)

                default:
                    return .init(content: [.text("unknown tool: \(params.name)")], isError: true)
                }
            } catch {
                return .init(content: [.text("error: \(error)")], isError: true)
            }
        }

        let transport = StdioTransport()
        try await server.start(transport: transport)
        await server.waitUntilCompleted()
    }
}

private func defaultDatabasePath() -> String {
    let base = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)
        .first ?? URL(fileURLWithPath: NSHomeDirectory())
    return base.appendingPathComponent("agent-cacher/cache.db").path
}
