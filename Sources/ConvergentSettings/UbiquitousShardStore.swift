#if canImport(Darwin)
import Foundation

/// `ShardStore` over iCloud key-value storage (`NSUbiquitousKeyValueStore.default`).
///
/// The app needs the iCloud key-value storage entitlement
/// (`com.apple.developer.ubiquity-kvstore-identifier`). Without it the store still works as a
/// local-only cache. This adapter is compiled in CI but has **not** been exercised against a real
/// iCloud account; the tests and the demo use `SimulatedKeyValueCloud`.
public actor UbiquitousShardStore: ShardStore {
    private let kvs: NSUbiquitousKeyValueStore
    /// When the last `.serverChange` or `.initialSync` notification arrived through
    /// `externalChanges()`, on a monotonic clock that ignores changes to the wall clock.
    private var lastDownload: ContinuousClock.Instant?
    /// How long after such a notification the view is treated as current.
    private let freshnessWindow: Duration
    private let now: @Sendable () -> ContinuousClock.Instant

    /// `freshnessWindow`: how long after a download notification `viewIsCurrent()` returns
    /// `true`, measured on a monotonic clock. Negative values are treated as zero.
    public init(freshnessWindow: Duration = .seconds(60)) {
        self.init(freshnessWindow: freshnessWindow, now: { ContinuousClock.now })
    }

    init(freshnessWindow: Duration, now: @escaping @Sendable () -> ContinuousClock.Instant) {
        kvs = NSUbiquitousKeyValueStore.default
        self.freshnessWindow = max(.zero, freshnessWindow)
        self.now = now
    }

    /// Declared `async` so it, not the protocol extension's default, is the witness for
    /// `ShardStore.viewIsCurrent()`.
    ///
    /// A heuristic, because iCloud exposes no "your copy is current" signal: `true` only within
    /// `freshnessWindow` of a `.serverChange` or `.initialSync` notification delivered through
    /// this store's `externalChanges()` stream, and never after an `.accountChange` until the next
    /// such notification. Retirement therefore runs only right after the system has downloaded
    /// changes, and never on a device that has not heard from iCloud.
    public func viewIsCurrent() async -> Bool {
        guard let lastDownload else { return false }
        return now() - lastDownload <= freshnessWindow
    }

    public func data(forKey key: String) -> Data? {
        kvs.data(forKey: key)
    }

    public func setData(_ data: Data, forKey key: String) {
        kvs.set(data, forKey: key)
    }

    public func removeValue(forKey key: String) {
        kvs.removeObject(forKey: key)
    }

    public func allKeys() -> [String] {
        Array(kvs.dictionaryRepresentation.keys)
    }

    /// Sizes every key, whatever its value type: `Data` and strings by their byte count, other
    /// property-list values by their binary property-list encoding. Apple does not document how
    /// it counts toward the quota, so this is an estimate.
    public func entrySizes() async -> [String: Int] {
        var sizes: [String: Int] = [:]
        for (key, value) in kvs.dictionaryRepresentation {
            let valueBytes: Int
            if let data = value as? Data {
                valueBytes = data.count
            } else if let string = value as? String {
                valueBytes = string.utf8.count
            } else {
                valueBytes = (try? PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0))?.count ?? 0
            }
            sizes[key] = Saturating.add(key.utf8.count, valueBytes)
        }
        return sizes
    }

    /// Flags local changes for upload and reconciles the in-memory and on-disk copies. It does not
    /// wait for a download; the system decides when data moves. Returns `false` if the app lacks
    /// the entitlement.
    @discardableResult
    public func synchronize() -> Bool {
        kvs.synchronize()
    }

    /// External change notifications, reduced to `Sendable` values. Create the stream before the
    /// launch-time `synchronize()` and `sync()`, so no notification is missed. Call this once per
    /// store: the freshness signal behind `viewIsCurrent()` is ordered only within one stream.
    ///
    /// Call `SettingsSyncEngine.sync()` on `.serverChange` and `.initialSync`; treat
    /// `.quotaViolation` as a signal to inspect `SyncReport.push` and shrink the app's other keys;
    /// call
    /// `SettingsSyncEngine.resetForAccountChange()` and then `sync()` on `.accountChange`, so the
    /// previous account's settings are not carried into the new account, except in the windows
    /// the README lists under *Honest limits*, including pushes that complete before the app
    /// handles `.accountChange`.
    public nonisolated func externalChanges() -> AsyncStream<ExternalChange> {
        AsyncStream { continuation in
            // Notifications go through one ordered internal stream and one consumer task, so the
            // freshness signal is updated in arrival order and an old account's server change can
            // never be recorded after the account change that followed it.
            let (raw, rawContinuation) = AsyncStream<ExternalChange>.makeStream()
            let token = NotificationCenter.default.addObserver(
                forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                object: NSUbiquitousKeyValueStore.default,
                queue: nil
            ) { notification in
                rawContinuation.yield(ExternalChange(userInfo: notification.userInfo))
            }
            let consumer = Task { [self] in
                for await change in raw {
                    await record(change)
                    continuation.yield(change)
                }
                continuation.finish()
            }
            let box = ObserverToken(token)
            continuation.onTermination = { _ in
                NotificationCenter.default.removeObserver(box.token)
                rawContinuation.finish()
                consumer.cancel()
            }
        }
    }

    /// A download makes the view current; an account change makes it unknown until the next
    /// download notification.
    func record(_ change: ExternalChange) {
        switch change.reason {
        case .serverChange, .initialSync: lastDownload = now()
        case .accountChange: lastDownload = nil
        case .quotaViolation, .unknown: break
        }
    }
}

/// Holds a notification observer token so it can be removed from the stream's `@Sendable`
/// termination handler. `@unchecked` is sound here: the token is immutable after init and is
/// only ever passed to `NotificationCenter.removeObserver`, which is thread-safe.
private final class ObserverToken: @unchecked Sendable {
    let token: any NSObjectProtocol
    init(_ token: any NSObjectProtocol) { self.token = token }
}

/// One `didChangeExternallyNotification`, as plain values.
public struct ExternalChange: Sendable, Equatable {
    public enum Reason: Sendable, Equatable {
        case serverChange
        case initialSync
        case quotaViolation
        case accountChange
        case unknown(Int)
    }

    public let reason: Reason
    public let changedKeys: [String]

    public init(reason: Reason, changedKeys: [String]) {
        self.reason = reason
        self.changedKeys = changedKeys
    }

    init(userInfo: [AnyHashable: Any]?) {
        let raw = userInfo?[NSUbiquitousKeyValueStoreChangeReasonKey] as? Int ?? -1
        switch raw {
        case NSUbiquitousKeyValueStoreServerChange: reason = .serverChange
        case NSUbiquitousKeyValueStoreInitialSyncChange: reason = .initialSync
        case NSUbiquitousKeyValueStoreQuotaViolationChange: reason = .quotaViolation
        case NSUbiquitousKeyValueStoreAccountChange: reason = .accountChange
        default: reason = .unknown(raw)
        }
        changedKeys = userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String] ?? []
    }
}
#endif
