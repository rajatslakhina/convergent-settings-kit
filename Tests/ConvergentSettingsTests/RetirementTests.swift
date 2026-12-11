import XCTest
@testable import ConvergentSettings

final class RetirementTests: XCTestCase {
    private let day: Int64 = 24 * 60 * 60 * 1000
    private let staleAfter: Int64 = 30 * 24 * 60 * 60 * 1000

    private func shard(_ raw: String, writtenAt: Int64, _ state: SettingsState) -> ShardEnvelope {
        ShardEnvelope(node: nodeID(raw), writtenAtMillis: writtenAt, state: state)
    }

    private func counterState(_ pairs: [(String, Int64)]) -> SettingsState {
        var counter = PNCounter()
        for (raw, amount) in pairs { counter = counter.adding(amount, by: nodeID(raw)) }
        return SettingsState(fields: [fieldKey("count"): .counter(counter)])
    }

    func testAStaleShardDominatedByALiveShardIsRetired() {
        let now = 100 * day
        let old = shard("C", writtenAt: now - 40 * day, counterState([("C", 1)]))
        let live = shard("A", writtenAt: now - day, counterState([("A", 2), ("C", 1)]))
        let plan = SettingsSyncEngine.retirementPlan(shards: [old, live], owner: nodeID("B"), now: now,
                                                     staleAfterMillis: staleAfter)
        XCTAssertEqual(plan, [.init(victim: nodeID("C"), dominator: nodeID("A"))])
    }

    func testAStaleShardWithInformationNoLiveShardHasIsKept() {
        let now = 100 * day
        let old = shard("C", writtenAt: now - 40 * day, counterState([("C", 5)]))
        let live = shard("A", writtenAt: now - day, counterState([("A", 2), ("C", 1)]))
        XCTAssertEqual(SettingsSyncEngine.retirementPlan(shards: [old, live], owner: nodeID("B"), now: now,
                                                         staleAfterMillis: staleAfter), [])
    }

    func testAFreshDominatedShardIsKept() {
        let now = 100 * day
        let fresh = shard("C", writtenAt: now - day, counterState([("C", 1)]))
        let live = shard("A", writtenAt: now - day, counterState([("A", 2), ("C", 1)]))
        XCTAssertEqual(SettingsSyncEngine.retirementPlan(shards: [fresh, live], owner: nodeID("B"), now: now,
                                                         staleAfterMillis: staleAfter), [])
    }

    func testTwoEqualStaleShardsDoNotRetireEachOther() {
        let now = 100 * day
        let state = counterState([("C", 1), ("D", 1)])
        let c = shard("C", writtenAt: now - 40 * day, state)
        let d = shard("D", writtenAt: now - 40 * day, state)
        XCTAssertEqual(SettingsSyncEngine.retirementPlan(shards: [c, d], owner: nodeID("B"), now: now,
                                                         staleAfterMillis: staleAfter), [])
    }

    func testAStaleOwnShardDoesNotCountAsADominator() {
        let now = 100 * day
        let mine = shard("B", writtenAt: now - 90 * day, counterState([("B", 1), ("C", 1)]))
        let old = shard("C", writtenAt: now - 40 * day, counterState([("C", 1)]))
        XCTAssertEqual(SettingsSyncEngine.retirementPlan(shards: [mine, old], owner: nodeID("B"), now: now,
                                                         staleAfterMillis: staleAfter), [])
    }

    func testTheOwnersShardIsNeverRetiredEvenWhenStaleAndDominated() {
        let now = 100 * day
        let mine = shard("B", writtenAt: now - 40 * day, counterState([("B", 1)]))
        let fresh = shard("A", writtenAt: now - day, counterState([("A", 1), ("B", 1)]))
        XCTAssertEqual(SettingsSyncEngine.retirementPlan(shards: [mine, fresh], owner: nodeID("B"), now: now,
                                                         staleAfterMillis: staleAfter), [])
        XCTAssertEqual(SettingsSyncEngine.retirementPlan(shards: [mine, fresh], owner: nodeID("A"), now: now,
                                                         staleAfterMillis: staleAfter),
                       [.init(victim: nodeID("B"), dominator: nodeID("A"))])
    }

    // MARK: Retirement never removes information from the store

    private typealias Planner = (_ shards: [ShardEnvelope], _ owner: NodeID, _ now: Int64) -> [NodeID]

