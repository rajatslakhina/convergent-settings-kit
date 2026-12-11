#!/usr/bin/env python3
"""Mutation check: break the library one load-bearing line at a time and require the test suite
to fail for every mutant. Run from the package root: python3 scripts/mutation-test.py

Each mutant is applied to a scratch copy of the package, so the working tree is never modified.
Exit status is non-zero if any mutant survives (the tests still pass against broken code).
"""
import os
import shutil
import subprocess
import sys
import tempfile

SRC = "Sources/ConvergentSettings/"

# (file, exact original text, replacement, what the mutant breaks)
MUTANTS = [
    ("Lattices.swift", "return other.value > value ? other : self", "return self",
     "register tie-break is no longer symmetric"),
    ("Lattices.swift", "Tally(increments: max(left.increments, right.increments),", "Tally(increments: left.increments,",
     "counter merge drops the other side's increments"),
    ("Lattices.swift", "return added > removed", "return added < removed",
     "set membership inverted"),
    ("Lattices.swift", "case let (left?, right?): return max(left, right)", "case let (left?, _?): return left",
     "set marks keep the left timestamp"),
    ("SettingsState.swift", "default: return other.kind > kind ? other : self", "default: return self",
     "kind conflicts resolved in favour of the receiver"),
    ("Clock.swift", "        } else if counter < .max {\n            counter += 1\n",
     "        } else if counter < .max {\n",
     "clock repeats timestamps within a millisecond"),
    ("Clock.swift", "            wallMillis = remote.wallMillis\n            counter = remote.counter\n", "",
     "clock ignores observed timestamps"),
    ("SettingsSyncEngine.swift", "$0.node != candidate.node && $0.state.dominates(candidate.state)",
     "$0.node != candidate.node", "retires stale shards that are not dominated"),
    ("SettingsSyncEngine.swift", "let live = shards.filter { $0.node == owner || !isStale($0) }",
     "let live = shards", "accepts a stale shard as dominator"),
    ("SettingsSyncEngine.swift", "guard projectedBytes <= policy.quota.usableBytes else",
     "guard projectedBytes <= Int.max else", "byte quota not enforced"),
    ("SettingsSyncEngine.swift", "guard projectedKeys <= policy.quota.maxKeys else",
     "guard projectedKeys <= Int.max else", "key limit not enforced"),
    ("SettingsSyncEngine.swift", "        state = state.joined(with: remote)\n", "        state = remote\n",
     "pull replaces local state instead of joining"),
    ("SettingsSyncEngine.swift", "if let cloudOwnState { return cloudOwnState != state }",
     "if cloudOwnState != nil { return false }", "push never rewrites after the first write"),
    ("SettingsSyncEngine.swift", "                await store.removeValue(forKey: ownKey)\n                return .withdrawnAfterAccountChange",
     "                return .withdrawnAfterAccountChange", "in-flight write is not withdrawn on account change"),
    ("SettingsSyncEngine.swift", "guard generation == startGeneration else { return Self.abandonedReport }", "",
     "pull merges what it read from the previous account"),
    ("SettingsSyncEngine.swift", "guard !writeInFlight else { return .coalesced }", "",
     "writes are no longer serialised"),
    ("SettingsSyncEngine.swift", "                      old.value != new.value {", "                      true {",
     "overrides reported even when the value did not change"),
    ("SettingsSyncEngine.swift", "wall > threshold ? .clockSkew", "wall > now ? .clockSkew",
     "skew tolerance ignored"),
    ("ShardCodec.swift", "node(forKey: key) == envelope.node else { return .corrupt }", "true else { return .corrupt }",
     "a shard may claim another node's identity"),
    ("ShardCodec.swift", "guard probe.formatVersion <= currentFormatVersion else", "guard true else",
     "newer formats are decoded as if current"),
    ("ShardStore.swift", "        if online {\n            for write in state.pending {",
     "        if false {\n            for write in state.pending {",
     "simulator: coming online does not flush queued writes"),
]


def run_tests(root: str) -> bool:
    result = subprocess.run(["swift", "test"], cwd=root, capture_output=True, text=True)
    return result.returncode == 0


def main() -> int:
    here = os.getcwd()
    survivors = []
    with tempfile.TemporaryDirectory() as scratch:
        root = os.path.join(scratch, "pkg")
        shutil.copytree(here, root, ignore=shutil.ignore_patterns(".build", ".git", ".swiftpm"))
        if not run_tests(root):
            print("baseline tests fail; fix them before mutating")
            return 2
        for index, (name, original, replacement, meaning) in enumerate(MUTANTS, start=1):
            path = os.path.join(root, SRC, name)
            with open(path) as handle:
                source = handle.read()
            if source.count(original) != 1:
                print(f"[{index:02d}] SETUP ERROR: pattern not found exactly once in {name}: {meaning}")
                survivors.append(meaning)
                continue
            with open(path, "w") as handle:
                handle.write(source.replace(original, replacement))
            killed = not run_tests(root)
            with open(path, "w") as handle:
                handle.write(source)
            print(f"[{index:02d}] {'killed  ' if killed else 'SURVIVED'} {meaning}")
            if not killed:
                survivors.append(meaning)
    print(f"\n{len(MUTANTS) - len(survivors)} of {len(MUTANTS)} mutants killed")
    return 1 if survivors else 0


if __name__ == "__main__":
    sys.exit(main())
