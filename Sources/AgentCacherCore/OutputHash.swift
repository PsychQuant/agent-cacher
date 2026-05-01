import Foundation
import CryptoKit

/// One recorded output: its content-addressed identity and where the bytes live.
public struct StoredOutput: Sendable, Equatable {
    public let sha256: String       // lowercase hex
    public let byteSize: Int
    public let storage: Storage

    public enum Storage: Sendable, Equatable {
        case inline(Data)           // ≤ spillThreshold
        case spilled(URL)           // > spillThreshold; absolute path under <cacheDir>/blobs/
    }

    public init(sha256: String, byteSize: Int, storage: Storage) {
        self.sha256 = sha256
        self.byteSize = byteSize
        self.storage = storage
    }
}

public enum OutputHashError: Error, Equatable {
    case spillWriteFailed(path: String, message: String)
    case sizeMismatch(sha256: String, existingSize: Int, newSize: Int)
}

/// Computes SHA256 digests, decides inline vs spill, and writes spilled blobs
/// with restrictive permissions. Cross-checks for collision-with-different-size
/// (caller-supplied existing record vs new candidate) live in `validateMatch`.
public enum OutputHasher {

    /// 1 MiB. Output `byteSize` ≤ this stays inline; > this spills to disk.
    public static let spillThreshold: Int = 1024 * 1024

    /// Compute SHA256, decide inline vs spill, and on spill write
    /// `<cacheDir>/blobs/<sha256>` with mode 0600. Idempotent: a second call
    /// with identical bytes overwrites the file with the same content.
    public static func describe(bytes: Data, cacheDir: URL) throws -> StoredOutput {
        let digest = SHA256.hash(data: bytes)
        let sha256 = digest.map { String(format: "%02x", $0) }.joined()
        let byteSize = bytes.count

        if byteSize <= spillThreshold {
            return StoredOutput(sha256: sha256, byteSize: byteSize, storage: .inline(bytes))
        }

        let blobsDir = cacheDir.appendingPathComponent("blobs", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: blobsDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw OutputHashError.spillWriteFailed(
                path: blobsDir.path,
                message: "create blobs dir: \(error.localizedDescription)"
            )
        }

        let blobURL = blobsDir.appendingPathComponent(sha256)
        let created = FileManager.default.createFile(
            atPath: blobURL.path,
            contents: bytes,
            attributes: [.posixPermissions: 0o600]
        )
        guard created else {
            throw OutputHashError.spillWriteFailed(
                path: blobURL.path,
                message: "createFile returned false"
            )
        }

        return StoredOutput(sha256: sha256, byteSize: byteSize, storage: .spilled(blobURL))
    }

    /// Cross-check between a stored output and a new candidate. Throws
    /// `.sizeMismatch` only when sha256 matches but byte_size differs —
    /// the genuine "hash collision" case. Different hashes are not this
    /// function's concern; the caller branches on hash equality first.
    public static func validateMatch(
        existingSha256: String,
        existingSize: Int,
        newSha256: String,
        newSize: Int
    ) throws {
        guard existingSha256 == newSha256 else { return }
        if existingSize != newSize {
            throw OutputHashError.sizeMismatch(
                sha256: existingSha256,
                existingSize: existingSize,
                newSize: newSize
            )
        }
    }
}
