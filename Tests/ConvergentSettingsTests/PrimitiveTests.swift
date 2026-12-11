import XCTest
@testable import ConvergentSettings

final class ClockTests: XCTestCase {
    func testTickStaysMonotoneWhenTheWallClockGoesBackwards() {
        var clock = HybridLogicalClock(node: nodeID("A"))
        let first = clock.tick(now: 1_000)
        let second = clock.tick(now: 400)
        let third = clock.tick(now: 400)
        XCTAssertLessThan(first, second)
        XCTAssertLessThan(second, third)
        XCTAssertEqual(third.wallMillis, 1_000)
    }

    func testAfterObservingARemoteStampTheNextTickIsGreaterEvenWithASlowerWallClock() {
        var clock = HybridLogicalClock(node: nodeID("A"))
        let remote = HLCTimestamp(wallMillis: 50_000, counter: 7, node: nodeID("Z"))
        clock.observe(remote)
        let next = clock.tick(now: 10)
        XCTAssertGreaterThan(next, remote)
    }

    func testCounterOverflowAdvancesTheWallComponentInsteadOfWrapping() {
        var clock = HybridLogicalClock(node: nodeID("A"), wallMillis: 5, counter: .max)
        let next = clock.tick(now: 0)
        XCTAssertEqual(next.wallMillis, 6)
        XCTAssertEqual(next.counter, 0)
    }

    func testExhaustedClockRepeatsItsMaximumInsteadOfGoingBackwards() {
        var clock = HybridLogicalClock(node: nodeID("A"), wallMillis: .max, counter: .max)
        let first = clock.tick(now: 0)
        let second = clock.tick(now: .max)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.wallMillis, .max)
        XCTAssertEqual(first.counter, .max)
    }

    func testMillisConversionClampsInsteadOfTrapping() {
        XCTAssertEqual(Saturating.millis(fromSeconds: .nan), 0)
        XCTAssertEqual(Saturating.millis(fromSeconds: .infinity), .max)
        XCTAssertEqual(Saturating.millis(fromSeconds: -.infinity), 0)
        XCTAssertEqual(Saturating.millis(fromSeconds: 1e300), .max)
        XCTAssertEqual(Saturating.millis(fromSeconds: -1e300), .min)
        XCTAssertEqual(Saturating.millis(fromSeconds: 1.5), 1_500)
    }

    func testSaturatingArithmeticClampsAtBothEnds() {
        XCTAssertEqual(Saturating.add(Int64.max, 1), .max)
        XCTAssertEqual(Saturating.add(Int64.min, -1), .min)
        XCTAssertEqual(Saturating.subtract(Int64.min, 1), .min)
        XCTAssertEqual(Saturating.subtract(Int64.max, -1), .max)
        XCTAssertEqual(Saturating.add(UInt64.max, 1), .max)
        XCTAssertEqual(Saturating.add(Int.max, 1), .max)
    }
}

final class IdentifierTests: XCTestCase {
    func testNodeIDValidation() {
        XCTAssertNil(NodeID(""))
        XCTAssertNil(NodeID(String(repeating: "a", count: 37)))
        XCTAssertNil(NodeID("has space"))
        XCTAssertNil(NodeID("dot.ted"))
        XCTAssertNotNil(NodeID(String(repeating: "a", count: 36)))
        XCTAssertNotNil(NodeID("iPhone-1"))
    }

    func testRandomNodeIDIsValidAndItsShardKeyFitsTheStoreKeyLimit() {
        let node = NodeID.makeRandom()
        XCTAssertTrue(NodeID.isValid(node.rawValue))
        XCTAssertLessThanOrEqual(ShardCodec.key(for: node).utf8.count, 64)
        XCTAssertEqual(ShardCodec.node(forKey: ShardCodec.key(for: node)), node)
    }

    func testFieldKeyValidation() {
        XCTAssertNil(FieldKey(""))
        XCTAssertNil(FieldKey(String(repeating: "k", count: 49)))
        XCTAssertNil(FieldKey("emoji🙂"))
        XCTAssertNotNil(FieldKey("notify.tags_v2-beta"))
    }

