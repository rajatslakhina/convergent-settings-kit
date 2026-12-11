import XCTest
@testable import ConvergentSettings

/// A set of installs sharing one simulated iCloud key-value store.
struct Fleet {
    let cloud = SimulatedKeyValueCloud()
    let names: [String]
    let clocks: [String: ManualClock]
    let engines: [String: SettingsSyncEngine]

    init(_ names: [String], start: Int64 = 1_000_000, policy: SyncPolicy = .default) {
        self.names = names
        var clocks: [String: ManualClock] = [:]
        var engines: [String: SettingsSyncEngine] = [:]
        for name in names {
            let clock = ManualClock(start)
            clocks[name] = clock
            engines[name] = SettingsSyncEngine(node: NodeID(trusted: name), store: cloud.store(for: name),
                                               policy: policy, now: clock.closure)
        }
        self.clocks = clocks
        self.engines = engines
    }

    /// Every engine has read its own key, so it accepts edits.
    func loaded() async throws -> Fleet {
        for engine in engines.values { try await engine.load() }
        return self
    }

    func engine(_ name: String, file: StaticString = #filePath, line: UInt = #line) throws -> SettingsSyncEngine {
        try XCTUnwrap(engines[name], file: file, line: line)
    }

    func clock(_ name: String, file: StaticString = #filePath, line: UInt = #line) throws -> ManualClock {
        try XCTUnwrap(clocks[name], file: file, line: line)
    }

    /// Two rounds of (refresh view, pull, push) per device: enough for every shard to reach
    /// every device whatever order the first round ran in.
    func syncAll() async throws {
        for _ in 0..<2 {
            for name in names {
                await cloud.setOnline(true, device: name)
                await cloud.sync(device: name)
                _ = try await engine(name).sync()
            }
        }
    }
}

final class EngineConvergenceTests: XCTestCase {
    let appearance = fieldKey("appearance")
    let tags = fieldKey("notify.tags")
    let launches = fieldKey("launches")

    func testThreeOfflineEditsToDifferentFieldsAllSurvive() async throws {
        let fleet = try await Fleet(["iPhone", "iPad", "Mac"]).loaded()
        for name in fleet.names { await fleet.cloud.setOnline(false, device: name) }

        try await fleet.engine("iPhone").set(.text("dark"), for: appearance)
        try await fleet.engine("iPad").insert("mentions", into: tags)
        try await fleet.engine("Mac").increment(launches)
        for name in fleet.names { _ = try await fleet.engine(name).push() }

        try await fleet.syncAll()

        let reference = try await fleet.engine("iPhone").snapshot
        for name in fleet.names {
            let snapshot = try await fleet.engine(name).snapshot
            XCTAssertEqual(snapshot, reference, name)
        }
        XCTAssertEqual(reference.value(of: appearance), .text("dark"))
        XCTAssertEqual(reference.members(of: tags), ["mentions"])
        XCTAssertEqual(reference.count(of: launches), 1)
    }

    /// Shows the cloud model really is per-key last-writer-wins, so the test above passing is
    /// evidence for the sharding, not an artefact of a forgiving simulator.
    func testOneSharedKeyLosesAConcurrentEditUnderTheSameCloudModel() async throws {
        let cloud = SimulatedKeyValueCloud()
        let documentKey = "settings.document"
        let a = nodeID("A")
        await cloud.setOnline(false, device: "iPhone")
        await cloud.setOnline(false, device: "iPad")

        let iPhoneState = SettingsState(fields: [appearance: .register(LWWRegister(
            value: .text("dark"), stamp: HLCTimestamp(wallMillis: 1, counter: 0, node: a)))])
        let iPadState = SettingsState(fields: [tags: .set(LWWElementSet().inserting(
            "mentions", at: HLCTimestamp(wallMillis: 2, counter: 0, node: a)))])
        for (device, state) in [("iPhone", iPhoneState), ("iPad", iPadState)] {
            let data = try ShardCodec.encode(ShardEnvelope(node: a, writtenAtMillis: 1, state: state))
            await cloud.store(for: device).setData(data, forKey: documentKey)
        }
        await cloud.setOnline(true, device: "iPhone")
        await cloud.setOnline(true, device: "iPad")

        let server = await cloud.serverSnapshot()
        let survivor = try XCTUnwrap(server[documentKey])
        guard case let .shard(envelope) = ShardCodec.decode(survivor, key: "cs.shard.A") else {
            return XCTFail("expected a decodable document")
        }
        XCTAssertNil(envelope.state.value(of: appearance), "the iPhone's edit was lost")
        XCTAssertEqual(envelope.state.members(of: tags), ["mentions"])
    }

