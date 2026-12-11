import Foundation

/// What one install writes under its own key: its *entire* merged state, not a delta.
///
/// Writing the full join is what makes stale-shard retirement provable: a shard that only ever
/// grows can be compared with `dominates`, and a shard that is dominated by another live shard
/// carries no information the cloud would lose if it were deleted.
public struct ShardEnvelope: Equatable, Sendable, Codable {
    public let formatVersion: Int
    public let node: NodeID
    /// The writer's wall clock at write time. Used only to decide staleness, never for ordering.
    public let writtenAtMillis: Int64
    public let state: SettingsState

    public init(formatVersion: Int = ShardCodec.currentFormatVersion, node: NodeID, writtenAtMillis: Int64, state: SettingsState) {
        self.formatVersion = formatVersion
        self.node = node
        self.writtenAtMillis = writtenAtMillis
        self.state = state
    }
}

/// Encoding, decoding and key naming for shards.
public enum ShardCodec {
    /// Bumped only for changes an older reader cannot merge correctly. An older reader that meets
    /// a newer shard reports it and leaves it alone: it neither merges it nor deletes it.
    public static let currentFormatVersion = 1

    public static let keyPrefix = "cs.shard."

    public static func key(for node: NodeID) -> String { keyPrefix + node.rawValue }

    /// The node that owns `key`, or `nil` if `key` is not a shard key.
    public static func node(forKey key: String) -> NodeID? {
        guard key.hasPrefix(keyPrefix) else { return nil }
        return NodeID(String(key.dropFirst(keyPrefix.count)))
    }

    public enum Decoded: Equatable, Sendable {
        case shard(ShardEnvelope)
        case newerFormat(Int)
        case corrupt
    }

    /// Deterministic key order (keys are sorted), so a state's encoded size does not depend on
    /// dictionary iteration order. Whether anything changed is decided by comparing states, not
    /// bytes: every envelope embeds its write time.
    public static func encode(_ envelope: ShardEnvelope) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(envelope)
    }

    /// Decodes the shard stored under `key`. A shard whose embedded node differs from the node
    /// named by its key is treated as corrupt, so a mislabelled shard is never merged under the
    /// wrong identity. This catches mix-ups, not a malicious writer (see the README's *Honest limits*).
    public static func decode(_ data: Data, key: String) -> Decoded {
        struct Probe: Decodable { let formatVersion: Int }
        let decoder = JSONDecoder()
        guard let probe = try? decoder.decode(Probe.self, from: data) else { return .corrupt }
        guard probe.formatVersion <= currentFormatVersion else { return .newerFormat(probe.formatVersion) }
        guard probe.formatVersion >= 1,
              let envelope = try? decoder.decode(ShardEnvelope.self, from: data),
              node(forKey: key) == envelope.node else { return .corrupt }
        return .shard(envelope)
    }
}
