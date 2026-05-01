#!/usr/bin/env python3
"""
analyze_calls.py — Scan Claude Code transcripts to find hot/slow shell commands.

Reads ~/.claude/projects/*.jsonl and reports which Bash commands are called
most frequently and which take the longest cumulative time.

Usage:
    python3 analyze_calls.py                    # default: ~/.claude/projects
    python3 analyze_calls.py --project <path>   # specific project dir
    python3 analyze_calls.py --top 20           # show top N (default 10)
"""

from __future__ import annotations

import argparse
import json
from collections import defaultdict
from dataclasses import dataclass, field
from pathlib import Path


CLAUDE_PROJECTS = Path.home() / ".claude" / "projects"


@dataclass
class CallStats:
    signature: str
    count: int = 0
    total_ms: int = 0
    samples: list[str] = field(default_factory=list)  # up to 3 example commands

    @property
    def avg_ms(self) -> float:
        return self.total_ms / self.count if self.count else 0


def iter_bash_calls(jsonl_path: Path):
    """Yield (command, duration_ms) tuples for every Bash tool_use in this transcript."""
    pending: dict[str, str] = {}  # tool_use_id → command
    pending_start: dict[str, int] = {}  # tool_use_id → epoch ms (if available)

    with jsonl_path.open() as f:
        for line in f:
            try:
                msg = json.loads(line)
            except json.JSONDecodeError:
                continue

            content = msg.get("message", {}).get("content", [])
            if not isinstance(content, list):
                continue

            for block in content:
                if not isinstance(block, dict):
                    continue
                btype = block.get("type")

                if btype == "tool_use" and block.get("name") == "Bash":
                    cmd = block.get("input", {}).get("command", "")
                    if cmd:
                        pending[block["id"]] = cmd

                elif btype == "tool_result":
                    use_id = block.get("tool_use_id")
                    if use_id in pending:
                        cmd = pending.pop(use_id)
                        # NOTE: duration_ms isn't always present in transcripts.
                        # This is a coarse proxy — refine later.
                        duration = block.get("duration_ms", 0) or 0
                        yield cmd, duration


def fingerprint(command: str) -> str:
    """
    Group equivalent-but-not-identical commands together for stats.

    TODO(you): This is the most important design decision in the analyzer.
    See the docstring below for the trade-off, then pick a strategy.
    """
    # ────────────────────────────────────────────────────────────────────
    # DESIGN DECISION — user contribution needed here.
    #
    # Goal: collapse "git status", "git status -s", "git status --porcelain"
    # into one bucket so we can see "git status is called 47 times in this
    # project". But don't collapse "git status" with "git log" — those are
    # different problems with different cacheability.
    #
    # Strategies to consider:
    #
    #   A) Just the binary name:        "git status -s" → "git"
    #      → too broad: lumps git status with git log (bad)
    #
    #   B) Binary + first arg:          "git status -s" → "git status"
    #      → middle ground: works for git/gh/system_profiler/osascript
    #      → fails for: "find . -name foo" → "find ." (path is meaningless)
    #
    #   C) First two tokens, dropping leading paths/redirects/env:
    #      "VAR=1 /usr/bin/git status" → "git status"
    #
    #   D) Per-binary custom regex (config-driven)
    #
    # 5–10 lines max. Pick (B) or (C) to start; we can tune later.
    # ────────────────────────────────────────────────────────────────────
    raise NotImplementedError(
        "Define a fingerprint strategy — see DESIGN DECISION block above"
    )


def aggregate(project_dir: Path) -> dict[str, CallStats]:
    stats: dict[str, CallStats] = defaultdict(lambda: CallStats(signature=""))
    for jsonl in project_dir.glob("*.jsonl"):
        for cmd, ms in iter_bash_calls(jsonl):
            sig = fingerprint(cmd)
            entry = stats[sig]
            if not entry.signature:
                entry.signature = sig
            entry.count += 1
            entry.total_ms += ms
            if len(entry.samples) < 3:
                entry.samples.append(cmd)
    return stats


def report(stats: dict[str, CallStats], top: int) -> None:
    by_count = sorted(stats.values(), key=lambda s: s.count, reverse=True)[:top]
    by_time = sorted(stats.values(), key=lambda s: s.total_ms, reverse=True)[:top]

    print(f"\n=== Top {top} by call count ===")
    print(f"{'count':>6}  {'total_ms':>10}  {'avg_ms':>8}  signature")
    for s in by_count:
        print(f"{s.count:>6}  {s.total_ms:>10}  {s.avg_ms:>8.0f}  {s.signature}")

    print(f"\n=== Top {top} by cumulative time ===")
    print(f"{'count':>6}  {'total_ms':>10}  {'avg_ms':>8}  signature")
    for s in by_time:
        print(f"{s.count:>6}  {s.total_ms:>10}  {s.avg_ms:>8.0f}  {s.signature}")


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    p.add_argument("--project", type=Path, default=CLAUDE_PROJECTS,
                   help="Path to projects dir or single project subdir")
    p.add_argument("--top", type=int, default=10, help="Top N to report")
    args = p.parse_args()

    if not args.project.exists():
        raise SystemExit(f"Path does not exist: {args.project}")

    # If pointed at the projects root, walk all subdirs
    targets = [args.project] if any(args.project.glob("*.jsonl")) else \
              [d for d in args.project.iterdir() if d.is_dir()]

    combined: dict[str, CallStats] = defaultdict(lambda: CallStats(signature=""))
    for t in targets:
        for sig, s in aggregate(t).items():
            c = combined[sig]
            if not c.signature:
                c.signature = sig
            c.count += s.count
            c.total_ms += s.total_ms
            for sample in s.samples:
                if sample not in c.samples and len(c.samples) < 3:
                    c.samples.append(sample)

    report(combined, args.top)


if __name__ == "__main__":
    main()
