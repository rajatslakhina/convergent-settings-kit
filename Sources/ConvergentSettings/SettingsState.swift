import Foundation

/// The replicated state of one setting.
public enum FieldState: JoinSemilattice, Codable {
    case register(LWWRegister)
    case counter(PNCounter)
    case set(LWWElementSet)

    public enum Kind: Int, Sendable, Comparable, CustomStringConvertible {
        case register = 0
        case counter = 1
        case set = 2

        public static func < (lhs: Kind, rhs: Kind) -> Bool { lhs.rawValue < rhs.rawValue }

        public var description: String {
            switch self {
            case .register: return "register"
            case .counter: return "counter"
            case .set: return "set"
            }
        }
    }

    public var kind: Kind {
        switch self {
        case .register: return .register
        case .counter: return .counter
        case .set: return .set
        }
    }

    /// Same kind: the kind's own join. Different kinds (two app versions that declared one key
    /// as two different types): the higher `Kind` wins. That is still a lattice — a lexicographic
    /// sum ordered by kind — so devices converge; the engine reports it as `kindConflict`.
    public func joined(with other: FieldState) -> FieldState {
        switch (self, other) {
        case let (.register(left), .register(right)): return .register(left.joined(with: right))
        case let (.counter(left), .counter(right)): return .counter(left.joined(with: right))
        case let (.set(left), .set(right)): return .set(left.joined(with: right))
        default: return other.kind > kind ? other : self
        }
    }

    /// The greatest timestamp anywhere in this field, used to advance the local clock.
    var maxStamp: HLCTimestamp? {
        switch self {
        case let .register(register):
            return register.stamp
        case .counter:
            return nil
        case let .set(set):
            return set.elements.values.reduce(nil) { best, marks in
                LWWElementSet.later(best, LWWElementSet.later(marks.added, marks.removed))
            }
        }
    }
}

/// Every setting this device knows about, including fields written by newer app versions that
/// this version never reads. Those are merged and re-written untouched, so an older install
/// cannot erase a newer install's settings.
public struct SettingsState: JoinSemilattice, Codable {
    public private(set) var fields: [FieldKey: FieldState]

    public static let empty = SettingsState()

    public init(fields: [FieldKey: FieldState] = [:]) {
        self.fields = fields
    }

    public subscript(field: FieldKey) -> FieldState? { fields[field] }

    public func joined(with other: SettingsState) -> SettingsState {
        SettingsState(fields: fields.merging(other.fields) { left, right in left.joined(with: right) })
    }

    var maxStamp: HLCTimestamp? {
        fields.values.reduce(nil) { best, field in LWWElementSet.later(best, field.maxStamp) }
    }

    // MARK: Typed reads

    public func value(of field: FieldKey) -> SettingValue? {
        guard case let .register(register)? = fields[field] else { return nil }
        return register.value
    }

    public func count(of field: FieldKey) -> Int64? {
        guard case let .counter(counter)? = fields[field] else { return nil }
        return counter.value
    }

    public func members(of field: FieldKey) -> [String]? {
        guard case let .set(set)? = fields[field] else { return nil }
        return set.members
    }
}
