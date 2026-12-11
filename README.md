# ConvergentSettings

**iCloud key-value storage keeps whichever write arrived last, per key. If your app syncs settings under one key, a user who switches to dark mode on their iPhone on the train and turns on mention alerts on their iPad at home loses one of those edits, and nothing tells them.**

ConvergentSettings is a Swift 6 library that makes settings sync across a user's devices converge without losing edits, using only `NSUbiquitousKeyValueStore`. There is no server and no CloudKit schema. Each install writes only its own key, every merge is a join (a merge that gives the same result in any order), and stale keys are deleted only when another live key already contains everything in them.

Demo app: (added after the companion repo is pushed — see below)

---

## Why this matters

Settings sync looks like a one-sprint feature, and the obvious version ships with a lost-update bug built in. The store's contract is narrow: per-key reads and writes, last writer wins per key, no transactions, no compare-and-swap, 1 MB in total, 1,024 keys. Every design has to be argued against that contract, not against how the API looks.

For a lead it is a platform decision, not a feature decision. The storage layout is the first thing every feature team inherits when they add a setting, and you cannot change it later without migrating every install in the field. So the questions to settle up front are:

- Who may write each key?
- What does "merge" mean for a toggle, for a counter and for a set?
- What happens when two app versions disagree about a field?
- What stops the store filling up with keys from installs that were deleted years ago?

This library answers each one in code, and the tests check each answer.

## The design in four rules

```
  iPhone (node A)          iPad (node B)            Mac (node C)
       │ push                    │ push                   │ push
       ▼                         ▼                        ▼
  cs.shard.A = state_A    cs.shard.B = state_B     cs.shard.C = state_C
  └──────────── iCloud key-value store (last writer wins per key) ────────────┘
                each key has exactly one writer, so nothing is overwritten
       │ pull (every device)
       ▼
  state ← state ⊔ state_A ⊔ state_B ⊔ state_C
  every device ends with the same join, whatever order the shards arrived in
```

1. **One writer per key.** Install `A` writes only `cs.shard.A`. The store's per-key last-writer-wins can then never discard another install's edit. Node IDs are per install, so two installs never share a key.
2. **Shards hold the full state, and they only grow.** A shard is the install's whole merged state, not a delta. `push()` lets at most one write run at a time, and each write sends the state as it is at that moment, so a shard never goes backwards. A test runs 60 concurrent edit-and-push tasks and checks that every recorded write contains the one before it.
3. **Merge is a join.** Readers fold every shard with `joined(with:)`, which is commutative, associative and idempotent. Arrival order, duplicate reads and which device merges first cannot change the result.
4. **Retire only what is dominated.** A shard that has not been written for `staleAfterMillis` (30 days by default) is deleted only if some other *live* shard already contains all of it. Live shards only grow, so the deletion never removes information from the store.

### Merge types

