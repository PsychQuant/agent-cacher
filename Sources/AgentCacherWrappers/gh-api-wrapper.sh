#!/bin/bash
# gh-api-wrapper.sh — sample wrapper that records every `gh api …` call.
#
# Why `gh api`: zero special permissions required (unlike system_profiler
# which needs Full Disk Access), and the cost is high enough that caching
# pays off (each call hits GitHub's API, ~200–800ms round trip).
#
# Install:
#   1. Build the cacher CLI:  swift build -c release
#   2. Symlink:              ln -s "$PWD/.build/release/cacher" ~/bin/cacher
#   3. Install this wrapper as `gh` on a PATH dir that comes BEFORE the real
#      gh binary, e.g.:
#        cp gh-api-wrapper.sh ~/bin/gh && chmod +x ~/bin/gh
#   4. Verify:               which gh   # should print ~/bin/gh
#
# After install, every `gh api …` call is transparently recorded. The agent
# can then `cacher recent --binary gh --json` or use the MCP `cache.recent`
# tool to see the history before deciding whether to repeat the request.

set -u

real_gh="$(which -a gh 2>/dev/null | grep -v "$(realpath "$0")" | head -1)"
real_gh="${real_gh:-/opt/homebrew/bin/gh}"

# Only intercept `gh api …` — pass everything else straight through to the
# real gh so we don't perturb unrelated commands.
if [ "${1:-}" != "api" ]; then
  exec "$real_gh" "$@"
fi

# Mode B contract — invoke the template with gh-specific identity.
export AGENT_CACHER_BIN="$real_gh"
export AGENT_CACHER_SIGNATURE="gh api"
export AGENT_CACHER_BINARY="gh"
export AGENT_CACHER_FIRST_ARG="api"

template="$(dirname "$(realpath "$0")")/wrapper-template.sh"
exec bash "$template" "$@"