    func testDecodingRejectsAnInvalidNodeID() {
        let json = Data(#""bad id""#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(NodeID.self, from: json))
    }
}

final class CounterAndSetTests: XCTestCase {
    func testConcurrentIncrementsOnTwoDevicesAddUp() {
        let a = PNCounter().adding(3, by: nodeID("A"))
        let b = PNCounter().adding(2, by: nodeID("B"))
        XCTAssertEqual(a.joined(with: b).value, 5)
    }

    func testRemergingTheSameCounterDoesNotDoubleCount() {
        let a = PNCounter().adding(3, by: nodeID("A"))
        let merged = a.joined(with: a).joined(with: a)
        XCTAssertEqual(merged.value, 3)
    }

    func testDecrementByInt64MinDoesNotTrap() {
        let counter = PNCounter().adding(.min, by: nodeID("A"))
        // A decrement of 2^63 is exactly Int64.min; a second one saturates there.
        XCTAssertEqual(counter.value, .min)
        XCTAssertEqual(counter.adding(.min, by: nodeID("A")).value, .min)
        XCTAssertEqual(counter.adding(-1, by: nodeID("A")).value, .min)
    }

    func testLargeIncrementsAndDecrementsCancelExactly() {
        let counter = PNCounter()
            .adding(.max, by: nodeID("A"))
            .adding(.max, by: nodeID("B"))
            .adding(.min, by: nodeID("C"))
        // Up = 2 * (2^63 - 1), down = 2^63: the true value is 2^63 - 2, which fits in Int64.
        XCTAssertEqual(counter.value, Int64.max - 1)
        XCTAssertEqual(PNCounter().adding(5, by: nodeID("A")).adding(-7, by: nodeID("B")).value, -2)
    }

    func testCounterValueSaturatesAcrossManyNodes() {
        var counter = PNCounter()
        for raw in ["A", "B", "C"] {
            counter = counter.adding(.max, by: nodeID(raw))
        }
        XCTAssertEqual(counter.value, .max)
    }

    func testElementSetNewestMarkDecidesMembership() {
        let a = nodeID("A")
        let t1 = HLCTimestamp(wallMillis: 1, counter: 0, node: a)
        let t2 = HLCTimestamp(wallMillis: 2, counter: 0, node: a)
        let t3 = HLCTimestamp(wallMillis: 3, counter: 0, node: a)
        let added = LWWElementSet().inserting("mentions", at: t1)
        XCTAssertTrue(added.contains("mentions"))
        let removed = added.removing("mentions", at: t2)
        XCTAssertFalse(removed.contains("mentions"))
        XCTAssertTrue(removed.inserting("mentions", at: t3).contains("mentions"))
        XCTAssertEqual(removed.members, [])
    }

    func testConcurrentAddAndRemoveResolveTheSameWayInEitherMergeOrder() {
        let add = LWWElementSet().inserting("x", at: HLCTimestamp(wallMillis: 5, counter: 0, node: nodeID("A")))
        let remove = LWWElementSet().removing("x", at: HLCTimestamp(wallMillis: 5, counter: 0, node: nodeID("B")))
        XCTAssertEqual(add.joined(with: remove), remove.joined(with: add))
        // B > A at equal wall/counter, so the remove is newer.
        XCTAssertFalse(add.joined(with: remove).contains("x"))
    }

    func testRegisterBreaksAnExactStampTieByValueInBothOrders() {
        let stamp = HLCTimestamp(wallMillis: 1, counter: 0, node: nodeID("A"))
        let x = LWWRegister(value: .text("x"), stamp: stamp)
        let y = LWWRegister(value: .text("y"), stamp: stamp)
        XCTAssertEqual(x.joined(with: y), y.joined(with: x))
        XCTAssertEqual(x.joined(with: y).value, .text("y"))
    }
}
