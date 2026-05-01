import XCTest
@testable import AgentCacherCore

final class PlaceholderTests: XCTestCase {
    func testVersionExposed() {
        XCTAssertFalse(AgentCacherCore.version.isEmpty)
    }
}
