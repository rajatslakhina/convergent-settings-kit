import Foundation

/// The narrow surface the engine needs from a key-value store.
///
/// It matches what `NSUbiquitousKeyValueStore` actually offers: per-key reads and writes, no
/// transactions, no compare-and-swap. Every correctness argument in this library is made
/// against that weak contract, which is why it never relies on two writers sharing a key.
public protocol ShardStore: Sendable {
    func data(forKey key: String) async -> Data?
    func setData(_ data: Data, forKey key: String) async
    func removeValue(forKey key: String) async
    func allKeys() async -> [String]
    /// Every key in the store with the size it occupies (key bytes plus value bytes), including
    /// keys the app stores for other purposes. Used for quota projection.
    func entrySizes() async -> [String: Int]
    /// Whether this device's view of the store is known to be current. The engine retires stale
    /// shards only when this is `true`, because a delete planned from an out-of-date view can hit
    /// a shard that has since been rewritten.
    func viewIsCurrent() async -> Bool
}

extension ShardStore {
    /// Default: `false`, so a store that cannot vouch for its view never triggers retirement.
    public func viewIsCurrent() async -> Bool { false }

    /// Default: sizes every key whose value is `Data`; other keys count as their name only.
    public func entrySizes() async -> [String: Int] {
        var sizes: [String: Int] = [:]
        for key in await allKeys() {
            let valueBytes = await data(forKey: key)?.count ?? 0
            sizes[key] = Saturating.add(key.utf8.count, valueBytes)
        }
        return sizes
    }
}

/// An in-process model of a per-key last-writer-wins cloud store with offline devices.
///
/// Each device has a local view. Writes land in the local view at once; while the device is
/// online they also reach the server immediately, and while offline they queue. On `sync`, a
/// device flushes its queue in order (so the *last arrival* wins per key, as with iCloud
/// key-value storage) and then replaces its view with the server's. Used by the tests and the
/// demo app; it is not a network client.
public actor SimulatedKeyValueCloud {
    private struct Device {
        var view: [String: Data] = [:]
        var pending: [(key: String, data: Data?)] = []
        var online = true
    }

    private var server: [String: Data] = [:]
    private var devices: [String: Device] = [:]

    public init() {}

    /// A store handle for `device`. A device starts online with an empty view; it gets its
    /// first view of the server on its first `sync(device:)`.
    public nonisolated func store(for device: String) -> SimulatedDeviceStore {
        SimulatedDeviceStore(cloud: self, device: device)
    }

    /// Coming back online flushes the device's queued writes in order, so a queued write can
    /// never land on the server after a newer write from the same device.
    public func setOnline(_ online: Bool, device: String) {
        var state = devices[device] ?? Device()
        state.online = online
        if online {
            for write in state.pending {
                server[write.key] = write.data
            }
            state.pending.removeAll()
        }
        devices[device] = state
    }

    public func isOnline(_ device: String) -> Bool {
        devices[device]?.online ?? true
    }

    /// Flushes `device`'s queued writes (in order) and refreshes its view. No-op while offline.
    public func sync(device: String) {
        var state = devices[device] ?? Device()
        guard state.online else { return }
        for write in state.pending {
            server[write.key] = write.data
        }
        state.pending.removeAll()
        state.view = server
        devices[device] = state
    }

    /// The server's current contents, for inspection.
    public func serverSnapshot() -> [String: Data] { server }

    func read(device: String, key: String) -> Data? {
        devices[device]?.view[key]
    }

    func write(device: String, key: String, data: Data?) {
        var state = devices[device] ?? Device()
        state.view[key] = data
        if state.online {
            server[key] = data
        } else {
            state.pending.append((key, data))
        }
        devices[device] = state
    }

    /// Online, nothing queued, and the device's view equals the server.
    func isViewCurrent(device: String) -> Bool {
        guard let state = devices[device] else { return server.isEmpty }
        return state.online && state.pending.isEmpty && state.view == server
    }

    func keys(device: String) -> [String] {
        devices[device].map { Array($0.view.keys) } ?? []
    }
}

/// One device's handle onto a `SimulatedKeyValueCloud`.
public struct SimulatedDeviceStore: ShardStore {
    public let cloud: SimulatedKeyValueCloud
    public let device: String

    public func data(forKey key: String) async -> Data? {
        await cloud.read(device: device, key: key)
    }

    public func setData(_ data: Data, forKey key: String) async {
        await cloud.write(device: device, key: key, data: data)
    }

    public func removeValue(forKey key: String) async {
        await cloud.write(device: device, key: key, data: nil)
    }

    public func allKeys() async -> [String] {
        await cloud.keys(device: device)
    }

    public func viewIsCurrent() async -> Bool {
        await cloud.isViewCurrent(device: device)
    }
}
