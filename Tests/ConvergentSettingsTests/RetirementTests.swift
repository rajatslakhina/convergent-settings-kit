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

    func testTheOwnersShardIsNeverRetiredButCountsAsLiveEvenWhenOld() {
        let now = 100 * day
        let mine = shard("B", writtenAt: now - 90 * day, counterState([("B", 1), ("C", 1)]))
        let old = shard("C", writtenAt: now - 40 * day, counterState([("C", 1)]))
        let plan = SettingsSyncEngine.retirementPlan(shards: [mine, old], owner: nodeID("B"), now: now,
                                                     staleAfterMillis: staleAfter)
        XCTAssertEqual(plan, [.init(victim: nodeID("C"), dominator: nodeID("B"))])
    }

    // MARK: Retirement never removes information from the store

    private typealias Planner = ([ShardEnvelope], NodeID, Int64) -> [NodeID]

    /// Generates random shard sets, applies `planner`, and counts how often the join of what is
    /// left is smaller than the join of what was there.
    private func informationLosses(_ planner: Planner) -> Int {
        var losses = 0
        var rng = SplitMix64(seed: 2026)
        let owner = nodeID("A")
        let now = 100 * day
        let candidates = ["A", "B", "C", "D", "E"].map { NodeID(trusted: $0) }
        for _ in 0..<1_000 {
            var shards: [ShardEnvelope] = []
            var accumulated = SettingsState.empty
            for node in candidates where Bool.random(using: &rng) {
                // Shards often contain earlier ones, as real full-state shards do.
                let fresh = Gen.state(&rng)
                let state = Bool.random(using: &rng) ? accumulated.joined(with: fresh) : fresh
                accumulated = accumulated.joined(with: state)
                let age = Int64.random(in: 0...60, using: &rng) * day
                shards.append(ShardEnvelope(node: node, writtenAtMillis: now - age, state: state))
            }
            let victims = Set(planner(shards, owner, now))
            let before = shards.reduce(SettingsState.empty) { $0.joined(with: $1.state) }
            let after = shards.filter { !victims.contains($0.node) }.reduce(SettingsState.empty) { $0.joined(with: $1.state) }
            if after != before { losses += 1 }
        }
        return losses
    }

    func testTheRealRetirementPlanNeverLosesInformation() {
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

    func testTheInformationCheckCatchesAPlanThatAcceptsAStaleDominator() {
        let staleAfter = self.staleAfter
        // Lets two equal stale shards retire each other, deleting both.
        let losses = informationLosses { shards, owner, now in
            shards.filter { candidate in
                candidate.node != owner && now - candidate.writtenAtMillis > staleAfter
                    && shards.contains { $0.node != candidate.node && $0.state.dominates(candidate.state) }
            }.map(\.node)
        }
        XCTAssertGreaterThan(losses, 0)
    }

    func testAnEngineRetiresAnAbandonedInstallAndKeepsItsSettings() async throws {
        let fleet = Fleet(["A", "C"])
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
