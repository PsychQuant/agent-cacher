import Foundation

/// Centralized formatting for the dual `<name>_iso` / `<name>_ms` shape
/// shared across CLI and MCP facades.
public enum Timestamps {

    /// Convert epoch milliseconds to an UTC ISO 8601 string with second
    /// precision and a trailing `Z`, e.g. `2025-05-01T06:24:07Z`.
    public static func iso8601UTC(epochMs: Int64) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(epochMs) / 1000.0)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let parts = calendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second],
            from: date
        )
        return String(
            format: "%04d-%02d-%02dT%02d:%02d:%02dZ",
            parts.year ?? 0, parts.month ?? 0, parts.day ?? 0,
            parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0
        )
    }
}