| Setting shape | Type | Merge | Example |
|---|---|---|---|
| Toggle, choice, number, text | `LWWRegister` | Greatest [hybrid logical clock](https://cse.buffalo.edu/tech-reports/2014-04.pdf) timestamp wins | `appearance = "dark"` |
| Count across devices | `PNCounter` | Per-install maximum, then sum | `launches` |
| Set of options | `LWWElementSet` | Per element, the newest add or remove wins | `notify.tags = {mentions}` |

Hybrid logical clock timestamps make the register order respect causality. Once an install has seen a value, every edit it makes afterwards wins over that value, even if its wall clock is behind the install that wrote it (`testAnEditMadeAfterSeeingAnotherWinsEvenWithASlowerClock`).

## Usage

```swift
import ConvergentSettings

let engine = SettingsSyncEngine(node: installID, store: UbiquitousShardStore())

// Edits are local and instant.
try await engine.set(.text("dark"), for: appearanceKey)
try await engine.insert("mentions", into: notifyTagsKey)
try await engine.increment(launchesKey)

// Sync on launch, on foreground, and on each external-change notification.
let (report, outcome) = try await engine.sync()   // pull, then push
for event in report.events { log(event) }         // overrides, skew, retirements

for await change in UbiquitousShardStore.externalChanges() {
    if change.reason == .accountChange { await engine.resetForAccountChange() }
    _ = try await engine.sync()
}
```

`installID` must be a `NodeID` created once per install (`NodeID.makeRandom()`) and persisted locally, for example in `UserDefaults`, not in iCloud.

## What the engine reports

`pull()` returns a `PullReport` whose `events` are the telemetry a team needs once this is in production:

- `overridden(field:previous:current:by:)`: a value this device was showing was replaced by another install's newer write. It is reported once, not on every pull.
- `kindConflict(field:winner:)`: two app versions declared one key as different kinds. The higher kind wins everywhere, so devices still converge.
- `clockSkew(node:aheadByMillis:)`: merged state carries a timestamp from that install too far ahead of this device's wall clock.
- `unreadableShard(key:reason:)`: a shard written in a newer format, or a corrupt one. It is left in place and never merged or deleted, so an old app version cannot destroy a newer version's data.
- `retiredShard(node:dominatedBy:)`: a stale install's key was deleted because a live shard already contained all of it.

## Trade-offs and rejected alternatives

- **One shared key for the whole document.** This is the default most apps ship, and it loses concurrent edits. `testOneSharedKeyLosesAConcurrentEditUnderTheSameCloudModel` shows the loss under the same cloud model the convergence tests use.
- **One key per setting.** This still loses one of two concurrent edits to the same key, it cannot merge counters or sets, and it spends the 1,024-key budget on settings instead of installs.
- **An operation log (deltas).** Every reader would need ordering, and without a server it can't compact safely. Full-state shards trade bytes for provable retirement.
- **Version vectors per register.** These detect true concurrency, but their metadata grows with the number of installs. A hybrid logical clock respects causality with constant metadata. The cost: when two edits to the same setting really are concurrent, one wins (deterministically), and the losing device gets an `overridden` event.
- **An add-wins observed-remove set (OR-Set/ORSWOT).** It needs no tombstones, but carries more metadata per element. The LWW element set keeps a tombstone per element ever removed, so its size is bounded by the number of distinct elements, not by the number of edits.
- **CloudKit.** This is the right tool past 1 MB or for user content. For a few kilobytes of settings, key-value storage is already synced, needs no schema, and works without a CloudKit container.

## Honest limits

- **Storage grows with the number of installs.** Each shard holds the full state, so the total is roughly (live installs) × (state size). The engine refuses a write that would take the store past `QuotaPolicy.usableBytes` or the key limit, and throws `quotaExceeded` or `keyLimitExceeded` without writing. The projection uses key sizes from the last `pull()`, so a `push()` before the first pull does not count other keys.
- **The `UbiquitousShardStore` adapter has not been run against a real iCloud account.** It is compiled in CI. All behavioural tests and the demo use `SimulatedKeyValueCloud`, an in-process model of per-key last-writer-wins with offline devices.
- **Retirement has one narrow race.** If a stale install comes back and writes in the window between another device reading its shard and deleting it, that write is deleted. The returning install still holds the data in memory and rewrites its shard on its next `pull()` and `push()`. It is lost only if the app is killed before then.
- **Account changes have one narrow race.** `resetForAccountChange()` makes an in-flight pull discard what it read, and makes an in-flight push delete the key it just wrote. If the new account already held this install's key from an earlier session, that deletion removes it. Other installs' shards on that account are untouched.
- **Concurrent edits to the same setting are resolved, not merged.** Two devices editing one text field produce one winner.
- **A device whose clock is far ahead wins concurrent edits until real time catches up.** The skew is reported as an event. It is not corrected.
- **Removed set elements are never garbage-collected.** Counters saturate at about ±9.2 × 10¹⁸, and a single install's tally saturates at `UInt64.max`.
- **There are no floating-point values.** `NaN` is not equal to itself, which would break the merge laws.
- **This is not a security boundary.** Anyone signed in to the iCloud account can write any key. A shard whose embedded node ID differs from the node ID in its key is rejected as corrupt, which stops accidents, not attacks.

## Verification

- `swift build -Xswiftc -warnings-as-errors`: clean build after `rm -rf .build`.
- `swift test`: 60 XCTest tests pass. They passed on 20 consecutive runs and under Thread Sanitizer (`swift test --sanitize=thread`) on macOS 27.2 with Xcode 27.2.
- **The merge laws are tested on generated inputs, and the checker is tested against broken merges.** Each real join is checked on 2,000 generated triples. Separate tests feed the same checker a deliberately broken merge (a register that keeps itself on a tie, a counter that sums, a set that prefers the left side, a kind conflict that favours the receiver) and require it to fail.
- **Convergence is tested against an independent oracle.** Over 40 seeded random histories (offline toggles, edits, partial syncs, clock jumps across three devices), every device ends equal to the join of every state any device ever held.
- **Retirement is checked on 1,000 generated shard sets.** The join of what remains must equal the join of what was there before. Two broken retirement plans are required to fail the same check.
- **Mutation check.** `scripts/mutation-test.py` breaks 21 load-bearing lines one at a time, and the suite must fail for every mutant. CI runs it on every push.
- **CI** (`.github/workflows/ci.yml`, [Actions](../../actions)) has three jobs on `macos-26`: build and test with warnings as errors, the mutation check, and `xcodebuild` for `generic/platform=iOS Simulator`.

## Requirements

Swift 6.0 tools, iOS 17 or later, macOS 14 or later.

```swift
.package(url: "https://github.com/rajatslakhina/convergent-settings-kit.git", from: "1.0.0")
```

## License

MIT
