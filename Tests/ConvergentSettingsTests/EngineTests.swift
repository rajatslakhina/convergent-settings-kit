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
        let fleet = Fleet(["iPhone", "iPad", "Mac"])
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

    func testRandomOfflineHistoriesConvergeToTheJoinOfEveryEdit() async throws {
        let register = fieldKey("f1")
        let counter = fieldKey("f2")
        let set = fieldKey("f3")
        for seed in UInt64(0)..<40 {
            let fleet = Fleet(["A", "B", "C"])
            var rng = SplitMix64(seed: seed)
            var oracle = SettingsState.empty
            for _ in 0..<40 {
                let name = Gen.pick(fleet.names, &rng)
                let engine = try fleet.engine(name)
                switch Int.random(in: 0...5, using: &rng) {
                case 0:
                    let online = await fleet.cloud.isOnline(name)
                    await fleet.cloud.setOnline(!online, device: name)
                case 1:
                    await fleet.cloud.sync(device: name)
                    _ = try await engine.sync()
                case 2:
                    try await engine.set(Gen.value(&rng), for: register)
                case 3:
                    try await engine.increment(counter, by: Int64.random(in: -2...3, using: &rng))
                case 4:
                    let element = Gen.pick(["a", "b", "c"], &rng)
                    if Bool.random(using: &rng) {
                        try await engine.insert(element, into: set)
                    } else {
                        try await engine.remove(element, from: set)
                    }
                default:
                    try fleet.clock(name).advance(by: Int64.random(in: 0...5, using: &rng))
                }
                oracle = oracle.joined(with: await engine.snapshot)
            }
            try await fleet.syncAll()
            for name in fleet.names {
                let snapshot = try await fleet.engine(name).snapshot
                XCTAssertEqual(snapshot, oracle, "seed \(seed), device \(name)")
            }
        }
    }

    func testAnEditMadeAfterSeeingAnotherWinsEvenWithASlowerClock() async throws {
        let fleet = Fleet(["A", "B"])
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
        let fleet = Fleet(["A", "B"])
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

    func testAClockFarAheadIsReported() async throws {
        let fleet = Fleet(["A", "B"])
        try fleet.clock("B").advance(by: 3_600_000)
        try await fleet.engine("B").set(.bool(true), for: appearance)
        _ = try await fleet.engine("B").push()
        await fleet.cloud.sync(device: "A")
        let report = try await fleet.engine("A").pull()
        XCTAssertEqual(report.events, [.clockSkew(node: nodeID("B"), aheadByMillis: 3_600_000)])
    }

    func testPushIsANoOpWhenTheStoreAlreadyHoldsTheState() async throws {
        let fleet = Fleet(["A"])
        let engine = try fleet.engine("A")
        let empty = try await engine.push()
        XCTAssertEqual(empty, .unchanged, "an install with no settings writes nothing")
        try await engine.set(.bool(true), for: appearance)
        guard case .written = try await engine.push() else { return XCTFail("expected a write") }
        let second = try await engine.push()
        XCTAssertEqual(second, .unchanged)
    }

    func testFieldsThisVersionNeverReadsArePreservedOnRewrite() async throws {
        let fleet = Fleet(["New", "Old"])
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
        let engine = try Fleet(["A"]).engine("A")
        try await engine.set(.bool(true), for: appearance)
        do {
            try await engine.increment(appearance)
            XCTFail("expected kindMismatch")
        } catch {
            XCTAssertEqual(error, .kindMismatch(field: appearance, existing: .register, attempted: .counter))
        }
    }

    func testEmptyAndOversizedSetElementsAreRejected() async throws {
        let engine = try Fleet(["A"]).engine("A")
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
        let fleet = Fleet(["A"], policy: policy)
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
        let fleet = Fleet(["A"], policy: policy)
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
        let fleet = Fleet(["A"], policy: policy)
        let key = ShardCodec.key(for: nodeID("Z"))
        let payload = Data(#"{"formatVersion":7,"writtenAtMillis":0}"#.utf8)
        await fleet.cloud.store(for: "A").setData(payload, forKey: key)
        let engine = try fleet.engine("A")
        try await engine.set(.bool(true), for: appearance)
        _ = try await engine.push()
        try fleet.clock("A").advance(by: 1_000_000)
        let report = await engine.pull()
        XCTAssertEqual(report.events, [.unreadableShard(key: key, reason: .newerFormat(7))])
        let server = await fleet.cloud.serverSnapshot()
        XCTAssertEqual(server[key], payload)
    }

    func testAccountChangeDropsLocalState() async throws {
        let engine = try Fleet(["A"]).engine("A")
        try await engine.set(.bool(true), for: appearance)
        await engine.resetForAccountChange()
        let snapshot = await engine.snapshot
        XCTAssertEqual(snapshot, .empty)
        let outcome = try await engine.push()
        XCTAssertEqual(outcome, .unchanged)
    }

    func testAWriteInFlightDuringAnAccountChangeIsWithdrawn() async throws {
        let cloud = SimulatedKeyValueCloud()
        let gate = GatedStore(inner: cloud.store(for: "A"))
        let engine = SettingsSyncEngine(node: nodeID("A"), store: gate)
        try await engine.set(.bool(true), for: appearance)
        let push = Task { try await engine.push() }
        await waitUntil { await gate.hasBlockedWrite }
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
        try await otherEngine.set(.text("old-account"), for: appearance)
        _ = try await otherEngine.push()

        let gate = GatedReadStore(inner: cloud.store(for: "A"))
        let engine = SettingsSyncEngine(node: nodeID("A"), store: gate)
        let pull = Task { await engine.pull() }
        await waitUntil { await gate.hasBlockedRead }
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
        let counter = fieldKey("count")
        let tags = fieldKey("tags")

        let outcomes = try await withThrowingTaskGroup(of: PushOutcome.self) { group in
            for index in 0..<60 {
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
        _ = try await engine.push()

        let written = await recorder.writtenStates
        XCTAssertGreaterThan(written.count, 1)
        XCTAssertTrue(outcomes.contains(.coalesced), "pushes must actually have overlapped")
        XCTAssertTrue(isMonotone(written), "every write must contain the one before it")
        let final = await engine.snapshot
        XCTAssertEqual(written.last, final)
        XCTAssertEqual(final.count(of: counter), 30)
        XCTAssertEqual(final.members(of: tags)?.count, 30)
    }

    func testMonotonicityCheckRejectsARegression() {
        let a = nodeID("A")
        let small = SettingsState(fields: [appearance: .counter(PNCounter().adding(1, by: a))])
        let big = SettingsState(fields: [appearance: .counter(PNCounter().adding(2, by: a))])
        XCTAssertTrue(isMonotone([small, big]))
        XCTAssertFalse(isMonotone([big, small]))
    }
}
