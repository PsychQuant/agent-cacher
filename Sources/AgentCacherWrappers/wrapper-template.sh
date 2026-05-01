#!/bin/bash
# wrapper-template.sh — agent-cacher Mode B wrapper template.
#
# Contract (per openspec/specs/command-wrapper):
#   1. Always invoke the underlying command — never substitute cache.
#   2. Transparent passthrough of stdin / stdout / stderr / exit code.
#   3. Record the call to the cache store after invocation.
#   4. Fail-open: cache write failures emit one stderr warning but do NOT
#      change the caller's exit code or output bytes.
#
# Wrappers SHALL set these env vars before sourcing this template:
#
#   AGENT_CACHER_BIN          underlying executable, e.g. /usr/bin/gh
#   AGENT_CACHER_SIGNATURE    fingerprint signature, e.g. "gh api"
#   AGENT_CACHER_BINARY       binary name component, e.g. "gh"
#   AGENT_CACHER_FIRST_ARG    first arg component (optional), e.g. "api"
#
# Optional:
#   AGENT_CACHER_DB_PATH      override default DB location
#   AGENT_CACHER_CLI          override path to the `cacher` CLI (defaults to
#                             `cacher` on PATH)

set -u

cacher_cli="${AGENT_CACHER_CLI:-cacher}"
underlying="${AGENT_CACHER_BIN:?AGENT_CACHER_BIN must be set}"
signature="${AGENT_CACHER_SIGNATURE:?AGENT_CACHER_SIGNATURE must be set}"
binary_name="${AGENT_CACHER_BINARY:?AGENT_CACHER_BINARY must be set}"
first_arg="${AGENT_CACHER_FIRST_ARG-}"

tmp_stdout="$(mktemp -t agent-cacher.stdout.XXXXXX)"
trap 'rm -f "$tmp_stdout"' EXIT

started_ms="$(python3 -c 'import time; print(int(time.time()*1000))')"
started_epoch="$(date +%s)"

# Run the underlying command with full passthrough; tee stdout for both the
# caller and our own capture file. stderr is forwarded as-is, not captured.
"$underlying" "$@" < /dev/stdin > >(tee "$tmp_stdout") 2>&2
exit_code=$?

ended_ms="$(python3 -c 'import time; print(int(time.time()*1000))')"
duration_ms=$(( ended_ms - started_ms ))

# Compose record-internal args; note that --first-arg is omitted when empty
# (CacheStore stores NULL in that case, which differs from empty string).
record_args=(
  record-internal
  --signature "$signature"
  --binary "$binary_name"
  --raw-command "$underlying $*"
  --started-at-ms "$started_ms"
  --duration-ms "$duration_ms"
  --exit-code "$exit_code"
)
if [ -n "$first_arg" ]; then
  record_args+=(--first-arg "$first_arg")
fi
if [ -n "${AGENT_CACHER_DB_PATH-}" ]; then
  record_args+=(--db-path "$AGENT_CACHER_DB_PATH")
fi
record_args+=(--cwd "$PWD")

# Fail-open: log warning but never alter the caller's exit code.
if ! "$cacher_cli" "${record_args[@]}" < "$tmp_stdout" > /dev/null 2>>/tmp/agent-cacher-wrapper.log; then
  printf 'agent-cacher: warning: failed to record call (binary=%s, signature=%q)\n' \
    "$binary_name" "$signature" >&2
fi

exit "$exit_code"
