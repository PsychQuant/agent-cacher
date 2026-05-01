import Foundation

/// Result of parsing a shell command into a stable cache fingerprint.
///
/// The fingerprint deliberately discards everything past the first argument
/// (and any env-var or path prefix on the binary) so that semantically-equivalent
/// invocations cluster onto the same cache key, e.g. `git status` and
/// `git status -s` both map to signature `"git status"`.
public struct Fingerprint: Sendable, Equatable {
    /// Canonical signature string, e.g. `"git status"` or `"ls"`.
    public let signature: String
    /// Binary name with any path prefix stripped, e.g. `"git"`.
    public let binary: String
    /// First positional argument after the binary (if any), e.g. `"status"`.
    /// Nil when the command is just a bare binary like `"ls"`.
    public let firstArg: String?

    public init(signature: String, binary: String, firstArg: String?) {
        self.signature = signature
        self.binary = binary
        self.firstArg = firstArg
    }
}

/// Errors thrown by ``FingerprintParser``.
public enum FingerprintError: Error, Equatable {
    /// The command was empty (or contained only whitespace / env-var assignments).
    case empty
}

/// Pure parser that turns a raw command string into a ``Fingerprint``.
///
/// ## Strategy
/// 1. Strip a leading run of `KEY=value` env-var assignments (POSIX-style).
/// 2. Tokenize the remainder on any whitespace (runs collapse).
/// 3. Strip the directory prefix from the binary token (`/usr/bin/git` → `git`).
/// 4. Take at most the first two tokens: `binary` and `firstArg`.
/// 5. Compose `signature` as `"<binary>"` or `"<binary> <firstArg>"`.
///
/// ## Non-goals
/// - No shell parsing: quoting, variable expansion, redirections, and pipes
///   are NOT honored. `parse("git commit -m 'fix: x'")` will see `'fix:` as a
///   token. Acceptable trade-off: callers feed us already-resolved commands.
/// - Path treated as arg: `find . -name foo` becomes signature `"find ."`.
///   Documented limitation in the design doc.
public enum FingerprintParser {

    public static func parse(_ command: String) throws -> Fingerprint {
        let tokens = tokenize(command)
        let withoutEnv = stripEnvPrefix(tokens)
        guard let rawBinary = withoutEnv.first else {
            throw FingerprintError.empty
        }

        let binary = stripPath(rawBinary)
        // Defensive: a token like "/" would strip to "" — treat as empty input.
        guard !binary.isEmpty else {
            throw FingerprintError.empty
        }

        let firstArg = withoutEnv.dropFirst().first
        let signature = firstArg.map { "\(binary) \($0)" } ?? binary

        return Fingerprint(
            signature: signature,
            binary: binary,
            firstArg: firstArg
        )
    }

    // MARK: - Internals

    /// Split on any unicode whitespace; runs collapse, leading/trailing ignored.
    private static func tokenize(_ command: String) -> [String] {
        command.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }

    /// Drop a leading run of `KEY=value` tokens. Stops at the first non-env token.
    /// `KEY` must match `[A-Za-z_][A-Za-z0-9_]*` and be followed by `=`.
    private static func stripEnvPrefix(_ tokens: [String]) -> ArraySlice<String> {
        var idx = 0
        while idx < tokens.count, isEnvAssignment(tokens[idx]) {
            idx += 1
        }
        return tokens[idx...]
    }

    private static func isEnvAssignment(_ token: String) -> Bool {
        guard let eqIdx = token.firstIndex(of: "=") else { return false }
        let key = token[..<eqIdx]
        guard let first = key.first else { return false }
        guard first.isLetter || first == "_" else { return false }
        for ch in key.dropFirst() {
            guard ch.isLetter || ch.isNumber || ch == "_" else { return false }
        }
        return true
    }

    /// Strip directory prefix from a binary token. Returns the last path component.
    /// `/usr/bin/git` → `git`; `git` → `git`; `./build.sh` → `build.sh`.
    private static func stripPath(_ token: String) -> String {
        guard token.contains("/") else { return token }
        return (token as NSString).lastPathComponent
    }
}
