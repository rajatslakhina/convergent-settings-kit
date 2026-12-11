#!/usr/bin/env python3
"""Mutation check: break the library one load-bearing change at a time and require the test suite
to fail for every mutant. Run from the package root: python3 scripts/mutation-test.py

Each mutant is applied to a scratch copy of the package, so the working tree is never modified.
Each mutant must compile; a mutant that does not compile is reported as a setup error, not
counted as killed. Exit status is non-zero if any mutant survives or fails to compile.
"""
import os
import shutil
import signal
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
    ("Lattices.swift",
     "if up >= down { return Int64(clamping: up - down) }\n        let deficit = down - up\n        return deficit >= UInt64(1) << 63 ? .min : -Int64(deficit)",
     "return Saturating.subtract(Int64(clamping: up), Int64(clamping: down))",
     "counter value clamps each direction before subtracting"),
    ("SettingsSyncEngine.swift",
     "let eventBaseline = wasLoaded ? before : before.joined(with: ownOnCloud?.state ?? .empty)",
     "let eventBaseline = wasLoaded ? before : before",
     "first pull after a relaunch compares against an empty baseline"),
    ("Lattices.swift", "case let (left?, right?): return max(left, right)", "case let (left?, _?): return left",
     "set marks keep the left timestamp"),
    ("SettingsState.swift", "default: return other.kind > kind ? other : self", "default: return self",
     "kind conflicts resolved in favour of the receiver"),
    ("Clock.swift", "        } else if counter < .max {\n            counter += 1\n",
     "        } else if counter < .max {\n",
     "clock repeats timestamps within a millisecond"),
    ("Clock.swift", "            wallMillis = remote.wallMillis\n            counter = remote.counter\n", "",
     "clock ignores observed timestamps"),
    ("SettingsSyncEngine.swift", "fresh.first(where: { $0.state.dominates(candidate.state) })",
     "fresh.first(where: { _ in true })", "retires stale shards that are not dominated"),
    ("SettingsSyncEngine.swift", "let fresh = shards.filter { !isStale($0) }",
     "let fresh = shards", "accepts a stale shard as dominator"),
    ("SettingsSyncEngine.swift", "where candidate.node != owner && isStale(candidate) {",
     "where isStale(candidate) {", "may retire the owner's own shard"),
    ("SettingsSyncEngine.swift", "Saturating.subtract(now, shard.writtenAtMillis) > staleAfterMillis",
     "Saturating.subtract(now, shard.writtenAtMillis) < staleAfterMillis", "staleness test inverted"),
    ("SettingsSyncEngine.swift", "guard projectedBytes <= policy.quota.usableBytes else",
     "guard projectedBytes <= Int.max else", "byte quota not enforced"),
    ("SettingsSyncEngine.swift", "guard projectedKeys <= policy.quota.maxKeys else",
     "guard projectedKeys <= Int.max else", "key limit not enforced"),
    ("SettingsSyncEngine.swift", "        state = state.joined(with: remote)\n", "        state = remote\n",
     "pull replaces local state instead of joining"),
    ("SettingsSyncEngine.swift", "while heartbeatDue || cloudOwnState != state {", "while heartbeatDue {",
     "push writes only heartbeats, never changes"),
    ("SettingsSyncEngine.swift", "return Saturating.subtract(now(), writtenAt) > policy.staleAfterMillis / 2",
     "return false", "no heartbeat: a quiet install's shard goes stale"),
    ("SettingsSyncEngine.swift", "                    await store.removeValue(forKey: ownKey)\n", "",
     "in-flight write is not withdrawn on account change"),
    ("SettingsSyncEngine.swift",
     "        guard generation == startGeneration else { return Self.abandonedReport }\n\n        // No suspension",
     "\n        // No suspension", "pull merges what it read from the previous account"),
    ("SettingsSyncEngine.swift", "while writeInFlight {\n            pushesThatWaited", "while false {\n            pushesThatWaited",
     "writes are no longer serialised"),
    ("SettingsSyncEngine.swift", "if shard.envelope.node != node, let latest = shard.envelope.state.maxStamp",
     "if let latest = shard.envelope.state.maxStamp", "the install's own far-future shard is skipped"),
    ("SettingsSyncEngine.swift", "guard viewIsCurrent else {", "guard true else {",
     "retires from a view that is not current"),
    ("SettingsSyncEngine.swift", "guard let latest, latest == plannedBytes[retirement.victim] else { continue }",
     "guard latest != nil else { continue }", "deletes a victim rewritten since the plan"),
    ("SettingsSyncEngine.swift",
     "            await store.removeValue(forKey: key)\n            guard generation == startGeneration else { return Self.abandonedReport }\n",
     "            await store.removeValue(forKey: key)\n", "retirement ignores an account change"),
    ("SettingsSyncEngine.swift",
     "        guard generation == startGeneration else { return .withdrawnAfterAccountChange }\n        if let sizes {",
     "        if let sizes {", "push continues after its load spanned an account change"),
    ("SettingsSyncEngine.swift",
     "        let data = await store.data(forKey: ownKey)\n        guard generation == startGeneration else { return }\n",
     "        let data = await store.data(forKey: ownKey)\n", "load keeps the old account's shard"),
    ("SettingsSyncEngine.swift", "        ownKeyLoaded = false\n        otherKeyBytes = nil", "        otherKeyBytes = nil",
     "account change does not require a new load"),
    ("SettingsSyncEngine.swift",
     "let sizes: [String: Int]? = otherKeyBytes == nil ? await store.entrySizes() : nil",
     "let sizes: [String: Int]? = nil", "a push before any pull ignores other keys"),
    ("SettingsSyncEngine.swift", "let projectedBytes = others.values.reduce(ownBytes, Saturating.add)",
     "let projectedBytes = ownBytes", "other keys' bytes left out of the quota"),
    ("SettingsSyncEngine.swift",
     "            let latest = await store.data(forKey: key)\n            guard generation == startGeneration else { return Self.abandonedReport }\n",
     "            let latest = await store.data(forKey: key)\n", "retirement re-read ignores an account change"),
    ("SettingsSyncEngine.swift", "if await store.data(forKey: ownKey) == data {", "if true {",
     "withdrawal deletes whatever the key holds"),
    ("SettingsSyncEngine.swift", "        await waitForWriter()\n        let startGeneration = generation",
     "        let startGeneration = generation", "a pull reads a write that is being withdrawn"),
    ("SettingsSyncEngine.swift", "        state = .empty\n        cloudOwnState = nil\n", "        state = .empty\n",
     "account change keeps the belief that the old shard is stored"),
    ("UbiquitousShardStore.swift", "                    await record(change)\n", "",
     "iCloud adapter: notifications never update the freshness signal"),
    ("UbiquitousShardStore.swift", "case .accountChange: lastDownload = nil", "case .accountChange: break",
     "iCloud adapter: an account change keeps the view current"),
    ("UbiquitousShardStore.swift", "return now() - lastDownload <= freshnessWindow", "return now() - lastDownload >= freshnessWindow",
     "iCloud adapter: freshness window inverted"),
    ("SettingsSyncEngine.swift", "        await waitForWriter()\n        guard !ownKeyLoaded else { return }",
     "        guard !ownKeyLoaded else { return }", "a load reads a write that is being withdrawn"),
    ("SettingsSyncEngine.swift", "events.append(.kindConflict(field: field, winner: now.kind))", "break",
     "kind conflicts are never reported"),
    ("SettingsSyncEngine.swift", "LWWRegister(value: value.normalized, stamp: stamp)", "LWWRegister(value: value, stamp: stamp)",
     "text is not normalised"),
    ("SettingsSyncEngine.swift", "guard ownKeyLoaded else { throw .notLoaded }", "",
     "edits accepted before the install's own shard is read"),
    ("SettingsSyncEngine.swift", "            case let .shard(envelope):\n                state = state.joined(with: envelope.state)\n                if let latest",
     "            case let .shard(envelope):\n                if let latest", "a relaunched engine ignores its own shard"),
    ("SettingsSyncEngine.swift", "latest.wallMillis > horizon", "false",
     "shards with far-future timestamps are merged"),
    ("SettingsSyncEngine.swift", "                      old.value != new.value {", "                      true {",
     "overrides reported even when the value did not change"),
    ("SettingsSyncEngine.swift", "wall > threshold ? .clockSkew", "wall > now ? .clockSkew",
     "skew tolerance ignored"),
    ("ShardCodec.swift", "node(forKey: key) == envelope.node else { return .corrupt }", "true else { return .corrupt }",
     "a shard may claim another node's identity"),
    ("ShardCodec.swift", "guard probe.formatVersion <= currentFormatVersion else", "guard true else",
     "newer formats are decoded as if current"),
    ("ShardCodec.swift", "encoder.outputFormatting = [.sortedKeys]", "encoder.outputFormatting = []",
     "encoding is no longer deterministic"),
    ("Clock.swift", "        guard overflow else { return result }\n        return rhs > 0 ? .max : .min\n    }\n\n    static func subtract",
     "        return result\n    }\n\n    static func subtract", "Int64 addition wraps instead of saturating"),
    ("ShardStore.swift", "        if online {\n            for write in state.pending {",
     "        if false {\n            for write in state.pending {",
     "simulator: coming online does not flush queued writes"),
]


