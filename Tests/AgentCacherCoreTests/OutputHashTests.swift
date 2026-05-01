import XCTest
import CryptoKit
@testable import AgentCacherCore

final class OutputHashTests: XCTestCase {

    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-cacher-output-hash-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - Helpers

    private func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func blobsDir() -> URL {
        tempDir.appendingPathComponent("blobs", isDirectory: true)
    }

    // MARK: - Inline path

    func testDescribe8KiBStaysInline() throws {
        let bytes = Data(repeating: 0x42, count: 8 * 1024)
        let stored = try OutputHasher.describe(bytes: bytes, cacheDir: tempDir)

        XCTAssertEqual(stored.byteSize, 8192)
        XCTAssertEqual(stored.sha256, sha256Hex(bytes))
        XCTAssertEqual(stored.sha256, stored.sha256.lowercased(), "sha256 must be lowercase hex")

        switch stored.storage {
        case .inline(let inline):
            XCTAssertEqual(inline, bytes)
        case .spilled:
            XCTFail("8 KiB must remain inline; got spilled")
        }

        // No file should have been written under blobs/
        let blobs = blobsDir()
        if FileManager.default.fileExists(atPath: blobs.path) {
            let contents = try FileManager.default.contentsOfDirectory(at: blobs, includingPropertiesForKeys: nil)
            XCTAssertTrue(contents.isEmpty, "no blobs should be written for inline output; got \(contents)")
        }
    }

    func testDescribeExactly1MiBStaysInline() throws {
        let bytes = Data(repeating: 0x37, count: 1024 * 1024) // exactly 1 MiB
        let stored = try OutputHasher.describe(bytes: bytes, cacheDir: tempDir)

        XCTAssertEqual(stored.byteSize, 1024 * 1024)
        XCTAssertEqual(stored.sha256, sha256Hex(bytes))

        switch stored.storage {
        case .inline(let inline):
            XCTAssertEqual(inline.count, 1024 * 1024)
            XCTAssertEqual(inline, bytes)
        case .spilled:
            XCTFail("exactly 1 MiB must remain inline (boundary check)")
        }
    }

    // MARK: - Spill path

    func testDescribe1MiBPlusOneSpillsToFile() throws {
        let bytes = Data(repeating: 0x41, count: 1_048_577) // 1 MiB + 1
        let stored = try OutputHasher.describe(bytes: bytes, cacheDir: tempDir)

        XCTAssertEqual(stored.byteSize, 1_048_577)
        let expectedSha = sha256Hex(bytes)
        XCTAssertEqual(stored.sha256, expectedSha)

        switch stored.storage {
        case .inline:
            XCTFail("1 MiB + 1 must spill")
        case .spilled(let url):
            let expectedURL = blobsDir().appendingPathComponent(expectedSha)
            XCTAssertEqual(url.path, expectedURL.path)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            let onDisk = try Data(contentsOf: url)
            XCTAssertEqual(onDisk, bytes)
            XCTAssertEqual(onDisk.count, 1_048_577)

            // Permissions check: 0600
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            if let posix = attrs[.posixPermissions] as? NSNumber {
                XCTAssertEqual(posix.int16Value & 0o777, 0o600, "spilled blob must be 0600")
            } else {
                XCTFail("missing posix permissions on spilled blob")
            }
        }
    }

    func testDescribeTwoDifferentInputsProduceDifferentHashes() throws {
        let bytesA = Data(repeating: 0xAA, count: 16)
        let bytesB = Data(repeating: 0xBB, count: 16)

        let storedA = try OutputHasher.describe(bytes: bytesA, cacheDir: tempDir)
        let storedB = try OutputHasher.describe(bytes: bytesB, cacheDir: tempDir)

        XCTAssertNotEqual(storedA.sha256, storedB.sha256)
        XCTAssertEqual(storedA.byteSize, 16)
        XCTAssertEqual(storedB.byteSize, 16)
    }

    func testDescribeSameInputTwiceIsIdempotent() throws {
        // Use a spill-sized input so the second call hits the existing-file branch.
        let bytes = Data(repeating: 0x5A, count: 2 * 1024 * 1024) // 2 MiB

        let first = try OutputHasher.describe(bytes: bytes, cacheDir: tempDir)
        let second = try OutputHasher.describe(bytes: bytes, cacheDir: tempDir)

        XCTAssertEqual(first.sha256, second.sha256)
        XCTAssertEqual(first.byteSize, second.byteSize)

        switch (first.storage, second.storage) {
        case (.spilled(let urlA), .spilled(let urlB)):
            XCTAssertEqual(urlA.path, urlB.path)
            let onDisk = try Data(contentsOf: urlB)
            XCTAssertEqual(onDisk, bytes)
        default:
            XCTFail("both calls must spill")
        }
    }

    func testDescribeAutoCreatesBlobsDir() throws {
        // Pre-condition: blobs/ does not exist
        XCTAssertFalse(FileManager.default.fileExists(atPath: blobsDir().path))

        let bytes = Data(repeating: 0x11, count: 1_048_577)
        let stored = try OutputHasher.describe(bytes: bytes, cacheDir: tempDir)

        switch stored.storage {
        case .spilled:
            XCTAssertTrue(FileManager.default.fileExists(atPath: blobsDir().path))
            var isDir: ObjCBool = false
            _ = FileManager.default.fileExists(atPath: blobsDir().path, isDirectory: &isDir)
            XCTAssertTrue(isDir.boolValue, "blobs path must be a directory")
        case .inline:
            XCTFail("expected spill")
        }
    }

    // MARK: - validateMatch

    func testValidateMatchSameShaSameSizeNoThrow() throws {
        try OutputHasher.validateMatch(
            existingSha256: "abc123",
            existingSize: 100,
            newSha256: "abc123",
            newSize: 100
        )
    }

    func testValidateMatchSameShaDifferentSizeThrows() {
        do {
            try OutputHasher.validateMatch(
                existingSha256: "abc123",
                existingSize: 100,
                newSha256: "abc123",
                newSize: 200
            )
            XCTFail("expected sizeMismatch")
        } catch let OutputHashError.sizeMismatch(sha256, existingSize, newSize) {
            XCTAssertEqual(sha256, "abc123")
            XCTAssertEqual(existingSize, 100)
            XCTAssertEqual(newSize, 200)
        } catch {
            XCTFail("expected OutputHashError.sizeMismatch, got \(error)")
        }
    }

    func testValidateMatchDifferentShaNoThrow() throws {
        // Different hashes are not validateMatch's concern — caller should branch on hash equality.
        try OutputHasher.validateMatch(
            existingSha256: "abc123",
            existingSize: 100,
            newSha256: "def456",
            newSize: 200
        )
    }
}