    /// The oracle is built from the operation log alone (latest register write by timestamp,
    /// sum of counter deltas, latest add/remove per element), not from the engines' states.
    /// Histories include per-device clocks up to two minutes apart, offline periods, partial syncs,
    /// view refreshes without a pull, overlapping pull/push, engine restarts (a new engine on the
    /// same install) and 31-day clock jumps that trigger retirement.
    func testRandomHistoriesConvergeToTheOracleBuiltFromTheOperationLog() async throws {
        let register = fieldKey("f1")
        let counter = fieldKey("f2")
        let set = fieldKey("f3")
        let names = ["A", "B", "C"]
        var retirements = 0
        var restarts = 0
        for seed in UInt64(0)..<60 {
            let cloud = SimulatedKeyValueCloud()
            var rng = SplitMix64(seed: seed)
            // Each device has its own clock, up to two minutes apart.
            let clocks = Dictionary(uniqueKeysWithValues: names.map {
                ($0, ManualClock(1_000_000 + Int64.random(in: -60_000...60_000, using: &rng)))
            })
            func makeEngine(_ name: String) -> SettingsSyncEngine {
                let clock = clocks[name] ?? ManualClock(1_000_000)
                return SettingsSyncEngine(node: NodeID(trusted: name), store: cloud.store(for: name), now: clock.closure)
            }
            var engines = Dictionary(uniqueKeysWithValues: names.map { ($0, makeEngine($0)) })
            for engine in engines.values { try await engine.load() }
            var registerWrites: [(HLCTimestamp, SettingValue)] = []
            var counterTotal: Int64 = 0
            var elementOps: [String: [(HLCTimestamp, Bool)]] = [:]

            for _ in 0..<60 {
                let name = Gen.pick(names, &rng)
                let engine = try XCTUnwrap(engines[name])
                switch Int.random(in: 0...10, using: &rng) {
                case 0:
                    let online = await cloud.isOnline(name)
                    await cloud.setOnline(!online, device: name)
                case 1, 2:
                    await cloud.sync(device: name)
                    let report = await engine.sync()
                    retirements += report.pull.events.filter {
                        if case .retiredShard = $0 { return true } else { return false }
                    }.count
                case 3:
                    let value = Gen.value(&rng)
                    registerWrites.append((try await engine.set(value, for: register), value))
                case 4:
                    let delta = Int64.random(in: -2...3, using: &rng)
                    try await engine.increment(counter, by: delta)
                    counterTotal += delta
                case 5:
                    let element = Gen.pick(["a", "b", "c"], &rng)
                    let add = Bool.random(using: &rng)
                    let stamp: HLCTimestamp
                    if add {
                        stamp = try await engine.insert(element, into: set)
                    } else {
                        stamp = try await engine.remove(element, from: set)
                    }
                    elementOps[element, default: []].append((stamp, add))
                case 6:
                    try XCTUnwrap(clocks[name]).advance(by: Int64.random(in: 0...5, using: &rng))
                case 7:
                    // Overlapping pull and push on one engine.
                    async let pulled = engine.pull()
                    async let pushed = try? engine.push()
                    _ = await (pulled, pushed)
                case 8:
                    // App relaunch: push (to the device's local store), then start a new engine.
                    _ = try await engine.push()
                    let relaunched = makeEngine(name)
                    try await relaunched.load()
                    engines[name] = relaunched
                    restarts += 1
                case 9:
                    // The store refreshes this device's view without the app pulling.
                    await cloud.sync(device: name)
                default:
                    if Int.random(in: 0...3, using: &rng) == 0 {
                        for clock in clocks.values { clock.advance(by: 31 * 24 * 60 * 60 * 1000) }
                    }
                }
            }

            for _ in 0..<2 {
                for name in names {
                    await cloud.setOnline(true, device: name)
                    await cloud.sync(device: name)
                    _ = try await XCTUnwrap(engines[name]).sync()
                }
            }

            let expectedRegister = registerWrites.max { $0.0 < $1.0 }?.1
            let expectedMembers = elementOps.compactMap { element, ops in
                ops.max { $0.0 < $1.0 }.flatMap { $0.1 ? element : nil }
            }.sorted()
            for name in names {
                let engine = try XCTUnwrap(engines[name])
                let context = "seed \(seed), device \(name)"
                let value = await engine.value(of: register)
                XCTAssertEqual(value, expectedRegister, context)
                let count = await engine.count(of: counter)
                XCTAssertEqual(count ?? 0, counterTotal, context)
                let members = await engine.members(of: set)
                XCTAssertEqual(members ?? [], expectedMembers, context)
            }
            let first = try await XCTUnwrap(engines["A"]).snapshot
            for name in names {
                let snapshot = try await XCTUnwrap(engines[name]).snapshot
                XCTAssertEqual(snapshot, first, "seed \(seed): \(name) differs from A")
            }
        }
        XCTAssertGreaterThan(retirements, 0, "the histories must exercise retirement")
        XCTAssertGreaterThan(restarts, 0, "the histories must exercise restarts")
    }

    func testAnEditMadeAfterSeeingAnotherWinsEvenWithASlowerClock() async throws {
        let fleet = try await Fleet(["A", "B"]).loaded()
        try fleet.clock("B").set(10_000_000)  // B's clock is far ahead
        try fleet.clock("A").set(1_000)
        try await fleet.engine("B").set(.text("dark"), for: appearance)
        try await fleet.syncAll()
        try await fleet.engine("A").set(.text("light"), for: appearance)  // A saw "dark" first
        try await fleet.syncAll()
        for name in fleet.names {
            let value = try await fleet.engine(name).value(of: appearance)
            XCTAssertEqual(value, .text("light"), name)
        }
    }

    func testWithoutObservingTheRemoteStampTheSlowClocksEditWouldLose() {
        // The counterfactual for the test above: a clock that never observed B's stamp.
        var unobserved = HybridLogicalClock(node: nodeID("A"))
        let aStamp = unobserved.tick(now: 1_000)
        let bStamp = HLCTimestamp(wallMillis: 10_000_000, counter: 0, node: nodeID("B"))
        let a = LWWRegister(value: .text("light"), stamp: aStamp)
        let b = LWWRegister(value: .text("dark"), stamp: bStamp)
        XCTAssertEqual(a.joined(with: b).value, .text("dark"))
    }

    func testAnOverriddenValueIsReportedOnTheDeviceThatLostIt() async throws {
        let fleet = try await Fleet(["A", "B"]).loaded()
        try fleet.clock("B").advance(by: 10)
        try await fleet.engine("A").set(.text("dark"), for: appearance)
        try await fleet.engine("B").set(.text("light"), for: appearance)
        _ = try await fleet.engine("B").push()
        await fleet.cloud.sync(device: "A")
        let report = try await fleet.engine("A").pull()
        XCTAssertEqual(report.events, [.overridden(field: appearance, previous: .text("dark"),
                                                   current: .text("light"), by: nodeID("B"))])
        let again = try await fleet.engine("A").pull()
        XCTAssertFalse(again.changed)
        XCTAssertEqual(again.events, [], "an override is reported once, not on every pull")
    }

