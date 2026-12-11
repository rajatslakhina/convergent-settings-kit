# ConvergentSettings

**iCloud key-value storage keeps whichever write arrived last, per key. If your app syncs settings under one key, a user who switches to dark mode on their iPhone on the train and turns on mention alerts on their iPad at home loses one of those edits, and nothing tells them.**

ConvergentSettings is a Swift 6 library that makes settings sync across a user's devices converge without the lost update of a shared key, using only `NSUbiquitousKeyValueStore`. There is no server and no CloudKit schema. Each install writes only its own key, and every merge is a join, a merge that gives the same result in any order. Stale keys are deleted only when a recently written key already contains everything in them. The *Honest limits* section lists the narrow cases where an edit can still be lost.

The same pattern fits any small per-user state an app syncs without a backend: feature flags a user turned on, onboarding progress, or an on-device assistant's per-user memory and preferences.

The assistant case is where it matters most. If a user tells the assistant on their iPad "stop suggesting workouts" and changes its tone on their iPhone, a lost update means it quietly ignores something the user said. Joins keep both instructions. The `overridden` event tells you when one instruction really did replace another, which you need before you can say the assistant respects what users tell it.

| One shared key: 1 of 3 offline edits survive | ConvergentSettings: 3 of 3 survive |
|---|---|
| <img src="https://raw.githubusercontent.com/rajatslakhina/convergent-settings-demo-app/main/Demo/Screenshots/one-shared-key.png" width="300" alt="1 of 3 offline edits survived"> | <img src="https://raw.githubusercontent.com/rajatslakhina/convergent-settings-demo-app/main/Demo/Screenshots/sharded.png" width="300" alt="3 of 3 offline edits survived"> |

**What it guarantees:**
- Edits to different settings on different devices all survive.
- Concurrent edits to one setting resolve the same way on every device, and the losing device is told.
- Old installs' keys are cleaned up without deleting anything a live install has not already copied.

The exceptions are spelled out under *Honest limits*.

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
   - `push()` allows one write at a time. A push that finds another in flight waits for it, then writes whatever is still missing, so its outcome and any error are its own.
   - A test holds one push in flight while 59 tasks edit and push, and checks that every recorded write contains the one before it.
3. **Merge is a join.** Readers fold every shard with `joined(with:)`, which is commutative, associative and idempotent. Arrival order, duplicate reads and which device merges first cannot change the result.
4. **Retire only what a fresh shard dominates, from a current view.**
   - A shard that has not been written for `staleAfterMillis` (30 days by default) may be deleted, but only if a *fresh* shard (written within that window) already contains all of it.
   - The reader's store must also report its view as current, and the victim's bytes are re-read just before the delete and must be unchanged.
   - Fresh and stale are judged against the same clock, so for deletions planned from the same view every dominator was written after its victim. Deletions cannot form a cycle, and the latest write holding a given piece of information is never deleted.
   - While an install keeps pushing, its engine rewrites its own shard once the shard is half way to stale, so installs in use never look stale.
   - A test lets every device plan retirement from the same view, each with a different clock, applies all the deletions together, and requires that nothing is lost on 1,000 generated shard sets.

   ```
   shard     last written    holds            reader's view at day 40
   ───────   ────────────    ─────────────    ─────────────────────────────────
   Old iPad  day 0           {dark}           stale   ┐ dominated by iPhone → retired
   iPhone    day 39          {dark, alerts}   fresh   ┘ (written later than its victim)
   Mac       day 38          {dark, alerts}   fresh     never a victim while fresh
   ```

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

// Once per install: NodeID.makeRandom() on first launch, kept somewhere a backup restore does
// NOT copy to another device, e.g. a Keychain item with kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly.
let installID: NodeID = loadOrCreateInstallID()      // your helper
let store = UbiquitousShardStore()
let engine = SettingsSyncEngine(node: installID, store: store)
let changes = store.externalChanges()                // subscribe first (once per store), so nothing is missed

// At launch: flag local changes for upload (the system decides when data actually moves),
// then read this install's shard and everyone else's.
await store.synchronize()
await engine.sync()                                  // pull, then push; never throws