    /// Generates random shard sets; then *every* install plans retirement from the same view,
    /// each with its own clock offset (devices disagree about the time), and all planned
    /// deletions are applied together. Counts how often the join of what is left is smaller
    /// than the join of what was there.
    private func informationLosses(_ planner: Planner) -> Int {
        var losses = 0
        var rng = SplitMix64(seed: 2026)
        let now = 100 * day
        let candidates = ["A", "B", "C", "D", "E"].map { NodeID(trusted: $0) }
        for _ in 0..<1_000 {
            var shards: [ShardEnvelope] = []
            var accumulated = SettingsState.empty
            for node in candidates where Bool.random(using: &rng) {
                // Shards often contain earlier ones, and are often equal, as converged shards are.
                let fresh = Gen.state(&rng)
                let state = Bool.random(using: &rng) ? accumulated.joined(with: fresh) : accumulated
                accumulated = accumulated.joined(with: state)
                let age = Int64.random(in: 0...60, using: &rng) * day
                shards.append(ShardEnvelope(node: node, writtenAtMillis: now - age, state: state))
            }
            var victims = Set<NodeID>()
            for reader in shards {
                let offset = Int64.random(in: -10...10, using: &rng) * day
                victims.formUnion(planner(shards, reader.node, now + offset))
            }
            let before = shards.reduce(SettingsState.empty) { $0.joined(with: $1.state) }
            let after = shards.filter { !victims.contains($0.node) }.reduce(SettingsState.empty) { $0.joined(with: $1.state) }
            if after != before { losses += 1 }
        }
        return losses
    }

    func testTheRealRetirementPlanNeverLosesInformationEvenWithEveryDevicePlanningAtOnce() {
        let staleAfter = self.staleAfter
        let losses = informationLosses { shards, owner, now in
            SettingsSyncEngine.retirementPlan(shards: shards, owner: owner, now: now, staleAfterMillis: staleAfter)
                .map(\.victim)
        }
        XCTAssertEqual(losses, 0)
    }

    func testTheInformationCheckCatchesAPlanThatRetiresEveryStaleShard() {
        let staleAfter = self.staleAfter
        let losses = informationLosses { shards, owner, now in
            shards.filter { $0.node != owner && now - $0.writtenAtMillis > staleAfter }.map(\.node)
        }
        XCTAssertGreaterThan(losses, 0)
    }

    func testTheInformationCheckCatchesAPlanThatTrustsTheOwnersStaleShard() {
        // The v1.0.0 rule: the owner's shard counted as a dominator whatever its age, so two
        // devices with equal, quiet shards could retire each other from the same view.
        let staleAfter = self.staleAfter
        let losses = informationLosses { shards, owner, now in
            let live = shards.filter { $0.node == owner || now - $0.writtenAtMillis <= staleAfter }
            return shards.filter { candidate in
                candidate.node != owner && now - candidate.writtenAtMillis > staleAfter
                    && live.contains { $0.node != candidate.node && $0.state.dominates(candidate.state) }
            }.map(\.node)
        }
        XCTAssertGreaterThan(losses, 0)
    }

    func testTwoQuietDevicesPullingTheSameViewKeepBothShards() async throws {
        let fleet = try await Fleet(["P", "Q"]).loaded()
        try await fleet.engine("P").set(.bool(true), for: fieldKey("appearance"))
        try await fleet.syncAll()  // P and Q now hold equal shards
        for name in fleet.names { try fleet.clock(name).advance(by: 31 * day) }
        // Both pull from the same view before either pushes again.
        for name in fleet.names { await fleet.cloud.sync(device: name) }
        let p = try await fleet.engine("P").pull()
        let q = try await fleet.engine("Q").pull()
        XCTAssertTrue((p.events + q.events).allSatisfy { if case .retiredShard = $0 { return false } else { return true } })
        let server = await fleet.cloud.serverSnapshot()
        XCTAssertNotNil(server[ShardCodec.key(for: nodeID("P"))])
        XCTAssertNotNil(server[ShardCodec.key(for: nodeID("Q"))])

        // Positive control: once P's heartbeat makes it fresh, P does retire Q's dominated shard,
        // so the assertions above are not just "retirement never runs".
        _ = try await fleet.engine("P").push()
        let after = try await fleet.engine("P").pull()
        XCTAssertEqual(after.events, [.retiredShard(node: nodeID("Q"), dominatedBy: nodeID("P"))])
    }

    func testAnEngineRetiresAnAbandonedInstallAndKeepsItsSettings() async throws {
        let fleet = try await Fleet(["A", "C"]).loaded()
        let tags = fieldKey("tags")
        try await fleet.engine("C").insert("from-C", into: tags)
        try await fleet.syncAll()  // A's shard now contains C's edit
        try fleet.clock("A").advance(by: 31 * day)
        try await fleet.engine("A").set(.bool(true), for: fieldKey("appearance"))
        _ = try await fleet.engine("A").push()  // A's shard is fresh, C's is 31 days old

        let report = try await fleet.engine("A").pull()
        XCTAssertEqual(report.events, [.retiredShard(node: nodeID("C"), dominatedBy: nodeID("A"))])
        let server = await fleet.cloud.serverSnapshot()
        XCTAssertNil(server[ShardCodec.key(for: nodeID("C"))])
        let members = try await fleet.engine("A").members(of: tags)
        XCTAssertEqual(members, ["from-C"])
    }
}
