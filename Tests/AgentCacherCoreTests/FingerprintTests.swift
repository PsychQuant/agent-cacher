import XCTest
@testable import AgentCacherCore

final class FingerprintTests: XCTestCase {

    // MARK: - Common commands

    func testGitStatus() throws {
        let fp = try FingerprintParser.parse("git status")
        XCTAssertEqual(fp.binary, "git")
        XCTAssertEqual(fp.firstArg, "status")
        XCTAssertEqual(fp.signature, "git status")
    }

    func testGitStatusWithExtraFlags() throws {
        let fp = try FingerprintParser.parse("git status -s")
        XCTAssertEqual(fp.binary, "git")
        XCTAssertEqual(fp.firstArg, "status")
        XCTAssertEqual(fp.signature, "git status")
    }

    func testGhApi() throws {
        let fp = try FingerprintParser.parse("gh api repos/foo/bar")
        XCTAssertEqual(fp.binary, "gh")
        XCTAssertEqual(fp.firstArg, "api")
        XCTAssertEqual(fp.signature, "gh api")
    }

    func testSystemProfiler() throws {
        let fp = try FingerprintParser.parse("system_profiler SPFontsDataType")
        XCTAssertEqual(fp.binary, "system_profiler")
        XCTAssertEqual(fp.firstArg, "SPFontsDataType")
        XCTAssertEqual(fp.signature, "system_profiler SPFontsDataType")
    }

    func testFindDot() throws {
        let fp = try FingerprintParser.parse("find . -name foo")
        XCTAssertEqual(fp.binary, "find")
        XCTAssertEqual(fp.firstArg, ".")
        XCTAssertEqual(fp.signature, "find .")
    }

    // MARK: - Path stripping

    func testAbsolutePathToGit() throws {
        let fp = try FingerprintParser.parse("/usr/bin/git status")
        XCTAssertEqual(fp.binary, "git")
        XCTAssertEqual(fp.firstArg, "status")
        XCTAssertEqual(fp.signature, "git status")
    }

    func testHomebrewPathToGh() throws {
        let fp = try FingerprintParser.parse("/usr/local/bin/gh api repos/foo")
        XCTAssertEqual(fp.binary, "gh")
        XCTAssertEqual(fp.firstArg, "api")
        XCTAssertEqual(fp.signature, "gh api")
    }

    // MARK: - Env var stripping

    func testSingleEnvVarPrefix() throws {
        let fp = try FingerprintParser.parse("FOO=bar git status")
        XCTAssertEqual(fp.binary, "git")
        XCTAssertEqual(fp.firstArg, "status")
        XCTAssertEqual(fp.signature, "git status")
    }

    func testMultipleEnvVarsPlusPath() throws {
        let fp = try FingerprintParser.parse("FOO=bar BAZ=qux /opt/homebrew/bin/gh api")
        XCTAssertEqual(fp.binary, "gh")
        XCTAssertEqual(fp.firstArg, "api")
        XCTAssertEqual(fp.signature, "gh api")
    }

    // MARK: - No args

    func testNoArgs() throws {
        let fp = try FingerprintParser.parse("ls")
        XCTAssertEqual(fp.binary, "ls")
        XCTAssertNil(fp.firstArg)
        XCTAssertEqual(fp.signature, "ls")
    }

    // MARK: - Empty / whitespace / env-only

    func testEmptyStringThrows() {
        XCTAssertThrowsError(try FingerprintParser.parse("")) { error in
            XCTAssertEqual(error as? FingerprintError, .empty)
        }
    }

    func testAllWhitespaceThrows() {
        XCTAssertThrowsError(try FingerprintParser.parse("   ")) { error in
            XCTAssertEqual(error as? FingerprintError, .empty)
        }
    }

    func testEnvOnlyThrows() {
        XCTAssertThrowsError(try FingerprintParser.parse("FOO=bar")) { error in
            XCTAssertEqual(error as? FingerprintError, .empty)
        }
    }

    // MARK: - Tokenization edge cases (documented behavior)

    func testTabsAndMultipleSpacesCollapsed() throws {
        // Tokenize on any whitespace; runs of whitespace collapse.
        let fp = try FingerprintParser.parse("git\t\tstatus   -s")
        XCTAssertEqual(fp.binary, "git")
        XCTAssertEqual(fp.firstArg, "status")
        XCTAssertEqual(fp.signature, "git status")
    }

    func testLeadingAndTrailingWhitespace() throws {
        let fp = try FingerprintParser.parse("   git status  ")
        XCTAssertEqual(fp.binary, "git")
        XCTAssertEqual(fp.firstArg, "status")
    }

    func testRelativePathPreserved() throws {
        // Path stripping is via lastPathComponent — works for any path with "/".
        let fp = try FingerprintParser.parse("./scripts/build.sh --release")
        XCTAssertEqual(fp.binary, "build.sh")
        XCTAssertEqual(fp.firstArg, "--release")
    }
}