// Edits live in memory until pushed. Push after editing, and when the scene backgrounds.
try await engine.set(.text("dark"), for: appearanceKey)
try await engine.insert("mentions", into: notifyTagsKey)
try await engine.increment(launchesKey)
_ = try await engine.push()

// On every external change.
for await change in changes {
    if change.reason == .accountChange { await engine.resetForAccountChange() }
    let report = await engine.sync()
    report.pull.events.forEach(log)                  // overrides, skew, retirements
    if case let .failure(error) = report.push { log(error) }   // e.g. quotaExceeded
}
```

## What the engine reports

`pull()` returns a `PullReport`, and `sync()` returns it together with the push result, even when the push fails. Here are the events from the demo app's conflict scenario, as its log shows them:

```
iPhone (offline): appearance = dark
iPad (offline): appearance = light
iPhone: appearance dark → light (newer edit from iPad)      ← .overridden, from the iPhone's pull
```

The `events` are the telemetry a team needs in production:

- `overridden(field:previous:current:by:)`: a value this device was showing was replaced by a newer write. It is reported once, not on every pull.
- `kindConflict(field:winner:)`: two app versions declared one key as different kinds. The higher kind wins everywhere, so devices still converge. It is reported only on a device that already held the field.
- `clockSkew(node:aheadByMillis:)`: merged state carries a timestamp from that install more than 5 minutes ahead of this device's clock.
- `unreadableShard(key:reason:)`: a shard this version will not merge right now. It is in a newer format, corrupt, or (for another install's shard) carries timestamps more than 24 hours in the future.
  - Another install's unreadable shard is left in place and never retired.
  - A far-future one is merged once real time catches up.
  - This install's own corrupt key is replaced by its next write. An install with no settings yet writes nothing, so the key stays until it does.
- `retiredShard(node:dominatedBy:)`: a stale install's key was deleted because a fresh shard already contained all of it.

## Trade-offs and rejected alternatives

- **One shared key, replaced on read.** This is the simplest approach, and it loses concurrent edits. `testOneSharedKeyLosesAConcurrentEditUnderTheSameCloudModel` shows it under the same cloud model the convergence tests use.
- **One shared key, merged on read and written back.** This converges only if every device that lost a write race survives to merge and write again. An install that uploads an edit and is then deleted, or never comes back online, loses it. Every device also keeps rewriting the same key. With shards, an edit stays in the store once its upload lands, except in the narrow retirement and account-switch windows described under *Honest limits*.
- **One key per setting.** This still loses one of two concurrent edits to the same key, it cannot merge counters or sets, and it spends the 1,024-key budget on settings instead of installs.
- **An operation log (deltas).** Every reader would need ordering, and without a server it can't compact safely. Full-state shards trade bytes for provable retirement.
- **Version vectors on every register.** These detect true concurrency, but put per-install metadata on every setting. A hybrid logical clock respects causality with constant metadata per register. The cost: when two edits to the same setting really are concurrent, one wins (deterministically), and the losing device gets an `overridden` event. Counters still keep one entry per install (see *Honest limits*).
- **An add-wins observed-remove set (ORSWOT).** It needs no tombstones, but carries a version vector plus dots per element. A classic OR-Set keeps tombstones of removed tags. The LWW element set keeps a tombstone per element ever removed, so its size is bounded by the number of distinct elements, not by the number of edits.
- **CloudKit.** This is the right tool past 1 MB or for user content. For a few kilobytes of settings, key-value storage is already synced, needs no schema, and works without a CloudKit container.

## Honest limits

- **Storage grows with the number of installs.**
  - Each shard holds the full state, so the total is roughly (live installs) × (state size).
  - `PNCounter` keeps one tally per install that ever incremented. Retirement deletes keys but never compacts tallies.
- **The quota check is a per-device projection.**
  - Before writing, the engine adds up the key sizes it saw at its last `pull()` (or measures them itself if it has not pulled since launch or since the last account change) and refuses a write that would pass `QuotaPolicy.usableBytes` (983,040 bytes by default, 1 MB minus a 64 KiB reserve) or the key limit.
  - It throws `quotaExceeded` or `keyLimitExceeded` without writing.
  - `UbiquitousShardStore` sizes keys that are not `Data` by an estimate, because Apple does not document how it counts.
  - Several devices growing at once can together pass the limit before any of them sees it.
- **The `UbiquitousShardStore` adapter has not been run against a real iCloud account.**
  - It is compiled in CI.
  - Its freshness signal (the notification wiring, the 60-second monotonic window, and the reset on an account change) is unit-tested without touching iCloud data.
  - Arrival order holds by construction: one consumer task handles every notification. A 200-round test checks it, but only probabilistically, and no mutant targets it.
  - All other behavioural tests, and the demo, use `SimulatedKeyValueCloud`, an in-process model of per-key last-writer-wins with offline devices.
- **Edits live in memory until pushed.**
  - The store's on-device copy is the durable record. An edit made and not pushed before the app is killed is lost.
  - Edits throw `notLoaded` until the engine has read its own key.
  - On real iCloud storage, `load()` reads the device's local copy. On a fresh device, or after a reinstall that kept its `NodeID`, the own key reads as absent until the first download. The load-before-edit guarantee then rests on how iCloud reconciles writes made before that download, which has not been tested.
- **Uploads are system-controlled.** `push()` writes to the device's local store. iCloud decides when it uploads, and Apple documents the store as meant for small, infrequently changing data, so frequent writes may be throttled.
- **One writer per key depends on the `NodeID` staying on one device.** If a backup restore or a device migration copies it to a second device that is still in use, both write one key. Keep it in storage that is not restored elsewhere.
- **Retirement is safe only for deletions planned from a current view.**
  - There is no compare-and-delete in the store. The real exposure runs from the reader's last view refresh until its delete reaches the server. A shard rewritten inside that window can be deleted.
  - The engine narrows this window in two ways. It retires only when the store reports its view as current, and it re-reads each victim just before deleting it.
  - `SimulatedKeyValueCloud` knows when a view is current. `UbiquitousShardStore` cannot know, so it uses a heuristic. It reports a current view only within 60 seconds (on a monotonic clock) of a server-change or initial-sync notification delivered through its `externalChanges()` stream, and never after an account change until the next such notification. Call `externalChanges()` once per store; ordering of the freshness signal is guaranteed only within one stream. A store that cannot vouch for its view never retires.
  - If a rewritten shard is deleted, its owner still holds the data in memory and rewrites it on its next `pull()` and `push()`. The data is lost only if the owner is killed before then.
- **Account changes have narrow windows.**
  - `resetForAccountChange()` makes an in-flight pull discard what it read and stop retiring. A `pull()` or `load()` that starts afterwards waits for any push in flight.
  - That push deletes the key it just wrote, if a read just before the delete still shows its write. The store has no compare-and-delete, so a download landing between that read and the delete can still be removed.
  - A delete issued just before the switch can still land in the new account.
  - If the new account already held this install's key from an earlier session, the push's own write replaced it before the withdrawal, so that shard is gone.
  - After the switch, `UbiquitousShardStore` reports no current view, and so allows no retirement, until the next download notification.
  - The engine learns of a switch only when the app calls `resetForAccountChange()`. A push that completes after iCloud has switched accounts, but before that call, writes the previous account's settings into the new account under this install's key, and nothing withdraws it. That includes an edit's push, `sync()` and a heartbeat. Apps that must never mix accounts should compare `FileManager.default.ubiquityIdentityToken` with the token they last saw before each push, or watch `NSUbiquityIdentityDidChange`, and reset first.
- **App versions must coordinate.**
  - Once a newer version turns a register into a set (a higher kind), an older version's `set` on that key throws `kindMismatch`.
  - A new `SettingValue` or `FieldState` case must come with a `formatVersion` bump. Without one, older versions see the shard as corrupt: they leave it alone, but they don't merge it.
- **Concurrent edits to the same setting are resolved, not merged.** Two devices editing one text field produce one winner.
- **Clocks.**
  - A device whose clock is up to 24 hours ahead wins concurrent edits until real time catches up. When it is more than 5 minutes ahead, it is reported as `clockSkew`.
  - Another install's shard more than 24 hours ahead is not merged until then.
  - An install always merges its own shard. Suppose a user sets the clock far ahead, edits, and sets it back. Nothing that install wrote is lost, but its later edits carry far-future timestamps too.
    - Peers ignore that install until real time reaches those timestamps, so the devices disagree in the meantime.
    - Once its shard is merged, its values override edits made elsewhere in that period.
  - A shard *written* while its device's clock was far ahead counts as fresh until that time, so it is not retired before then.
  - A device whose clock is more than 30 days ahead sees every other install as stale. It repeatedly retires shards that its own shard dominates, including live installs' shards, which their owners then rewrite. Each such delete is exposed to the retirement window described above.
- **Smaller limits:**
  - Removed set elements are never garbage-collected.
  - Counters saturate at about ±9.2 × 10¹⁸.
  - There are no floating-point values, because `NaN` is not equal to itself, which would break the merge laws.
- **This is not a security boundary.**
  - Anyone signed in to the iCloud account can write any key.
  - A shard whose embedded node ID differs from the node ID in its key is rejected as corrupt, which stops accidents, not attacks.
  - Counter tallies carry no timestamps, so the 24-hour horizon does not check them. A buggy or hostile writer can pin a counter, for example at its saturation value.
  - A writer can also stamp every edit just under 24 hours ahead and keep winning concurrent edits.

## Verification

- **Build:** `swift build -Xswiftc -warnings-as-errors` is clean after `rm -rf .build`, at commit `f141de6`. Later commits change only doc comments and this README.
- **Tests:** `swift test` runs 93 XCTest tests. They passed on 20 consecutive runs and under Thread Sanitizer at commit `f141de6`, on macOS 27.2.1 with Xcode 27.2 (Swift 6.4.2). Later commits change only doc comments and this README.
- **The merge laws are tested on generated inputs, and the checker is tested against broken merges.** Each real join is checked on 2,000 generated triples. Separate tests feed the same checker a deliberately broken merge (a register that keeps itself on a tie, a counter that sums, a set that prefers the left side, a kind conflict that favours the receiver) and require it to fail.
- **Convergence is checked against an oracle built from the operation log.**
  - The oracle knows only the operations: the latest register write by timestamp, the sum of counter deltas, and the latest add or remove per element.
  - The test runs 60 seeded random histories. They include per-device clocks up to two minutes apart, offline periods, partial syncs, view refreshes without a pull, overlapping pull and push, app relaunches, and 31-day clock jumps that trigger retirement.
  - Every device must end with the oracle's values and with identical state.
- **Retirement is checked for information loss.**
  - On 1,000 generated shard sets, every device plans retirement from the same view with its own clock. The join of what remains must equal the join of what was there.
  - Two broken plans must fail the same check, including the rule v1.0.0 shipped with.
  - Engine tests cover a reader whose view is behind the server, a victim rewritten between plan and delete, and an account change during retirement.
- **Mutation check.** `scripts/mutation-test.py` applies 50 mutants, one at a time, to load-bearing code. Each mutant must compile, and the suite must fail for every one. It prints the commit and toolchain it ran on. The last local run, at commit `f141de6` on `main`, killed 50 of 50. The v3.0.11 release notes give the same result. The CI job that runs it on every push to `main` and on every pull request is linked below.
- **CI** (`.github/workflows/ci.yml`, [Actions](../../actions)) runs three jobs on `macos-26`: build and test with warnings as errors, the mutation check, and `xcodebuild` for `generic/platform=iOS Simulator`.

## Requirements

iOS 17 or later, macOS 14 or later. The manifest declares swift-tools-version 6.0, but the package has only been built and tested with Swift 6.4.2 (Xcode 27.2), plus the default Xcode on GitHub's `macos-26` runner. The CI log's *Toolchain* step shows which one that is.

```swift
.package(url: "https://github.com/rajatslakhina/convergent-settings-kit.git", from: "3.0.11")
```

## License

MIT
