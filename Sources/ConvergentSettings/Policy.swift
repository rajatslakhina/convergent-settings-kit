import Foundation

/// Storage limits the engine enforces before every write.
public struct QuotaPolicy: Sendable, Equatable {
    /// Total bytes the store allows, counting every key's name and value.
    public let maxTotalBytes: Int
    /// Total number of keys the store allows.
    public let maxKeys: Int
    /// Bytes kept free for the app's other keys and for growth between pulls.
    public let reservedBytes: Int

    /// Apple documents a 1 MB total and a 1,024-key limit for iCloud key-value storage. This
    /// policy treats 1 MB as 1,048,576 bytes of key names plus values and reserves 64 KiB, so
    /// writes may bring the store up to 983,040 bytes.
    public static let iCloudKeyValueStore = QuotaPolicy(maxTotalBytes: 1_048_576, maxKeys: 1024, reservedBytes: 65_536)

    /// Negative inputs are clamped to zero.
    public init(maxTotalBytes: Int, maxKeys: Int, reservedBytes: Int) {
        self.maxTotalBytes = max(0, maxTotalBytes)
        self.maxKeys = max(0, maxKeys)
        self.reservedBytes = max(0, reservedBytes)
    }

    /// Bytes a write may bring the store up to. Both operands are non-negative, so the
    /// subtraction cannot overflow.
    public var usableBytes: Int { max(0, maxTotalBytes - reservedBytes) }
}

/// Tunables for one engine.
public struct SyncPolicy: Sendable, Equatable {
    public let quota: QuotaPolicy
    /// A shard whose writer has not written for this long becomes a retirement candidate. It is
    /// only retired if another live shard already contains everything it holds.
    public let staleAfterMillis: Int64
    /// A remote timestamp more than this far ahead of the local clock is reported as `clockSkew`.
    public let maxForwardSkewMillis: Int64
    /// A shard carrying any timestamp more than this far ahead of the local clock is not merged
    /// (reported as `unreadableShard(.timestampsTooFarAhead)`), so one broken clock cannot pin a
    /// register or set value, or exhaust every device's hybrid logical clock. It is merged once
    /// real time catches up. This is not a defence against a hostile writer (counters carry no
    /// timestamps, for one); see the README's *Honest limits*.
    public let maxAcceptedFutureMillis: Int64

    public static let `default` = SyncPolicy(
        quota: .iCloudKeyValueStore,
        staleAfterMillis: 30 * 24 * 60 * 60 * 1000,
        maxForwardSkewMillis: 5 * 60 * 1000,
        maxAcceptedFutureMillis: 24 * 60 * 60 * 1000
    )

    /// Negative durations are clamped to zero, and `maxAcceptedFutureMillis` is raised to at
    /// least `maxForwardSkewMillis`.
    public init(quota: QuotaPolicy, staleAfterMillis: Int64, maxForwardSkewMillis: Int64,
                maxAcceptedFutureMillis: Int64 = 24 * 60 * 60 * 1000) {
        self.quota = quota
        self.staleAfterMillis = max(0, staleAfterMillis)
        self.maxForwardSkewMillis = max(0, maxForwardSkewMillis)
        self.maxAcceptedFutureMillis = max(self.maxForwardSkewMillis, maxAcceptedFutureMillis)
    }
}

public enum SyncError: Error, Equatable, Sendable {
    /// Edits are refused until `load()` or `pull()` has read this install's own key.
    case notLoaded
    /// `resetForAccountChange()` ran while `load()` was reading; call `load()` or `pull()` again.
    case accountChanged
    /// Set elements must be 1...64 UTF-8 bytes.
    case invalidElement(String)
    /// The field already holds a different kind of state on this device.
    case kindMismatch(field: FieldKey, existing: FieldState.Kind, attempted: FieldState.Kind)
    /// Writing this shard would take the store past `QuotaPolicy.usableBytes`, as projected from
    /// the other keys' sizes this device last measured: at its last pull, or by the push itself
    /// if it has not pulled since launch or since the last account change. Nothing was written.
    case quotaExceeded(projectedBytes: Int, limitBytes: Int)
    /// Writing this shard would take the store past `QuotaPolicy.maxKeys`. Nothing was written.
    case keyLimitExceeded(projectedKeys: Int, limitKeys: Int)
    /// This install's own key holds a shard in a newer format (the app was downgraded). The engine
    /// refuses to overwrite it.
    case ownShardWrittenByNewerVersion(Int)
    case encodingFailed
}

/// What a pull observed. These are the engine's telemetry: forward them to your logging.
public enum SyncEvent: Sendable, Equatable {
    /// A value this device was showing was replaced by a merge. `by` is the install whose write
    /// won. It is normally another install. It names this install when this install's own key
    /// holds values that this engine did not see when it read the key. There are two ways: the
    /// engine could not see them yet (it loaded the key as absent or unreadable, for example after
    /// a reinstall that kept its `NodeID` and loaded before the first download), or
    /// another device writes under the same `NodeID` (copied by a backup restore or a device
    /// migration; see the README's *Honest limits*). A wall clock set back does not cause it.
    case overridden(field: FieldKey, previous: SettingValue, current: SettingValue, by: NodeID)
    /// Two app versions declared `field` as different kinds; the higher kind won everywhere.
    case kindConflict(field: FieldKey, winner: FieldState.Kind)
    /// Merged state carries a timestamp from `node` this far ahead of the local wall clock.
    /// Reported on every pull until real time catches up.
    case clockSkew(node: NodeID, aheadByMillis: Int64)
    /// A shard this version does not merge now: newer format, corrupt, or (another install's)
    /// carrying timestamps beyond `maxAcceptedFutureMillis`. Another install's unreadable shard is
    /// left in place and never retired; a far-future one is merged once real time catches up.
    /// This install's own corrupt key is replaced by its next write (an install with no
    /// settings yet writes nothing, so the key stays until it does).
    case unreadableShard(key: String, reason: UnreadableReason)
    /// A stale shard was deleted because a live shard already contained all of it.
    case retiredShard(node: NodeID, dominatedBy: NodeID)

    public enum UnreadableReason: Sendable, Equatable {
        case newerFormat(Int)
        case corrupt
        case timestampsTooFarAhead
    }
}

public struct PullReport: Sendable, Equatable {
    /// Shards decoded and merged.
    public let shardsMerged: Int
    /// Whether the local state changed.
    public let changed: Bool
    public let events: [SyncEvent]
    /// `true` if `resetForAccountChange()` ran while this pull was reading; its results were
    /// discarded rather than merged into the new account's state.
    public let abandoned: Bool
}

/// The result of `sync()`: the pull's report, and the push's outcome or error.
public struct SyncReport: Sendable, Equatable {
    public let pull: PullReport
    public let push: Result<PushOutcome, SyncError>
}

public enum PushOutcome: Sendable, Equatable {
    /// The shard was written; `bytes` counts the key name plus the encoded value.
    case written(bytes: Int)
    /// The store already holds this device's current state.
    case unchanged
    /// The account changed during this push. If it had already written, the write was taken back
    /// if a read just before the delete showed the key still held it; otherwise nothing was
    /// written.
    case withdrawnAfterAccountChange
}
