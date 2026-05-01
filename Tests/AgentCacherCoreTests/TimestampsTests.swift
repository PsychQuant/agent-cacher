import XCTest
@testable import AgentCacherCore

final class TimestampsTests: XCTestCase {

    // Spec example: 1746080647000 ms → 2025-05-01T06:24:07Z
    func testSpecExampleConversion() {
        XCTAssertEqual(
            Timestamps.iso8601UTC(epochMs: 1_746_080_647_000),
            "2025-05-01T06:24:07Z"
        )
    }

    func testEpochZero() {
        XCTAssertEqual(
            Timestamps.iso8601UTC(epochMs: 0),
            "1970-01-01T00:00:00Z"
        )
    }

    func testTruncatesSubsecondMillis() {
        // 1 second + 999 ms → still :01 with second precision
        XCTAssertEqual(
            Timestamps.iso8601UTC(epochMs: 1_999),
            "1970-01-01T00:00:01Z"
        )
    }

    func testRoundtripStability() {
        // Same input always produces the same output (formatter is pure).
        let ms: Int64 = 1_700_000_000_000
        let a = Timestamps.iso8601UTC(epochMs: ms)
        let b = Timestamps.iso8601UTC(epochMs: ms)
        XCTAssertEqual(a, b)
    }
}