def builds(root: str) -> bool:
    result = subprocess.run(["swift", "build", "--build-tests"], cwd=root, capture_output=True, text=True)
    return result.returncode == 0


def run_tests(root: str) -> bool:
    """True if the suite passes. A suite that hangs past the timeout counts as failing: some
    mutants make a test wait forever on a store operation that never completes."""
    process = subprocess.Popen(["swift", "test", "--skip-build"], cwd=root, stdout=subprocess.DEVNULL,
                               stderr=subprocess.DEVNULL, start_new_session=True)
    try:
        return process.wait(timeout=240) == 0
    except subprocess.TimeoutExpired:
        os.killpg(process.pid, signal.SIGKILL)  # the test runner and every child it started
        process.wait()
        return False


def main() -> int:
    here = os.getcwd()
    head = subprocess.run(["git", "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
    version = subprocess.run(["swift", "--version"], capture_output=True, text=True).stdout.strip().splitlines()
    print(f"commit: {head or 'unknown'}")
    print(f"toolchain: {version[0] if version else 'unknown'}")
    survivors = []
    with tempfile.TemporaryDirectory() as scratch:
        root = os.path.join(scratch, "pkg")
        shutil.copytree(here, root, ignore=shutil.ignore_patterns(".build", ".git", ".swiftpm"))
        if not (builds(root) and run_tests(root)):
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
            if not builds(root):
                # A mutant that does not compile proves nothing about the tests.
                with open(path, "w") as handle:
                    handle.write(source)
                print(f"[{index:02d}] SETUP ERROR: mutant does not compile: {meaning}")
                survivors.append(meaning)
                continue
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
