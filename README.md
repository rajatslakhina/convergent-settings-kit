# ConvergentSettings

**iCloud key-value storage keeps whichever write arrived last, per key. If your app syncs settings under one key, a user who switches to dark mode on their iPhone on the train and turns on mention alerts on their iPad at home loses one of those edits, and nothing tells them.**

ConvergentSettings is a Swift 6 library that makes settings sync across a user's devices converge without losing edits, using only `NSUbiquitousKeyValueStore`. There is no server and no CloudKit schema. Each install writes only its own key, every merge is a join (a merge that gives the same result in any order), and stale keys are deleted only when a recently written key already contains everything in them.

**Demo app:** [convergent-settings-demo-app](https://github.com/rajatslakhina/convergent-settings-demo-app) runs the same offline scenarios both ways, one shared key against ConvergentSettings, on the iOS Simulator, with screenshots.

---

## Why this matters

Settings sync looks like a one-sprint feature, and the obvious version ships with a lost-update bug built in. The store's contract is narrow: per-key reads and writes, last writer wins per key, no transactions, no compare-and-swap, 1 MB in total and 1,024 keys. Apple describes it as a store for small amounts of data, and the system decides when to upload. Every design has to be argued against that contract, not against how the API looks.

For a lead it is a platform decision, not a feature decision. The storage layout is the first thing every feature team inherits when they add a setting, and you cannot change it later without migrating every install in the field. So the questions to settle up front are:

- Who may write each key?
- What does "merge" mean for a toggle, for a counter and for a set?
- What happens when two app versions disagree about a field?
- What stops the store filling up with keys from installs that were deleted long ago?

This library answers each one in code, and the tests check each answer.

## The design in four rules

```
  iPhone (node A)          iPad (node B)            Mac (node C)
       │ push                    │ push                   │ push
       ▼                         ▼                        ▼
  cs.shard.A = state_A    cs.shard.B = state_B     cs.shard.C = state_C
  └──────────── iCloud key-value store (last writer wins per key) ────────────┘
     each key has one writer; other installs only ever delete it, and only
     when retiring a stale shard that a fresh shard already contains
       │ pull (every device)
       ▼
  state ← state ⊔ state_A ⊔ state_B ⊔ state_C
  every device ends with the same join, whatever order the shards arrived in
```

1. **One writer per key.** Install `A` writes only `cs.shard.A`, so the store's per-key last-writer-wins can never discard another install's edit. This holds as long as every install has its own `NodeID`. See *Usage* for where to keep it so that a restored backup does not clone it.
2. **Shards hold the full state, and they only grow.** A shard is the install's whole merged state, not a delta.
   - A new engine must `load()` (or `pull()`) its own key before it accepts edits, so an app relaunch never writes less than its shard already held.
   - `push()` allows at most one write at a time, and each write sends the state as it is at that moment.
   - A test runs 60 concurrent edit-and-push tasks and checks that every recorded write contains the one before it.
3. **Merge is a join.** Readers fold every shard with `joined(with:)`, which is commutative, associative and idempotent. Arrival order, duplicate reads and which device merges first cannot change the result.
4. **Retire only what a fresh shard dominates.**
   - A shard that has not been written for `staleAfterMillis` (30 days by default) may be deleted, but only if a *fresh* shard, written within that window, already contains all of it.
   - Fresh and stale are judged against the same clock, so every dominator was written after its victim. Deletions made by any number of devices, whatever their clocks, cannot form a cycle, and the latest write holding a given piece of information is never deleted.
   - While an install keeps pushing, its engine rewrites its own shard once the shard is half way to stale, so installs in use never look stale.
   - A test lets every device plan retirement from the same view, each with a different clock, applies all the deletions together, and requires that nothing is lost, on 1,000 generated shard sets.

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

// Once per install, kept somewhere a backup restore does NOT copy to another device:
// for example a Keychain item with kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly.
let store = UbiquitousShardStore()
let engine = SettingsSyncEngine(node: installID, store: store)

// At launch: let iCloud catch up, then read this install's shard and everyone else's.
await store.synchronize()
await engine.sync()                                  // pull, then push; never throws

// Edits live in memory until pushed. Push after editing, and when the scene backgrounds.
try await engine.set(.text("dark"), for: appearanceKey)
try await engine.insert("mentions", into: notifyTagsKey)
try await engine.increment(launchesKey)
_ = try await engine.push()

// On every external change.
for await change in UbiquitousShardStore.externalChanges() {
    if change.reason == .accountChange { await engine.resetForAccountChange() }
    let report = await engine.sync()
    report.pull.events.forEach(log)                  // overrides, skew, retirements
    if case let .failure(error) = report.push { log(error) }   // e.g. quotaExceeded
}
```

## What the engine reports

`pull()` returns a `PullReport`, and `sync()` returns it together with the push result, even when the push fails. Its `events` are the telemetry a team needs in production:

- `overridden(field:previous:current:by:)`: a value this device was showing was replaced by a newer write. It is reported once, not on every pull.
- `kindConflict(field:winner:)`: two app versions declared one key as different kinds. The higher kind wins everywhere, so devices still converge. It is reported only on a device that already held the field.
- `clockSkew(node:aheadByMillis:)`: merged state carries a timestamp from that install more than 5 minutes ahead of this device's clock.
- `unreadableShard(key:reason:)`: a shard this version will not merge, because it is in a newer format, corrupt, or carries timestamps more than 24 hours in the future. It is left in place, and it is never merged or retired.
- `retiredShard(node:dominatedBy:)`: a stale install's key was deleted because a fresh shard already contained all of it.

## Trade-offs and rejected alternatives

- **One shared key, replaced on read.** This is the simplest approach, and it loses concurrent edits. `testOneSharedKeyLosesAConcurrentEditUnderTheSameCloudModel` shows it under the same cloud model the convergence tests use.
- **One shared key, merged on read and written back.** This converges only if every device that lost a write race survives to merge and write again. An install that uploads an edit and is then deleted, or never comes back online, loses it. Every device also keeps rewriting the same key. With shards, an edit is in the store for good once its upload lands.
- **One key per setting.** This still loses one of two concurrent edits to the same key, it cannot merge counters or sets, and it spends the 1,024-key budget on settings instead of installs.
- **An operation log (deltas).** Every reader would need ordering, and without a server it can't compact safely. Full-state shards trade bytes for provable retirement.
- **Version vectors on every register.** These detect true concurrency, but put per-install metadata on every setting. A hybrid logical clock respects causality with constant metadata per register. The cost: when two edits to the same setting really are concurrent, one wins (deterministically), and the losing device gets an `overridden` event. Counters still keep one entry per install (see *Honest limits*).
- **An add-wins observed-remove set (OR-Set/ORSWOT).** It needs no tombstones, but carries more metadata per element. The LWW element set keeps a tombstone per element ever removed, so its size is bounded by the number of distinct elements, not by the number of edits.
- **CloudKit.** This is the right tool past 1 MB or for user content. For a few kilobytes of settings, key-value storage is already synced, needs no schema, and works without a CloudKit container.

## Honest limits

- **Storage grows with the number of installs.**
  - Each shard holds the full state, so the total is roughly (live installs) × (state size).
  - `PNCounter` keeps one tally per install that ever incremented. Retirement deletes keys but never compacts tallies.
- **The quota check is a per-device projection.**
  - Before writing, the engine adds up the key sizes it saw at its last `pull()` and refuses a write that would pass `QuotaPolicy.usableBytes` (983,040 bytes by default, 1 MB minus a 64 KiB reserve) or the key limit.
  - It throws `quotaExceeded` or `keyLimitExceeded` without writing.
  - `UbiquitousShardStore` sizes keys that are not `Data` by an estimate, because Apple does not document how it counts.
  - Several devices growing at once can together pass the limit before any of them sees it.
- **The `UbiquitousShardStore` adapter has not been run against a real iCloud account.** It is compiled in CI. All behavioural tests and the demo use `SimulatedKeyValueCloud`, an in-process model of per-key last-writer-wins with offline devices.
- **Edits live in memory until pushed.**
  - The store's on-device copy is the durable record. An edit made and not pushed before the app is killed is lost.
  - Edits throw `notLoaded` until the engine has read its own key.
- **One writer per key depends on the `NodeID` staying on one device.** If a backup restore or a device migration copies it to a second device that is still in use, both write one key. Keep it in storage that is not restored elsewhere.
- **Retirement has one narrow race.**
  - The setup: install X has been stale for 30 days in a reader's view. It comes back and writes a new shard. In the window between the reader's read and its delete, that new shard is deleted.
  - X still holds the data in memory. It rewrites the shard on its next `pull()` and `push()`, and the data is lost only if X is killed before then.
- **Account changes have narrow windows.**
  - `resetForAccountChange()` makes an in-flight pull discard what it read and stop retiring. It also makes an in-flight push delete the key it just wrote.
  - A delete issued just before the switch can still land in the new account.
  - If the new account already held this install's key from an earlier session, the withdrawal removes it.
- **App versions must coordinate.**
  - Once a newer version turns a register into a set (a higher kind), an older version's `set` on that key throws `kindMismatch`.
  - A new `SettingValue` or `FieldState` case must come with a `formatVersion` bump. Without one, older versions see the shard as corrupt: they leave it alone, but they don't merge it.
- **Concurrent edits to the same setting are resolved, not merged.** Two devices editing one text field produce one winner.
- **Clocks.** A device whose clock is up to 24 hours ahead wins concurrent edits until real time catches up, and is reported as `clockSkew`. A shard more than 24 hours ahead is not merged until then.
- **Smaller limits:**
  - Removed set elements are never garbage-collected.
  - Counters saturate at about ±9.2 × 10¹⁸.
  - There are no floating-point values, because `NaN` is not equal to itself, which would break the merge laws.
- **This is not a security boundary.** Anyone signed in to the iCloud account can write any key. A shard whose embedded node ID differs from the node ID in its key is rejected as corrupt, which stops accidents, not attacks.

## Verification

- **Build:** `swift build -Xswiftc -warnings-as-errors` is clean after `rm -rf .build`.
- **Tests:** `swift test` runs 71 XCTest tests. They passed on 20 consecutive runs and under Thread Sanitizer, on macOS 27.2 with Xcode 27.2 (Swift 6.4.2).
- **The merge laws are tested on generated inputs, and the checker is tested against broken merges.** Each real join is checked on 2,000 generated triples. Separate tests feed the same checker a deliberately broken merge (a register that keeps itself on a tie, a counter that sums, a set that prefers the left side, a kind conflict that favours the receiver) and require it to fail.
- **Convergence is checked against an oracle built from the operation log.** The oracle knows only the operations: the latest register write by timestamp, the sum of counter deltas, and the latest add or remove per element. Over 60 seeded random histories (offline periods, partial syncs, overlapping pull and push, app relaunches, and 31-day clock jumps that trigger retirement), every device must end with the oracle's values and with identical state.
- **Retirement is checked for information loss.** On 1,000 generated shard sets, every device plans retirement from the same view with its own clock, and the join of what remains must equal the join of what was there. Two broken plans must fail the same check, including the rule v1.0.0 shipped with.
- **Mutation check.** `scripts/mutation-test.py` applies 29 mutants, one at a time, to load-bearing code. Each mutant must compile, and the suite must fail for every one. CI runs it on every push to `main` and on every pull request.
- **CI** (`.github/workflows/ci.yml`, [Actions](../../actions)) runs three jobs on `macos-26`: build and test with warnings as errors, the mutation check, and `xcodebuild` for `generic/platform=iOS Simulator`.

## Requirements

Swift 6.0 tools, iOS 17 or later, macOS 14 or later.

```swift
.package(url: "https://github.com/rajatslakhina/convergent-settings-kit.git", from: "2.0.0")
```

## License

MIT
