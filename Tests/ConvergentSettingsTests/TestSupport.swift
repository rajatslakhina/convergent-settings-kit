import Foundation
import XCTest
@testable import ConvergentSettings

func nodeID(_ raw: String, file: StaticString = #filePath, line: UInt = #line) -> NodeID {
    XCTAssertTrue(NodeID.isValid(raw), "fixture node id \(raw) is invalid", file: file, line: line)
    return NodeID(trusted: raw)
}

func fieldKey(_ raw: String, file: StaticString = #filePath, line: UInt = #line) -> FieldKey {
    XCTAssertTrue(FieldKey.isValid(raw), "fixture field key \(raw) is invalid", file: file, line: line)
    return FieldKey(trusted: raw)
}

/// Deterministic generator so every randomized test is reproducible from its seed.
struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// A wall clock the test controls. `NSLock` keeps it safe to read from the engine's actor.
final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var millis: Int64

    init(_ millis: Int64) { self.millis = millis }

    var now: Int64 {
        lock.lock(); defer { lock.unlock() }
        return millis
    }

    func set(_ value: Int64) {
        lock.lock(); defer { lock.unlock() }
        millis = value
    }

    func advance(by delta: Int64) {
        lock.lock(); defer { lock.unlock() }
        millis = Saturating.add(millis, delta)
    }

    var closure: @Sendable () -> Int64 { { [self] in self.now } }
}

/// Small domains on purpose: equal timestamps, shared nodes and overlapping keys are where
/// broken merges show themselves.
enum Gen {
    static let nodes = ["A", "B", "C"].map { NodeID(trusted: $0) }
    static let keys = ["f1", "f2", "f3"].map { FieldKey(trusted: $0) }

    static func pick<T>(_ items: [T], _ rng: inout SplitMix64) -> T {
        guard let item = items.randomElement(using: &rng) else {
            preconditionFailure("Gen.pick needs a non-empty array; every call site passes a literal")
        }
        return item
    }

    static func stamp(_ rng: inout SplitMix64) -> HLCTimestamp {
        HLCTimestamp(wallMillis: Int64.random(in: 0...3, using: &rng),
                     counter: UInt32.random(in: 0...2, using: &rng),
                     node: pick(nodes, &rng))
    }

    static func value(_ rng: inout SplitMix64) -> SettingValue {
        switch Int.random(in: 0...2, using: &rng) {
        case 0: return .bool(Bool.random(using: &rng))
        case 1: return .integer(Int64.random(in: 0...2, using: &rng))
        default: return .text(pick(["x", "y"], &rng))
        }
    }

    static func register(_ rng: inout SplitMix64) -> LWWRegister {
        LWWRegister(value: value(&rng), stamp: stamp(&rng))
    }

    static func counter(_ rng: inout SplitMix64) -> PNCounter {
        var tallies: [NodeID: PNCounter.Tally] = [:]
        for node in nodes where Bool.random(using: &rng) {
            tallies[node] = PNCounter.Tally(increments: UInt64.random(in: 0...3, using: &rng),
                                            decrements: UInt64.random(in: 0...3, using: &rng))
        }
        return PNCounter(tallies: tallies)
    }

    static func elementSet(_ rng: inout SplitMix64) -> LWWElementSet {
        var elements: [String: LWWElementSet.Marks] = [:]
        for element in ["a", "b", "c"] where Bool.random(using: &rng) {
            elements[element] = LWWElementSet.Marks(
                added: Bool.random(using: &rng) ? stamp(&rng) : nil,
                removed: Bool.random(using: &rng) ? stamp(&rng) : nil)
        }
        return LWWElementSet(elements: elements)
    }

    static func field(_ rng: inout SplitMix64) -> FieldState {
        switch Int.random(in: 0...2, using: &rng) {
        case 0: return .register(register(&rng))
        case 1: return .counter(counter(&rng))
        default: return .set(elementSet(&rng))
        }
    }

    static func state(_ rng: inout SplitMix64) -> SettingsState {
        var fields: [FieldKey: FieldState] = [:]
        for key in keys where Bool.random(using: &rng) {
            fields[key] = field(&rng)
        }
        return SettingsState(fields: fields)
    }

    static func triples<S>(_ count: Int, seed: UInt64, _ make: (inout SplitMix64) -> S) -> [(S, S, S)] {
        var rng = SplitMix64(seed: seed)
        return (0..<count).map { _ in (make(&rng), make(&rng), make(&rng)) }
    }
}

/// Checks the three semilattice laws and names every one that fails.
enum LawChecker {
    static func violations<S: Equatable>(_ samples: [(S, S, S)], join: (S, S) -> S) -> Set<String> {
        var failed = Set<String>()
        for (a, b, c) in samples {
            if join(a, b) != join(b, a) { failed.insert("commutativity") }
            if join(join(a, b), c) != join(a, join(b, c)) { failed.insert("associativity") }
            if join(a, a) != a { failed.insert("idempotence") }
        }
        return failed
    }
}

/// `true` when every element contains the one before it.
func isMonotone(_ states: [SettingsState]) -> Bool {
    zip(states, states.dropFirst()).allSatisfy { earlier, later in later.dominates(earlier) }
}

