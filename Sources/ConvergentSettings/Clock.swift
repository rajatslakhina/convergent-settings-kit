import Foundation

/// Overflow-free helpers. Arithmetic on counters, byte totals and clock values either goes
/// through here or is guarded by an explicit bounds check next to it, so no input reachable
/// from the public API can trap.
enum Saturating {
    static func add(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        let (result, overflow) = lhs.addingReportingOverflow(rhs)
        guard overflow else { return result }
        return rhs > 0 ? .max : .min
    }

    static func subtract(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        let (result, overflow) = lhs.subtractingReportingOverflow(rhs)
        guard overflow else { return result }
        return rhs > 0 ? .min : .max
    }

    static func add(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let (result, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? .max : result
    }

    static func add(_ lhs: Int, _ rhs: Int) -> Int {
        let (result, overflow) = lhs.addingReportingOverflow(rhs)
        guard overflow else { return result }
        return rhs > 0 ? .max : .min
    }

    /// Milliseconds since 1970 from a `TimeInterval`, without the trap `Int64(Double)` has on
    /// NaN, infinity and out-of-range values.
    static func millis(fromSeconds seconds: Double) -> Int64 {
        guard seconds.isFinite else { return seconds > 0 ? .max : 0 }
        let millis = seconds * 1000
        // Int64.max is not exactly representable as a Double; compare against 2^63 instead.
        let limit = 9_223_372_036_854_775_808.0
        if millis >= limit { return .max }
        if millis <= -limit { return .min }
        return Int64(millis)
    }
}

/// A hybrid logical clock timestamp: wall-clock milliseconds, a logical counter that breaks ties
/// inside one millisecond, and the node that issued it. The total order is
/// `(wallMillis, counter, node)`, so two distinct nodes can never issue equal timestamps.
public struct HLCTimestamp: Hashable, Comparable, Sendable, Codable, CustomStringConvertible {
    public let wallMillis: Int64
    public let counter: UInt32
    public let node: NodeID

    public init(wallMillis: Int64, counter: UInt32, node: NodeID) {
        self.wallMillis = wallMillis
        self.counter = counter
        self.node = node
    }

    public static func < (lhs: HLCTimestamp, rhs: HLCTimestamp) -> Bool {
        (lhs.wallMillis, lhs.counter, lhs.node) < (rhs.wallMillis, rhs.counter, rhs.node)
    }

    public var description: String { "\(wallMillis).\(counter)@\(node)" }
}

/// A hybrid logical clock (Kulkarni et al., 2014).
///
/// The guarantee this library relies on: **once a node has observed a timestamp, every timestamp
/// it issues afterwards is greater** — even if its wall clock is behind the node that issued the
/// observed one. That is what makes "the edit I made after seeing yours" win, regardless of skew.
public struct HybridLogicalClock: Sendable, Equatable {
    public let node: NodeID
    public private(set) var wallMillis: Int64
    public private(set) var counter: UInt32

    public init(node: NodeID) {
        self.init(node: node, wallMillis: .min, counter: 0)
    }

    init(node: NodeID, wallMillis: Int64, counter: UInt32) {
        self.node = node
        self.wallMillis = wallMillis
        self.counter = counter
    }

    /// Issues a timestamp strictly greater than every timestamp issued or observed before,
    /// except once the clock is exhausted at `(Int64.max, UInt32.max)`; from then on it returns
    /// that maximal timestamp again rather than wrapping or going backwards.
    public mutating func tick(now: Int64) -> HLCTimestamp {
        if now > wallMillis {
            wallMillis = now
            counter = 0
        } else if counter < .max {
            counter += 1
        } else if wallMillis < .max {
            wallMillis += 1
            counter = 0
        }
        return HLCTimestamp(wallMillis: wallMillis, counter: counter, node: node)
    }

    /// Moves the clock forward so the next `tick` is greater than `remote`.
    public mutating func observe(_ remote: HLCTimestamp) {
        if (remote.wallMillis, remote.counter) > (wallMillis, counter) {
            wallMillis = remote.wallMillis
            counter = remote.counter
        }
    }
}
