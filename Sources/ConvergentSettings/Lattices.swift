import Foundation

/// A join-semilattice: a merge that is commutative, associative and idempotent.
///
/// Those three laws are the whole convergence argument. If every device's state only ever moves
/// by `joined(with:)`, then the order in which shards arrive, how many times each is re-read, and
/// which device happens to merge first cannot change the result. The test suite checks the laws
/// on generated inputs and proves the checker fails against deliberately broken merges.
public protocol JoinSemilattice: Equatable, Sendable {
    func joined(with other: Self) -> Self
}

extension JoinSemilattice {
    /// `true` when `self` already contains everything `other` knows (`self ⊔ other == self`).
    public func dominates(_ other: Self) -> Bool {
        joined(with: other) == self
    }
}

/// The value of a register-backed setting. There is deliberately no floating-point case: `NaN`
/// is not equal to itself, which would break idempotence (`x ⊔ x == x`) for any register that
/// held it.
public enum SettingValue: Hashable, Comparable, Sendable, Codable, CustomStringConvertible {
    case bool(Bool)
    case integer(Int64)
    case text(String)

    private var rank: Int {
        switch self {
        case .bool: return 0
        case .integer: return 1
        case .text: return 2
        }
    }

    /// A total order used only to break ties between equal timestamps, so the merge stays
    /// deterministic even if a timestamp is ever reused.
    public static func < (lhs: SettingValue, rhs: SettingValue) -> Bool {
        switch (lhs, rhs) {
        case let (.bool(left), .bool(right)): return !left && right
        case let (.integer(left), .integer(right)): return left < right
        // Compare the NFC bytes, so the order agrees with String's `==`, which treats canonically
        // equivalent strings (NFC and NFD forms of "é") as equal.
        case let (.text(left), .text(right)):
            return Array(left.precomposedStringWithCanonicalMapping.utf8)
                .lexicographicallyPrecedes(Array(right.precomposedStringWithCanonicalMapping.utf8))
        default: return lhs.rank < rhs.rank
        }
    }

    /// Text in Unicode Normalization Form C; other values unchanged.
    public var normalized: SettingValue {
        if case let .text(value) = self { return .text(value.precomposedStringWithCanonicalMapping) }
        return self
    }

    public var description: String {
        switch self {
        case let .bool(value): return value ? "on" : "off"
        case let .integer(value): return String(value)
        case let .text(value): return value
        }
    }
}

/// Last-writer-wins register, where "last" means the greatest hybrid-logical-clock timestamp.
public struct LWWRegister: JoinSemilattice, Codable {
    public let value: SettingValue
    public let stamp: HLCTimestamp

    public init(value: SettingValue, stamp: HLCTimestamp) {
        self.value = value
        self.stamp = stamp
    }

    /// The maximum under the total order `(stamp, value)`. A maximum is a semilattice join.
    public func joined(with other: LWWRegister) -> LWWRegister {
        if other.stamp != stamp { return other.stamp > stamp ? other : self }
        return other.value > value ? other : self
    }
}

/// A positive-negative counter: every node owns one (increments, decrements) pair that only it
/// ever raises, and merging takes the per-node maximum. Concurrent increments on different
/// devices therefore add up instead of overwriting each other.
public struct PNCounter: JoinSemilattice, Codable {
    public struct Tally: Equatable, Sendable, Codable {
        public var increments: UInt64
        public var decrements: UInt64

        public init(increments: UInt64 = 0, decrements: UInt64 = 0) {
            self.increments = increments
            self.decrements = decrements
        }
    }

    public private(set) var tallies: [NodeID: Tally]

    public init(tallies: [NodeID: Tally] = [:]) {
        self.tallies = tallies
    }

    /// Sum of all increments minus sum of all decrements, saturated into `Int64`.
    public var value: Int64 {
        var up: UInt64 = 0
        var down: UInt64 = 0
        for tally in tallies.values {
            up = Saturating.add(up, tally.increments)
            down = Saturating.add(down, tally.decrements)
        }
        // Subtract the two totals in UInt64 first, so large increments and decrements cancel
        // exactly before the result is clamped into Int64.
        if up >= down { return Int64(clamping: up - down) }
        let deficit = down - up
        return deficit >= UInt64(1) << 63 ? .min : -Int64(deficit)
    }

    /// Adds `delta` to `node`'s own tally. A node's tally saturates at `UInt64.max` per direction.
    public func adding(_ delta: Int64, by node: NodeID) -> PNCounter {
        var tally = tallies[node] ?? Tally()
        if delta >= 0 {
            tally.increments = Saturating.add(tally.increments, UInt64(delta))
        } else {
            // `magnitude` is safe for Int64.min (it returns 2^63 as a UInt64).
            tally.decrements = Saturating.add(tally.decrements, delta.magnitude)
        }
        var copy = self
        copy.tallies[node] = tally
        return copy
    }

    public func joined(with other: PNCounter) -> PNCounter {
        let merged = tallies.merging(other.tallies) { left, right in
            Tally(increments: max(left.increments, right.increments),
                  decrements: max(left.decrements, right.decrements))
        }
        return PNCounter(tallies: merged)
    }
}

/// A set where every element carries the timestamp of its latest add and latest remove.
/// An element is a member when its add is newer than its remove.
///
/// Removes leave a tombstone (the remove timestamp) that is never collected: the set's size is
/// bounded by the number of distinct elements ever used, not by the number currently present.
public struct LWWElementSet: JoinSemilattice, Codable {
    public struct Marks: Equatable, Sendable, Codable {
        public var added: HLCTimestamp?
        public var removed: HLCTimestamp?

        public init(added: HLCTimestamp? = nil, removed: HLCTimestamp? = nil) {
            self.added = added
            self.removed = removed
        }
    }

    public private(set) var elements: [String: Marks]

    public init(elements: [String: Marks] = [:]) {
        self.elements = elements
    }

    public func contains(_ element: String) -> Bool {
        guard let marks = elements[element], let added = marks.added else { return false }
        guard let removed = marks.removed else { return true }
        return added > removed
    }

    /// Current members in a stable, sorted order.
    public var members: [String] {
        elements.keys.filter(contains).sorted()
    }

    public func inserting(_ element: String, at stamp: HLCTimestamp) -> LWWElementSet {
        var copy = self
        var marks = copy.elements[element] ?? Marks()
        marks.added = Self.later(marks.added, stamp)
        copy.elements[element] = marks
        return copy
    }

    public func removing(_ element: String, at stamp: HLCTimestamp) -> LWWElementSet {
        var copy = self
        var marks = copy.elements[element] ?? Marks()
        marks.removed = Self.later(marks.removed, stamp)
        copy.elements[element] = marks
        return copy
    }

    public func joined(with other: LWWElementSet) -> LWWElementSet {
        let merged = elements.merging(other.elements) { left, right in
            Marks(added: Self.later(left.added, right.added),
                  removed: Self.later(left.removed, right.removed))
        }
        return LWWElementSet(elements: merged)
    }

    static func later(_ lhs: HLCTimestamp?, _ rhs: HLCTimestamp?) -> HLCTimestamp? {
        switch (lhs, rhs) {
        case let (left?, right?): return max(left, right)
        case let (left?, nil): return left
        case let (nil, right?): return right
        case (nil, nil): return nil
        }
    }
}
