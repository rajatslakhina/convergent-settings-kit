import XCTest
@testable import ConvergentSettings

/// The convergence claim rests on these laws. Each real merge is checked on 2,000 generated
/// triples, and each check is shown to *fail* against a plausible-looking broken merge, so a
/// passing law test means something.
final class LatticeLawTests: XCTestCase {
    private let samples = 2_000

    func testRegisterJoinObeysTheLaws() {
        let triples = Gen.triples(samples, seed: 1, Gen.register)
        XCTAssertEqual(LawChecker.violations(triples) { $0.joined(with: $1) }, [])
    }

    func testCounterJoinObeysTheLaws() {
        let triples = Gen.triples(samples, seed: 2, Gen.counter)
        XCTAssertEqual(LawChecker.violations(triples) { $0.joined(with: $1) }, [])
    }

    func testElementSetJoinObeysTheLaws() {
        let triples = Gen.triples(samples, seed: 3, Gen.elementSet)
        XCTAssertEqual(LawChecker.violations(triples) { $0.joined(with: $1) }, [])
    }

    func testFieldJoinObeysTheLawsIncludingAcrossKinds() {
        let triples = Gen.triples(samples, seed: 4, Gen.field)
        XCTAssertTrue(triples.contains { $0.0.kind != $0.1.kind }, "generator must produce kind conflicts")
        XCTAssertEqual(LawChecker.violations(triples) { $0.joined(with: $1) }, [])
    }

    func testSettingsStateJoinObeysTheLaws() {
        let triples = Gen.triples(samples, seed: 5, Gen.state)
        XCTAssertEqual(LawChecker.violations(triples) { $0.joined(with: $1) }, [])
    }

    // MARK: The checker catches broken merges

    func testCheckerCatchesARegisterThatKeepsItselfOnAStampTie() {
        let triples = Gen.triples(samples, seed: 6, Gen.register)
        let broken: (LWWRegister, LWWRegister) -> LWWRegister = { lhs, rhs in
            rhs.stamp > lhs.stamp ? rhs : lhs
        }
        XCTAssertTrue(LawChecker.violations(triples, join: broken).contains("commutativity"))
    }

    func testCheckerCatchesACounterThatSumsInsteadOfTakingTheMaximum() {
        let triples = Gen.triples(samples, seed: 7, Gen.counter)
        let broken: (PNCounter, PNCounter) -> PNCounter = { lhs, rhs in
            PNCounter(tallies: lhs.tallies.merging(rhs.tallies) { left, right in
                PNCounter.Tally(increments: left.increments + right.increments,
                                decrements: left.decrements + right.decrements)
            })
        }
        XCTAssertTrue(LawChecker.violations(triples, join: broken).contains("idempotence"))
    }

    func testCheckerCatchesASetMergeThatPrefersTheLeftMarks() {
        let triples = Gen.triples(samples, seed: 8, Gen.elementSet)
        let broken: (LWWElementSet, LWWElementSet) -> LWWElementSet = { lhs, rhs in
            LWWElementSet(elements: lhs.elements.merging(rhs.elements) { left, _ in left })
        }
        XCTAssertTrue(LawChecker.violations(triples, join: broken).contains("commutativity"))
    }

    func testCheckerCatchesAKindConflictResolvedInFavourOfTheLeftSide() {
        let triples = Gen.triples(samples, seed: 9, Gen.field)
        let broken: (FieldState, FieldState) -> FieldState = { lhs, rhs in
            lhs.kind == rhs.kind ? lhs.joined(with: rhs) : lhs
        }
        XCTAssertTrue(LawChecker.violations(triples, join: broken).contains("commutativity"))
    }
}

final class CodecTests: XCTestCase {
    private func sampleState(order: [String]) -> SettingsState {
        let a = nodeID("A")
        var state = SettingsState.empty
        for (index, raw) in order.enumerated() {
            let stamp = HLCTimestamp(wallMillis: 10, counter: 0, node: a)
            let field: FieldState = raw == "count"
                ? .counter(PNCounter().adding(Int64(index), by: a))
                : .register(LWWRegister(value: .text(raw), stamp: stamp))
            state = state.joined(with: SettingsState(fields: [fieldKey(raw): field]))
        }
        return state
    }

