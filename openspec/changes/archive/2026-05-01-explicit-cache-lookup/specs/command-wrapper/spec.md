## ADDED Requirements

### Requirement: Wrapper always invokes underlying command

The system SHALL provide a wrapper template such that, on every invocation, the wrapper executes the underlying command exactly once. The wrapper SHALL NOT consult the cache before invocation. The wrapper SHALL NOT substitute cached output for the underlying command's output. The wrapper SHALL NOT short-circuit execution based on any cache state.

#### Scenario: Wrapper invocation always runs the real command

- **WHEN** the wrapper for `gh api repos/foo/bar` is invoked while the cache contains a recent matching call
- **THEN** the wrapper still executes `gh api repos/foo/bar` and returns its real output to the caller

### Requirement: Transparent passthrough of stdin, stdout, stderr, and exit code

The wrapper SHALL transparently forward stdin from the caller to the underlying command. The wrapper SHALL forward the underlying command's stdout to the caller's stdout and its stderr to the caller's stderr, byte-for-byte. The wrapper's own exit code SHALL equal the underlying command's exit code, including non-zero values, signal-induced exits (128 + signal), and 0.

#### Scenario: Stdin passed through

- **WHEN** the caller invokes the wrapper with input on stdin
- **THEN** the underlying command receives the same bytes on its stdin

#### Scenario: Exit code preserved on success

- **WHEN** the underlying command exits with code 0
- **THEN** the wrapper exits with code 0

#### Scenario: Exit code preserved on failure

- **WHEN** the underlying command exits with code 42
- **THEN** the wrapper exits with code 42

##### Example: passthrough across exit codes

| Underlying exit | Wrapper exit | Notes |
| --------------- | ------------ | ----- |
| 0 | 0 | success |
| 1 | 1 | generic failure |
| 42 | 42 | application-specific failure |
| 130 | 130 | SIGINT (128 + 2) |

### Requirement: Record call to cache store after invocation

After the underlying command completes (regardless of exit code), the wrapper SHALL record the call to the cache store. The recorded call SHALL include: the fingerprint signature, the raw command line as invoked, the wrapper's start timestamp, the duration in milliseconds, the underlying command's exit code, the current working directory, and an env hash. The recorded output SHALL be the bytes captured from the underlying command's stdout.

The wrapper SHALL invoke the cache store via the `cacher` CLI's internal `record-internal` subcommand rather than linking the Swift core directly, so that wrappers can be implemented as shell scripts.

#### Scenario: Successful command is recorded

- **WHEN** the wrapper invokes the underlying command and it exits with code 0 producing 1 KiB of stdout
- **THEN** after the wrapper returns, the cache store contains a new call row with `exit_code=0` and an output row with `byte_size=1024`

#### Scenario: Failed command is recorded

- **WHEN** the wrapper invokes the underlying command and it exits with code 1 producing some stdout
- **THEN** after the wrapper returns, the cache store contains a new call row with `exit_code=1` and the stdout output is recorded

### Requirement: Fail-open recording

If the cache store record operation fails for any reason (database locked beyond timeout, disk full, schema error, missing cacher CLI), the wrapper SHALL log a single warning line to its own stderr and SHALL exit with the underlying command's exit code unchanged. The wrapper SHALL NOT propagate cache errors to the caller's exit code, stdout, or stderr stream content from the underlying command.

#### Scenario: Cache write failure does not affect caller

- **WHEN** the underlying command exits with code 0 and the subsequent cache record operation fails
- **THEN** the wrapper exits with code 0, the caller's stdout contains exactly the underlying command's stdout, and the caller's stderr contains the underlying command's stderr followed by a single wrapper warning line distinguishable as wrapper-emitted

#### Scenario: Cache CLI missing does not affect caller

- **WHEN** the wrapper is invoked but the `cacher` CLI is not on `PATH`
- **THEN** the wrapper still executes the underlying command, forwards its output and exit code to the caller, and emits one warning line to stderr indicating the cacher CLI was not found