    func testAKindConflictIsReportedOnTheDeviceThatHeldTheField() async throws {
        let fleet = try await Fleet(["A", "B"]).loaded()
        let field = fieldKey("layout")
        try await fleet.engine("A").set(.text("list"), for: field)
        _ = try await fleet.engine("A").push()
        try await fleet.engine("B").insert("grid", into: field)  // a newer app version: a set
        _ = try await fleet.engine("B").push()
        await fleet.cloud.sync(device: "A")
        let report = try await fleet.engine("A").pull()
        XCTAssertEqual(report.events, [.kindConflict(field: field, winner: .set)])
        let again = try await fleet.engine("A").pull()
        XCTAssertEqual(again.events, [], "reported once, not on every pull")
    }

    func testAClockFarAheadIsReported() async throws {
        let fleet = try await Fleet(["A", "B"]).loaded()
        try fleet.clock("B").advance(by: 3_600_000)
        try await fleet.engine("B").set(.bool(true), for: appearance)
        _ = try await fleet.engine("B").push()
        await fleet.cloud.sync(device: "A")
        let report = try await fleet.engine("A").pull()
        XCTAssertEqual(report.events, [.clockSkew(node: nodeID("B"), aheadByMillis: 3_600_000)])
    }

    func testPushIsANoOpWhenTheStoreAlreadyHoldsTheState() async throws {
        let fleet = try await Fleet(["A"]).loaded()
        let engine = try fleet.engine("A")
        let empty = try await engine.push()
        XCTAssertEqual(empty, .unchanged, "an install with no settings writes nothing")
        try await engine.set(.bool(true), for: appearance)
        guard case .written = try await engine.push() else { return XCTFail("expected a write") }
        let second = try await engine.push()
        XCTAssertEqual(second, .unchanged)
    }

    func testAFieldThisInstallNeverTouchedIsCarriedInItsOwnShard() async throws {
        let fleet = try await Fleet(["New", "Old"]).loaded()
        let future = fieldKey("future.layout")
        try await fleet.engine("New").set(.text("grid"), for: future)
        try await fleet.syncAll()
        try await fleet.engine("Old").set(.bool(true), for: appearance)
        _ = try await fleet.engine("Old").push()
        let server = await fleet.cloud.serverSnapshot()
        let data = try XCTUnwrap(server[ShardCodec.key(for: nodeID("Old"))])
        guard case let .shard(envelope) = ShardCodec.decode(data, key: ShardCodec.key(for: nodeID("Old"))) else {
            return XCTFail("expected Old's shard")
        }
        XCTAssertEqual(envelope.state.value(of: future), .text("grid"))
    }
}

final class EngineGuardTests: XCTestCase {
    let appearance = fieldKey("appearance")

    func testEditingAFieldAsTheWrongKindThrows() async throws {
        let engine = try await Fleet(["A"]).loaded().engine("A")
        try await engine.set(.bool(true), for: appearance)
        do {
            try await engine.increment(appearance)
            XCTFail("expected kindMismatch")
        } catch {
            XCTAssertEqual(error, .kindMismatch(field: appearance, existing: .register, attempted: .counter))
        }
    }

    func testEmptyAndOversizedSetElementsAreRejected() async throws {
        let engine = try await Fleet(["A"]).loaded().engine("A")
        let tags = fieldKey("tags")
        for bad in ["", String(repeating: "x", count: 65)] {
            do {
                try await engine.insert(bad, into: tags)
                XCTFail("expected invalidElement")
            } catch {
                XCTAssertEqual(error, .invalidElement(bad))
            }
        }
        let snapshot = await engine.snapshot
        XCTAssertEqual(snapshot, .empty)
    }

    func testAWriteThatWouldExceedTheByteQuotaIsRefusedAndNothingIsWritten() async throws {
        let policy = SyncPolicy(quota: QuotaPolicy(maxTotalBytes: 200, maxKeys: 10, reservedBytes: 0),
                                staleAfterMillis: 1_000, maxForwardSkewMillis: 1_000)
        let fleet = try await Fleet(["A"], policy: policy).loaded()
        let engine = try fleet.engine("A")
        try await engine.set(.text(String(repeating: "x", count: 300)), for: appearance)
        do {
            try await engine.push()
            XCTFail("expected quotaExceeded")
        } catch {
            guard case let .quotaExceeded(projected, limit) = error else { return XCTFail("\(error)") }
            XCTAssertGreaterThan(projected, limit)
            XCTAssertEqual(limit, 200)
        }
        let server = await fleet.cloud.serverSnapshot()
        XCTAssertTrue(server.isEmpty)
    }

    func testOtherKeysCountTowardsTheKeyLimit() async throws {
        let policy = SyncPolicy(quota: QuotaPolicy(maxTotalBytes: 1_000_000, maxKeys: 1, reservedBytes: 0),
                                staleAfterMillis: 1_000, maxForwardSkewMillis: 1_000)
        let fleet = try await Fleet(["A"], policy: policy).loaded()
        await fleet.cloud.store(for: "A").setData(Data("other".utf8), forKey: "app.otherKey")
        let engine = try fleet.engine("A")
        _ = await engine.pull()
        try await engine.set(.bool(true), for: appearance)
        do {
            try await engine.push()
            XCTFail("expected keyLimitExceeded")
        } catch {
            XCTAssertEqual(error, .keyLimitExceeded(projectedKeys: 2, limitKeys: 1))
        }
    }

