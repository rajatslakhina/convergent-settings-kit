import Foundation

/// The identity of one *installation* of the app — the only writer of its own shard key.
///
/// A node ID is deliberately per-install, not per-user or per-device-model: two installs that
/// shared an ID would both write the same key, and the key-value store resolves that by keeping
/// whichever write arrived last — exactly the lost update this library exists to prevent.
///
/// Validated to 1...36 ASCII letters, digits and hyphens, so `"cs.shard." + id` always fits
/// inside the store's 64-byte key limit.
public struct NodeID: Hashable, Comparable, Sendable, Codable, CodingKeyRepresentable, CustomStringConvertible {
    public let rawValue: String

    /// Returns `nil` unless `raw` is 1...36 characters drawn from `[A-Za-z0-9-]`.
    public init?(_ raw: String) {
        guard Self.isValid(raw) else { return nil }
        rawValue = raw
    }

    /// Only used with input already known to satisfy `isValid`.
    init(trusted raw: String) {
        rawValue = raw
    }

    /// A fresh random ID. `UUID().uuidString` is always 36 characters of hex digits and hyphens,
    /// which `isValid` accepts; the fallback branch exists so this can never trap.
    public static func makeRandom() -> NodeID {
        let candidate = UUID().uuidString
        return isValid(candidate) ? NodeID(trusted: candidate) : NodeID(trusted: "node")
    }

    static func isValid(_ raw: String) -> Bool {
        let bytes = raw.utf8
        guard (1...36).contains(bytes.count) else { return false }
        return bytes.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39)         // 0-9
                || (byte >= 0x41 && byte <= 0x5A)  // A-Z
                || (byte >= 0x61 && byte <= 0x7A)  // a-z
                || byte == 0x2D                    // -
        }
    }

    public static func < (lhs: NodeID, rhs: NodeID) -> Bool {
        // ASCII-only by construction, so this is a plain byte-wise order on every platform.
        lhs.rawValue < rhs.rawValue
    }

    public var description: String { rawValue }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let node = NodeID(raw) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "invalid node id")
        }
        self = node
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var codingKey: any CodingKey { StringCodingKey(rawValue) }

    public init?<T: CodingKey>(codingKey: T) {
        self.init(codingKey.stringValue)
    }
}

/// The name of one setting, e.g. `"appearance"` or `"notify.tags"`.
///
/// Validated to 1...48 ASCII letters, digits, `.`, `_` and `-`.
public struct FieldKey: Hashable, Comparable, Sendable, Codable, CodingKeyRepresentable, CustomStringConvertible {
    public let rawValue: String

    /// Returns `nil` unless `raw` is 1...48 characters drawn from `[A-Za-z0-9._-]`.
    public init?(_ raw: String) {
        guard Self.isValid(raw) else { return nil }
        rawValue = raw
    }

    /// Only used with input already known to satisfy `isValid`.
    init(trusted raw: String) {
        rawValue = raw
    }

    static func isValid(_ raw: String) -> Bool {
        let bytes = raw.utf8
        guard (1...48).contains(bytes.count) else { return false }
        return bytes.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39)
                || (byte >= 0x41 && byte <= 0x5A)
                || (byte >= 0x61 && byte <= 0x7A)
                || byte == 0x2D || byte == 0x2E || byte == 0x5F
        }
    }

    public static func < (lhs: FieldKey, rhs: FieldKey) -> Bool { lhs.rawValue < rhs.rawValue }

    public var description: String { rawValue }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let key = FieldKey(raw) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "invalid field key")
        }
        self = key
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var codingKey: any CodingKey { StringCodingKey(rawValue) }

    public init?<T: CodingKey>(codingKey: T) {
        self.init(codingKey.stringValue)
    }
}

struct StringCodingKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }

    init(_ value: String) { stringValue = value }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}
