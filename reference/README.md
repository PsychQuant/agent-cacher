# Reference implementations

External projects studied while designing `agent-cacher`. Not vendored, not dependencies — just **reading material**.

Each subdirectory is a shallow clone (`--depth 1`). To re-clone, see `scripts/setup-references.sh` (TODO).

## What's here

### `docker-apt-cacher-ng/` — Caching proxy pattern
- **Origin**: <https://github.com/sameersbn/docker-apt-cacher-ng> (238⭐)
- **Why it matters**: `apt-cacher-ng` is the canonical "intercept-and-cache" daemon for APT package downloads. Architectural twin to what we're building, just one layer up (network proxy vs CLI wrapper).
- **What to read**:
  - `Dockerfile` — minimal env setup
  - Look at how it advertises the cache to clients (env var? config file? transparent?) — informs our agent-discovery story
- **What to ignore**: The Docker-specific orchestration. We're not running a daemon.

### `Cacher/` — Clean cache API design
- **Origin**: <https://github.com/raulriera/Cacher> (171⭐)
- **Why it matters**: Tight Swift implementation of memory + disk cache with type-safe TTL. Read this for **API ergonomics**, not architecture.
- **What to read**:
  - `Sources/Cacher/Cacher.swift` — core API surface
  - How TTL is expressed (per-call vs per-cache?)
  - How it handles cache-miss vs cache-error
- **What to ignore**: Swift-specific generics if you don't read Swift. The patterns translate.

## Other patterns worth studying (not cloned here)

If you want a deeper dive into the "wrap a CLI and cache" pattern specifically:

- **`sccache`** (Mozilla, ~6k⭐) — caches compiler invocations. Most directly relevant to `agent-cacher`'s wrapper-per-command model.
- **`ccache`** (~2k⭐) — older C compiler cache; the OG of this design.

Both fingerprint the input (compiler args + source hash) to derive cache keys. Worth reading their key-derivation logic if/when we move beyond simple "hash of args" keys.

## House rule

Don't import or `cp` code from `reference/` into `agent-cacher/` source. Read, learn, then write your own — different licenses, different goals, different conventions.