/// A store that records every state this node writes to its own key. Its first write blocks,
/// after landing, until the test calls `open()`, so the test can pile up edits and pushes
/// behind a write that is in flight.
actor RecordingStore: ShardStore {
    private let inner: SimulatedDeviceStore
    private let ownKey: String
    private(set) var writtenStates: [SettingsState] = []
    private var waiting: CheckedContinuation<Void, Never>?
    private var hasBlocked = false
    private(set) var isBlocked = false

    init(inner: SimulatedDeviceStore, owner: NodeID) {
        self.inner = inner
        ownKey = ShardCodec.key(for: owner)
    }

    func data(forKey key: String) async -> Data? { await inner.data(forKey: key) }

    func setData(_ data: Data, forKey key: String) async {
        if key == ownKey, case let .shard(envelope) = ShardCodec.decode(data, key: key) {
            writtenStates.append(envelope.state)
        }
        await inner.setData(data, forKey: key)
        guard !hasBlocked else { return }
        hasBlocked = true
        await withCheckedContinuation { continuation in
            waiting = continuation
            isBlocked = true
        }
    }

    func open() {
        waiting?.resume()
        waiting = nil
    }

    func removeValue(forKey key: String) async { await inner.removeValue(forKey: key) }

    func allKeys() async -> [String] { await inner.allKeys() }

    func viewIsCurrent() async -> Bool { await inner.viewIsCurrent() }
}

/// A store that blocks one kind of operation until the test opens the gate.
actor BlockingStore: ShardStore {
    enum Operation { case write, read, remove, keys }

    private let inner: SimulatedDeviceStore
    private let blocked: Operation
    private var waiting: CheckedContinuation<Void, Never>?
    private var hasBlocked = false
    private var armed: Bool
    private let readKey: String?
    private let readOccurrence: Int
    private var armedReadsOfKey = 0
    private(set) var isBlocked = false

    /// `armed: false` lets operations through until `arm()` is called. For `.read`, `readKey` and
    /// `readOccurrence` select which armed read of which key blocks (default: the first read).
    init(inner: SimulatedDeviceStore, blocking: Operation, armed: Bool = true,
         readKey: String? = nil, readOccurrence: Int = 1) {
        self.inner = inner
        blocked = blocking
        self.armed = armed
        self.readKey = readKey
        self.readOccurrence = readOccurrence
    }

    func arm() { armed = true }

    /// Blocks one matching operation after arming, only.
    private func gate(_ operation: Operation, key: String? = nil) async {
        guard armed, operation == blocked, !hasBlocked else { return }
        if operation == .read, let readKey {
            guard key == readKey else { return }
            armedReadsOfKey += 1
            guard armedReadsOfKey == readOccurrence else { return }
        }
        hasBlocked = true
        await withCheckedContinuation { continuation in
            waiting = continuation
            isBlocked = true
        }
    }

    func open() {
        waiting?.resume()
        waiting = nil
    }

    func data(forKey key: String) async -> Data? {
        await gate(.read, key: key)
        return await inner.data(forKey: key)
    }

    func setData(_ data: Data, forKey key: String) async {
        await inner.setData(data, forKey: key)
        // Blocks *after* the write landed: an account switch while the engine still awaits it.
        await gate(.write)
    }

    func removeValue(forKey key: String) async {
        await gate(.remove)
        await inner.removeValue(forKey: key)
    }

    func allKeys() async -> [String] {
        let keys = await inner.allKeys()
        await gate(.keys)
        return keys
    }

    /// Sizes through the (possibly gated) key listing, without counting as reads.
    func entrySizes() async -> [String: Int] {
        _ = await allKeys()
        return await inner.entrySizes()
    }

    func viewIsCurrent() async -> Bool { await inner.viewIsCurrent() }
}

/// Once armed, returns `key`'s real value on the next read and a rewritten value on every read
/// after that, as if its owner rewrote it between a reader's plan and its delete.
actor RewrittenUnderneathStore: ShardStore {
    private let inner: SimulatedDeviceStore
    private let key: String
    private let rewritten: Data
    private var armed = false
    private var armedReads = 0

    init(inner: SimulatedDeviceStore, key: String, rewritten: Data) {
        self.inner = inner
        self.key = key
        self.rewritten = rewritten
    }

    func arm() { armed = true }

    func data(forKey key: String) async -> Data? {
        guard armed, key == self.key else { return await inner.data(forKey: key) }
        armedReads += 1
        return armedReads == 1 ? await inner.data(forKey: key) : rewritten
    }

    func setData(_ data: Data, forKey key: String) async { await inner.setData(data, forKey: key) }
    func removeValue(forKey key: String) async { await inner.removeValue(forKey: key) }
    func allKeys() async -> [String] { await inner.allKeys() }
    func viewIsCurrent() async -> Bool { await inner.viewIsCurrent() }
    /// Forwarded, so sizing the store does not count as one of the armed reads.
    func entrySizes() async -> [String: Int] { await inner.entrySizes() }
}

/// Polls `condition` every millisecond for up to 10 seconds; fails the test instead of hanging.
func waitUntil(_ condition: @Sendable () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
    for _ in 0..<10_000 {
        if await condition() { return }
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
    XCTFail("condition never became true", file: file, line: line)
}