    func testANewerFormatShardIsNeitherMergedNorDeletedEvenWhenStale() async throws {
        let policy = SyncPolicy(quota: .iCloudKeyValueStore, staleAfterMillis: 10, maxForwardSkewMillis: 1_000)
        let fleet = try await Fleet(["A"], policy: policy).loaded()
        let key = ShardCodec.key(for: nodeID("Z"))
        let payload = Data(#"{"formatVersion":7,"writtenAtMillis":0}"#.utf8)
        await fleet.cloud.store(for: "A").setData(payload, forKey: key)
        let engine = try fleet.engine("A")
        try await engine.set(.bool(true), for: appearance)
        _ = try await engine.push()
        try fleet.clock("A").advance(by: 1_000_000)
        // A rewrites its shard so it is fresh: retirement would be allowed if Z were readable.
        _ = try await engine.push()
        let report = await engine.pull()
        XCTAssertEqual(report.events, [.unreadableShard(key: key, reason: .newerFormat(7))])
        let server = await fleet.cloud.serverSnapshot()
        XCTAssertEqual(server[key], payload)
    }

    func testAccountChangeDropsLocalStateAndRequiresANewLoad() async throws {
        let fleet = try await Fleet(["A"]).loaded()
        let engine = try fleet.engine("A")
        try await engine.set(.bool(true), for: appearance)
        _ = try await engine.push()
        await engine.resetForAccountChange()
        let snapshot = await engine.snapshot
        XCTAssertEqual(snapshot, .empty)
        do {
            try await engine.set(.bool(false), for: appearance)
            XCTFail("expected notLoaded: the new account's own key has not been read")
        } catch {
            XCTAssertEqual(error, .notLoaded)
        }
        // Simulate the new account holding nothing under this install's key.
        let key = ShardCodec.key(for: nodeID("A"))
        await fleet.cloud.store(for: "A").removeValue(forKey: key)
        try await engine.load()
        // Nothing to write: an engine that still believed its old shard was stored would write
        // an empty shard here.
        let outcome = try await engine.push()
        XCTAssertEqual(outcome, .unchanged)
        let server = await fleet.cloud.serverSnapshot()
        XCTAssertNil(server[key])
    }

    func testAPushWhoseLoadSpansAnAccountChangeIsWithdrawnAndWritesNothing() async throws {
        let cloud = SimulatedKeyValueCloud()
        let key = ShardCodec.key(for: nodeID("A"))
        let old = SettingsSyncEngine(node: nodeID("A"), store: cloud.store(for: "A"))
        try await old.load()
        try await old.set(.text("before"), for: appearance)
        _ = try await old.push()
        let before = await cloud.serverSnapshot()

        let gate = BlockingStore(inner: cloud.store(for: "A"), blocking: .read)
        let engine = SettingsSyncEngine(node: nodeID("A"), store: gate)
        let push = Task { try await engine.push() }
        await waitUntil { await gate.isBlocked }
        await engine.resetForAccountChange()
        await gate.open()
        let outcome = try await push.value
        XCTAssertEqual(outcome, .withdrawnAfterAccountChange)
        let after = await cloud.serverSnapshot()
        XCTAssertEqual(after[key], before[key], "nothing written, nothing deleted")
    }

    func testAPullAfterAnAccountChangeWaitsForTheWithdrawalAndSeesNoOldAccountData() async throws {
        let cloud = SimulatedKeyValueCloud()
        let gate = BlockingStore(inner: cloud.store(for: "A"), blocking: .write)
        let engine = SettingsSyncEngine(node: nodeID("A"), store: gate)
        try await engine.load()
        try await engine.set(.text("old-account"), for: appearance)
        let push = Task { try await engine.push() }
        await waitUntil { await gate.isBlocked }   // the old account's write has landed
        await engine.resetForAccountChange()
        let pull = Task { await engine.pull() }    // the app's sync() after the switch
        await waitUntil { await engine.pullsThatWaited >= 1 }
        await gate.open()
        _ = try await push.value
        _ = await pull.value
        let snapshot = await engine.snapshot
        XCTAssertEqual(snapshot, .empty, "the new account must not inherit the withdrawn write")
    }

    func testAWithdrawalLeavesTheKeyAloneIfItNoLongerHoldsThisPushsBytes() async throws {
        let cloud = SimulatedKeyValueCloud()
        let key = ShardCodec.key(for: nodeID("A"))
        let gate = BlockingStore(inner: cloud.store(for: "A"), blocking: .write)
        let engine = SettingsSyncEngine(node: nodeID("A"), store: gate)
        try await engine.load()
        try await engine.set(.text("old-account"), for: appearance)
        let push = Task { try await engine.push() }
        await waitUntil { await gate.isBlocked }
        let other = Data("written by someone else".utf8)
        await cloud.store(for: "A").setData(other, forKey: key)
        await engine.resetForAccountChange()
        await gate.open()
        let outcome = try await push.value
        XCTAssertEqual(outcome, .withdrawnAfterAccountChange)
        let server = await cloud.serverSnapshot()
        XCTAssertEqual(server[key], other)
    }

    func testALoadAfterAnAccountChangeWaitsForTheWithdrawalAndSeesNoOldAccountData() async throws {
        let cloud = SimulatedKeyValueCloud()
        let key = ShardCodec.key(for: nodeID("A"))
        let gate = BlockingStore(inner: cloud.store(for: "A"), blocking: .write)
        let engine = SettingsSyncEngine(node: nodeID("A"), store: gate)
        try await engine.load()
        try await engine.set(.text("old-account"), for: appearance)
        let push = Task { try await engine.push() }
        await waitUntil { await gate.isBlocked }   // the old account's write has landed
        await engine.resetForAccountChange()
        let load = Task { try await engine.load() }
        await waitUntil { await engine.pullsThatWaited >= 1 }
        await gate.open()
        _ = try await push.value
        try await load.value
        let snapshot = await engine.snapshot
        XCTAssertEqual(snapshot, .empty, "the new account must not inherit the withdrawn write")
        let outcome = try await engine.push()
        XCTAssertEqual(outcome, .unchanged)
        let server = await cloud.serverSnapshot()
        XCTAssertNil(server[key])
    }

    func testAPushBeforeAnyPullCountsOtherKeysBytes() async throws {
        let cloud = SimulatedKeyValueCloud()
        await cloud.store(for: "A").setData(Data(repeating: 0x41, count: 300), forKey: "app.otherKey")
        let policy = SyncPolicy(quota: QuotaPolicy(maxTotalBytes: 400, maxKeys: 10, reservedBytes: 0),
                                staleAfterMillis: 1_000, maxForwardSkewMillis: 1_000)
        let engine = SettingsSyncEngine(node: nodeID("A"), store: cloud.store(for: "A"), policy: policy)
        try await engine.load()
        try await engine.set(.bool(true), for: appearance)  // the shard alone is well under 400 bytes
        do {
            try await engine.push()
            XCTFail("expected quotaExceeded from the other key's bytes")
        } catch {
            guard case let .quotaExceeded(projected, limit) = error else { return XCTFail("\(error)") }
            XCTAssertGreaterThan(projected, 300)
            XCTAssertEqual(limit, 400)
        }
    }

    func testARetirementWhoseReReadSpansAnAccountChangeDeletesNothing() async throws {
        let cloud = SimulatedKeyValueCloud()
        let clock = ManualClock(1_000_000)
        let day: Int64 = 24 * 60 * 60 * 1000
        let c = SettingsSyncEngine(node: nodeID("C"), store: cloud.store(for: "C"), now: clock.closure)
        try await c.load()
        try await c.set(.bool(true), for: appearance)
        _ = try await c.push()
        clock.advance(by: 31 * day)
        let cKey = ShardCodec.key(for: nodeID("C"))
        // Blocks the second armed read of C's key: the plan reads it once, the re-read is second.
        let gate = BlockingStore(inner: cloud.store(for: "A"), blocking: .read, armed: false,
                                 readKey: cKey, readOccurrence: 2)
        let a = SettingsSyncEngine(node: nodeID("A"), store: gate, now: clock.closure)
        await cloud.sync(device: "A")
        _ = await a.sync()
        await gate.arm()
        let pull = Task { await a.pull() }
        await waitUntil { await gate.isBlocked }
        await a.resetForAccountChange()
        await gate.open()
        let report = await pull.value
        XCTAssertTrue(report.abandoned)
        let server = await cloud.serverSnapshot()
        XCTAssertNotNil(server[cKey], "the victim must survive")
    }

    func testALoadThatSpansAnAccountChangeThrowsAndKeepsNothingFromTheOldAccount() async throws {
        let cloud = SimulatedKeyValueCloud()
        let old = SettingsSyncEngine(node: nodeID("A"), store: cloud.store(for: "A"))
        try await old.load()
        try await old.set(.text("old-account"), for: appearance)
        _ = try await old.push()

        let gate = BlockingStore(inner: cloud.store(for: "A"), blocking: .read)
        let engine = SettingsSyncEngine(node: nodeID("A"), store: gate)
        let load = Task { () -> SyncError? in
            do throws(SyncError) { try await engine.load(); return nil } catch { return error }
        }
        await waitUntil { await gate.isBlocked }
        await engine.resetForAccountChange()
        await gate.open()
        let error = await load.value
        XCTAssertEqual(error, SyncError.accountChanged)
        let snapshot = await engine.snapshot
        XCTAssertEqual(snapshot, .empty)
    }

    func testARetirementThatSpansAnAccountChangeReportsTheWholePullAsAbandoned() async throws {
        let cloud = SimulatedKeyValueCloud()
        let clock = ManualClock(1_000_000)
        let day: Int64 = 24 * 60 * 60 * 1000
        // C writes, A absorbs it, then A is fresh and C stale.
        let c = SettingsSyncEngine(node: nodeID("C"), store: cloud.store(for: "C"), now: clock.closure)
        try await c.load()
        try await c.set(.bool(true), for: appearance)
        _ = try await c.push()
        clock.advance(by: 31 * day)
        let gate = BlockingStore(inner: cloud.store(for: "A"), blocking: .remove, armed: false)
        let a = SettingsSyncEngine(node: nodeID("A"), store: gate, now: clock.closure)
        await cloud.sync(device: "A")
        _ = await a.sync()  // A's shard now dominates C's; no retirement yet (A's shard was absent)
        await gate.arm()
        let pull = Task { await a.pull() }
        await waitUntil { await gate.isBlocked }
        await a.resetForAccountChange()
        await gate.open()
        let report = await pull.value
        XCTAssertTrue(report.abandoned)
    }

    func testAWriteInFlightDuringAnAccountChangeIsWithdrawn() async throws {
        let cloud = SimulatedKeyValueCloud()
        let gate = BlockingStore(inner: cloud.store(for: "A"), blocking: .write)
        let engine = SettingsSyncEngine(node: nodeID("A"), store: gate)
        try await engine.load()
        try await engine.set(.bool(true), for: appearance)
        let push = Task { try await engine.push() }
        await waitUntil { await gate.isBlocked }
        let landed = await cloud.serverSnapshot()
        XCTAssertNotNil(landed[ShardCodec.key(for: nodeID("A"))], "the write reached the store")
        await engine.resetForAccountChange()
        await gate.open()
        let outcome = try await push.value
        XCTAssertEqual(outcome, .withdrawnAfterAccountChange)
        let after = await cloud.serverSnapshot()
        XCTAssertNil(after[ShardCodec.key(for: nodeID("A"))], "the write was taken back")
    }

    func testAPullThatReadTheOldAccountDiscardsWhatItRead() async throws {
        let cloud = SimulatedKeyValueCloud()
        let otherEngine = SettingsSyncEngine(node: nodeID("B"), store: cloud.store(for: "A"))
        try await otherEngine.load()
        try await otherEngine.set(.text("old-account"), for: appearance)
        _ = try await otherEngine.push()

        let gate = BlockingStore(inner: cloud.store(for: "A"), blocking: .keys)
        let engine = SettingsSyncEngine(node: nodeID("A"), store: gate)
        try await engine.load()
        let pull = Task { await engine.pull() }
        await waitUntil { await gate.isBlocked }
        await engine.resetForAccountChange()
        await gate.open()
        let report = await pull.value
        XCTAssertTrue(report.abandoned)
        let snapshot = await engine.snapshot
        XCTAssertEqual(snapshot, .empty, "nothing read before the switch reaches the new account's state")
    }

    func testConcurrentEditsAndPushesNeverMakeTheShardGoBackwards() async throws {
        let cloud = SimulatedKeyValueCloud()
        let owner = nodeID("A")
        let recorder = RecordingStore(inner: cloud.store(for: "A"), owner: owner)
        let engine = SettingsSyncEngine(node: owner, store: recorder)
        try await engine.load()
        let counter = fieldKey("count")
        let tags = fieldKey("tags")

        // One push is in flight, blocked inside its write.
        try await engine.increment(counter)
        let first = Task { try await engine.push() }
        await waitUntil { await recorder.isBlocked }

        // 59 more tasks edit and push while that write is in flight.
        let others = Task {
            try await withThrowingTaskGroup(of: PushOutcome.self) { group in
                for index in 1..<60 {
                    group.addTask {
                        if index.isMultiple(of: 2) {
                            try await engine.increment(counter)
                        } else {
                            try await engine.insert("t\(index)", into: tags)
                        }
                        return try await engine.push()
                    }
                }
                var collected: [PushOutcome] = []
                for try await outcome in group { collected.append(outcome) }
                return collected
            }
        }
        await waitUntil { await engine.pushesThatWaited >= 59 }
        await recorder.open()
        _ = try await first.value
        let outcomes = try await others.value
        XCTAssertEqual(outcomes.count, 59)

        let written = await recorder.writtenStates
        XCTAssertGreaterThanOrEqual(written.count, 2, "the in-flight push must write again for the waiting edits")
        XCTAssertTrue(isMonotone(written), "every write must contain the one before it")
        let final = await engine.snapshot
        XCTAssertEqual(written.last, final)
        XCTAssertEqual(final.count(of: counter), 30)
        XCTAssertEqual(final.members(of: tags)?.count, 30)
    }

    func testARelaunchedEngineNeverShrinksItsOwnShard() async throws {
        let cloud = SimulatedKeyValueCloud()
        let a = nodeID("A")
        let tags = fieldKey("tags")
        let first = SettingsSyncEngine(node: a, store: cloud.store(for: "A"))
        try await first.load()
        try await first.set(.text("dark"), for: appearance)
        _ = try await first.push()
        let serverBefore = await cloud.serverSnapshot()
        let before = try XCTUnwrap(Self.decodedShard(serverBefore, node: a))

        // App relaunch: a new engine on the same install edits and pushes before any pull.
        let second = SettingsSyncEngine(node: a, store: cloud.store(for: "A"))
        try await second.load()
        try await second.insert("mentions", into: tags)
        _ = try await second.push()
        let serverAfter = await cloud.serverSnapshot()
        let after = try XCTUnwrap(Self.decodedShard(serverAfter, node: a))
        XCTAssertTrue(after.dominates(before), "the relaunched engine must not drop what the shard held")
        XCTAssertEqual(after.value(of: appearance), .text("dark"))
        XCTAssertEqual(after.members(of: tags), ["mentions"])
    }

    func testAnOwnShardWrittenByANewerVersionIsNeverOverwritten() async throws {
        let cloud = SimulatedKeyValueCloud()
        let payload = Data(#"{"formatVersion":9}"#.utf8)
        await cloud.store(for: "A").setData(payload, forKey: ShardCodec.key(for: nodeID("A")))
        let engine = SettingsSyncEngine(node: nodeID("A"), store: cloud.store(for: "A"))
        do {
            try await engine.load()
            XCTFail("expected ownShardWrittenByNewerVersion")
        } catch {
            XCTAssertEqual(error, .ownShardWrittenByNewerVersion(9))
        }
        _ = await engine.pull()  // a pull reports it and still does not unlock edits
        do {
            try await engine.set(.bool(true), for: appearance)
            XCTFail("expected notLoaded")
        } catch {
            XCTAssertEqual(error, .notLoaded)
        }
        do {
            try await engine.push()
            XCTFail("expected ownShardWrittenByNewerVersion")
        } catch {
            XCTAssertEqual(error, .ownShardWrittenByNewerVersion(9))
        }
        let server = await cloud.serverSnapshot()
        XCTAssertEqual(server[ShardCodec.key(for: nodeID("A"))], payload)
    }

    func testEditsAreRefusedUntilTheEngineHasReadItsOwnKey() async throws {
        let cloud = SimulatedKeyValueCloud()
        let engine = SettingsSyncEngine(node: nodeID("A"), store: cloud.store(for: "A"))
        do {
            try await engine.increment(fieldKey("count"))
            XCTFail("expected notLoaded")
        } catch {
            XCTAssertEqual(error, .notLoaded)
        }
        _ = await engine.pull()
        try await engine.increment(fieldKey("count"))
        let count = await engine.count(of: fieldKey("count"))
        XCTAssertEqual(count, 1)
    }

    func testAFirstPullAfterARelaunchReportsOverridesOfThisInstallsValues() async throws {
        let fleet = try await Fleet(["A", "B"]).loaded()
        let mode = fieldKey("mode")
        let a = try fleet.engine("A")
        try await a.set(.bool(true), for: appearance)
        try await a.set(.text("light"), for: mode)
        _ = try await a.push()
        await fleet.cloud.sync(device: "A")
        try fleet.clock("B").advance(by: 10)
        let b = try fleet.engine("B")
        try await b.set(.bool(false), for: appearance)
        try await b.increment(mode)
        _ = try await b.push()
        await fleet.cloud.sync(device: "B")
        await fleet.cloud.sync(device: "A")

        // App relaunch on A: the new engine's first call is a pull, with nothing in memory yet.
        let relaunched = SettingsSyncEngine(node: nodeID("A"), store: fleet.cloud.store(for: "A"),
                                            now: try fleet.clock("A").closure)
        let report = await relaunched.pull()
        XCTAssertTrue(report.events.contains(.overridden(field: appearance, previous: .bool(true),
                                                         current: .bool(false), by: nodeID("B"))),
                      "got \(report.events)")
        // A counter outranks a register in the kind order, so B's counter wins over A's text.
        XCTAssertTrue(report.events.contains(.kindConflict(field: mode, winner: .counter)), "got \(report.events)")
    }

    func testARelaunchedEngineKeepsCountingFromItsOwnTally() async throws {
        let cloud = SimulatedKeyValueCloud()
        let counter = fieldKey("count")
        let first = SettingsSyncEngine(node: nodeID("A"), store: cloud.store(for: "A"))
        try await first.load()
        try await first.increment(counter, by: 5)
        _ = try await first.push()
        let second = SettingsSyncEngine(node: nodeID("A"), store: cloud.store(for: "A"))
        try await second.load()
        try await second.increment(counter)
        _ = try await second.push()
        let count = await second.count(of: counter)
        XCTAssertEqual(count, 6, "a relaunch must not restart this install's tally at zero")
    }

    func testAnUnchangedShardIsRewrittenOnlyOnceItIsHalfwayToStale() async throws {
        let policy = SyncPolicy(quota: .iCloudKeyValueStore, staleAfterMillis: 1_000, maxForwardSkewMillis: 1_000)
        let fleet = try await Fleet(["A"], policy: policy).loaded()
        let engine = try fleet.engine("A")
        try await engine.set(.bool(true), for: appearance)
        _ = try await engine.push()
        try fleet.clock("A").advance(by: 400)
        let early = try await engine.push()
        XCTAssertEqual(early, .unchanged)
        try fleet.clock("A").advance(by: 200)  // 600 ms > 1_000 / 2
        guard case .written = try await engine.push() else { return XCTFail("expected a heartbeat write") }
        let after = try await engine.push()
        XCTAssertEqual(after, .unchanged)
    }

    func testAShardWithTimestampsFarInTheFutureIsNotMergedUntilTimeCatchesUp() async throws {
        let fleet = try await Fleet(["A", "B"]).loaded()
        let twoDays: Int64 = 2 * 24 * 60 * 60 * 1000
        try fleet.clock("B").advance(by: twoDays)
        try await fleet.engine("B").set(.text("future"), for: appearance)
        _ = try await fleet.engine("B").push()
        await fleet.cloud.sync(device: "A")
        let report = try await fleet.engine("A").pull()
        XCTAssertEqual(report.events, [.unreadableShard(key: ShardCodec.key(for: nodeID("B")), reason: .timestampsTooFarAhead)])
        let before = try await fleet.engine("A").value(of: appearance)
        XCTAssertNil(before)
        try fleet.clock("A").advance(by: twoDays)
        _ = try await fleet.engine("A").pull()
        let after = try await fleet.engine("A").value(of: appearance)
        XCTAssertEqual(after, .text("future"))
    }

    func testSyncKeepsThePullReportWhenThePushFails() async throws {
        let cloud = SimulatedKeyValueCloud()
        let roomy = SettingsSyncEngine(node: nodeID("B"), store: cloud.store(for: "B"))
        try await roomy.load()
        try await roomy.set(.text("x"), for: appearance)
        _ = try await roomy.push()

        let tight = SyncPolicy(quota: QuotaPolicy(maxTotalBytes: 400, maxKeys: 10, reservedBytes: 0),
                               staleAfterMillis: 1_000, maxForwardSkewMillis: 1_000)
        let engine = SettingsSyncEngine(node: nodeID("A"), store: cloud.store(for: "A"), policy: tight)
        await cloud.sync(device: "A")
        try await engine.load()
        try await engine.set(.text(String(repeating: "y", count: 400)), for: fieldKey("big"))
        let report = await engine.sync()
        XCTAssertEqual(report.pull.shardsMerged, 1)
        guard case .failure(.quotaExceeded) = report.push else { return XCTFail("expected quotaExceeded, got \(report.push)") }
    }

    func testAShardFromANewerVersionWithAnUnknownCaseIsCorruptAndLeftAlone() async throws {
        let policy = SyncPolicy(quota: .iCloudKeyValueStore, staleAfterMillis: 10, maxForwardSkewMillis: 1_000)
        let fleet = try await Fleet(["A"], policy: policy).loaded()
        let key = ShardCodec.key(for: nodeID("Z"))
        // formatVersion 1, but a FieldState case this version does not know.
        let payload = Data(#"{"formatVersion":1,"node":"Z","writtenAtMillis":0,"state":{"fields":{"appearance":{"vector":{}}}}}"#.utf8)
        await fleet.cloud.store(for: "A").setData(payload, forKey: key)
        let engine = try fleet.engine("A")
        try await engine.set(.bool(true), for: appearance)
        _ = try await engine.push()
        // Z's shard is long stale and A's is fresh, so only "unreadable" keeps Z from retirement.
        try fleet.clock("A").advance(by: 1_000_000)
        _ = try await engine.push()
        let report = await engine.pull()
        XCTAssertEqual(report.events, [.unreadableShard(key: key, reason: .corrupt)])
        XCTAssertEqual(report.shardsMerged, 1, "only A's own shard is merged")
        let server = await fleet.cloud.serverSnapshot()
        XCTAssertEqual(server[key], payload)
    }

    static func decodedShard(_ server: [String: Data], node: NodeID) -> SettingsState? {
        let key = ShardCodec.key(for: node)
        guard let data = server[key], case let .shard(envelope) = ShardCodec.decode(data, key: key) else { return nil }
        return envelope.state
    }

    func testARelaunchAfterTheClockWasSetBackKeepsItsOwnFarFutureShard() async throws {
        let cloud = SimulatedKeyValueCloud()
        let twoDays: Int64 = 2 * 24 * 60 * 60 * 1000
        let clock = ManualClock(1_000_000 + twoDays)  // the user set the clock forward
        let first = SettingsSyncEngine(node: nodeID("A"), store: cloud.store(for: "A"), now: clock.closure)
        try await first.load()
        try await first.set(.text("written-in-the-future"), for: appearance)
        _ = try await first.push()
        let serverBefore = await cloud.serverSnapshot()
        let before = try XCTUnwrap(Self.decodedShard(serverBefore, node: nodeID("A")))

        clock.set(1_000_000)  // ... and back, then relaunched; the README's launch path is sync()
        let relaunched = SettingsSyncEngine(node: nodeID("A"), store: cloud.store(for: "A"), now: clock.closure)
        _ = await relaunched.sync()
        try await relaunched.increment(fieldKey("count"))
        _ = try await relaunched.push()
        let serverAfter = await cloud.serverSnapshot()
        let after = try XCTUnwrap(Self.decodedShard(serverAfter, node: nodeID("A")))
        XCTAssertTrue(after.dominates(before), "an install's own shard is always merged, whatever its timestamps")
    }

    func testNoRetirementFromAViewThatIsNotCurrent() async throws {
        let day: Int64 = 24 * 60 * 60 * 1000
        let fleet = try await Fleet(["A", "C"]).loaded()
        try await fleet.engine("C").set(.bool(true), for: appearance)
        try await fleet.syncAll()
        try fleet.clock("A").advance(by: 31 * day)
        _ = try await fleet.engine("A").push()  // A fresh, C stale and dominated
        // C rewrites its shard on the server after A's view was last refreshed.
        try fleet.clock("C").advance(by: 31 * day)
        try await fleet.engine("C").insert("new", into: fieldKey("tags"))
        _ = try await fleet.engine("C").push()
        let report = try await fleet.engine("A").pull()  // A's view is now behind the server
        XCTAssertFalse(report.events.contains { if case .retiredShard = $0 { return true } else { return false } })
        let server = await fleet.cloud.serverSnapshot()
        XCTAssertNotNil(server[ShardCodec.key(for: nodeID("C"))])
    }

    func testAVictimRewrittenBetweenPlanAndDeleteIsKept() async throws {
        let day: Int64 = 24 * 60 * 60 * 1000
        let cloud = SimulatedKeyValueCloud()
        let clock = ManualClock(1_000_000)
        let c = SettingsSyncEngine(node: nodeID("C"), store: cloud.store(for: "C"), now: clock.closure)
        try await c.load()
        try await c.set(.bool(true), for: appearance)
        _ = try await c.push()
        let cKey = ShardCodec.key(for: nodeID("C"))
        clock.advance(by: 31 * day)
        await cloud.sync(device: "A")
        let rewritten = try ShardCodec.encode(ShardEnvelope(node: nodeID("C"), writtenAtMillis: clock.now, state: .empty))
        let store = RewrittenUnderneathStore(inner: cloud.store(for: "A"), key: cKey, rewritten: rewritten)
        let a = SettingsSyncEngine(node: nodeID("A"), store: store, now: clock.closure)
        _ = await a.sync()   // A's shard now dominates C's
        await store.arm()    // the plan reads C's real shard; the re-read before deleting sees a rewrite
        let report = await a.pull()
        XCTAssertFalse(report.events.contains { if case .retiredShard = $0 { return true } else { return false } })
        let server = await cloud.serverSnapshot()
        XCTAssertNotNil(server[cKey])
    }

    func testTextIsStoredInNormalizationFormC() async throws {
        let engine = try await Fleet(["A"]).loaded().engine("A")
        let decomposed = "Cafe\u{301}"  // "Café" with a combining accent
        try await engine.set(.text(decomposed), for: appearance)
        try await engine.insert(decomposed, into: fieldKey("tags"))
        let value = await engine.value(of: appearance)
        guard case let .text(stored)? = value else { return XCTFail("expected text") }
        XCTAssertEqual(Array(stored.utf8), Array("Caf\u{E9}".utf8))
        let members = await engine.members(of: fieldKey("tags"))
        XCTAssertEqual(members.map { $0.map { Array($0.utf8) } }, [Array("Caf\u{E9}".utf8)])
    }

    func testMonotonicityCheckRejectsARegression() {
        let a = nodeID("A")
        let small = SettingsState(fields: [appearance: .counter(PNCounter().adding(1, by: a))])
        let big = SettingsState(fields: [appearance: .counter(PNCounter().adding(2, by: a))])
        XCTAssertTrue(isMonotone([small, big]))
        XCTAssertFalse(isMonotone([big, small]))
    }
}