    func testEqualStatesEncodeToIdenticalBytesRegardlessOfInsertionOrder() throws {
        let first = sampleState(order: ["alpha", "beta", "gamma", "delta"])
        let second = sampleState(order: ["delta", "gamma", "beta", "alpha"])
        XCTAssertEqual(first, second)
        let a = nodeID("A")
        let one = try ShardCodec.encode(ShardEnvelope(node: a, writtenAtMillis: 1, state: first))
        let two = try ShardCodec.encode(ShardEnvelope(node: a, writtenAtMillis: 1, state: second))
        XCTAssertEqual(one, two)
    }

    func testEncodedKeysAreSortedWhateverTheInsertionOrder() throws {
        var fields: [FieldKey: FieldState] = [:]
        fields.reserveCapacity(64)
        let stamp = HLCTimestamp(wallMillis: 1, counter: 0, node: nodeID("A"))
        let names = ["zulu", "mike", "alpha", "kilo", "bravo", "yankee", "echo", "lima", "golf", "xray", "delta", "oscar", "papa", "hotel"]
        for raw in names {
            fields[fieldKey(raw)] = .register(LWWRegister(value: .bool(true), stamp: stamp))
        }
        let data = try ShardCodec.encode(ShardEnvelope(node: nodeID("A"), writtenAtMillis: 1, state: SettingsState(fields: fields)))
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        // 14 keys: an unsorted encoder matches sorted order by chance about once in 8.7e10 runs.
        let positions = try names.sorted().map { name in
            try XCTUnwrap(json.range(of: "\"\(name)\"")?.lowerBound)
        }
        XCTAssertEqual(positions, positions.sorted())
    }

    func testTextOrderAgreesWithEqualityForCanonicallyEquivalentStrings() {
        let composed = SettingValue.text("Caf\u{E9}")
        let decomposed = SettingValue.text("Cafe\u{301}")
        XCTAssertEqual(composed, decomposed)
        XCTAssertFalse(composed < decomposed)
        XCTAssertFalse(decomposed < composed)
    }

    func testRoundTripPreservesEveryKindOfField() throws {
        var rng = SplitMix64(seed: 42)
        for _ in 0..<200 {
            let state = Gen.state(&rng)
            let node = nodeID("B")
            let envelope = ShardEnvelope(node: node, writtenAtMillis: 99, state: state)
            let data = try ShardCodec.encode(envelope)
            XCTAssertEqual(ShardCodec.decode(data, key: ShardCodec.key(for: node)), .shard(envelope))
        }
    }

    func testNewerFormatIsReportedNotDecoded() {
        let data = Data(#"{"formatVersion":2,"somethingNew":true}"#.utf8)
        XCTAssertEqual(ShardCodec.decode(data, key: "cs.shard.A"), .newerFormat(2))
    }

    func testGarbageAndZeroVersionAreCorrupt() {
        XCTAssertEqual(ShardCodec.decode(Data([0xFF, 0x00]), key: "cs.shard.A"), .corrupt)
        XCTAssertEqual(ShardCodec.decode(Data(#"{"formatVersion":0}"#.utf8), key: "cs.shard.A"), .corrupt)
    }

    func testAShardClaimingAnotherNodesIdentityIsCorrupt() throws {
        let envelope = ShardEnvelope(node: nodeID("A"), writtenAtMillis: 1, state: .empty)
        let data = try ShardCodec.encode(envelope)
        XCTAssertEqual(ShardCodec.decode(data, key: ShardCodec.key(for: nodeID("B"))), .corrupt)
    }

    func testNonShardKeysAreNotShards() {
        XCTAssertNil(ShardCodec.node(forKey: "someOtherAppKey"))
        XCTAssertNil(ShardCodec.node(forKey: "cs.shard."))
        XCTAssertNil(ShardCodec.node(forKey: "cs.shard.bad id"))
    }
}
