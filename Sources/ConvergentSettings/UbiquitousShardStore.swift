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

    public init() {
        kvs = NSUbiquitousKeyValueStore.default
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

    /// Asks the system to exchange data with iCloud soon. Returns `false` if the app lacks the
    /// entitlement or the in-memory and on-disk stores could not be reconciled.
    @discardableResult
    public func synchronize() -> Bool {
        kvs.synchronize()
    }

    /// External change notifications, reduced to `Sendable` values.
    ///
    /// Call `SettingsSyncEngine.pull()` on `.serverChange` and `.initialSync`; call
    /// `SettingsSyncEngine.resetForAccountChange()` and then `pull()` on `.accountChange`, so the
    /// previous account's settings are never written into the new account's store.
    public nonisolated static func externalChanges() -> AsyncStream<ExternalChange> {
        AsyncStream { continuation in
            let token = NotificationCenter.default.addObserver(
                forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                object: NSUbiquitousKeyValueStore.default,
                queue: nil
            ) { notification in
                continuation.yield(ExternalChange(userInfo: notification.userInfo))
            }
            let box = ObserverToken(token)
            continuation.onTermination = { _ in
                NotificationCenter.default.removeObserver(box.token)
            }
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
