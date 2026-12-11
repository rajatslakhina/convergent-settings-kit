import Foundation

/// Keeps one install's settings convergent with every other install on the same account.
///
/// The design in four rules:
/// 1. **One writer per key.** Each install writes only `cs.shard.<its NodeID>`. The store's
///    per-key last-writer-wins can then never discard another install's edit.
/// 2. **Shards are full states, and they only grow.** A shard is this install's entire merged
///    state. Writes are serialised (at most one in flight) and each writes the state current at
///    that moment, so a shard never regresses.
/// 3. **Merge is a join.** Readers fold every shard with `joined(with:)`, whose laws make the
///    result independent of arrival order and duplication.
/// 4. **Retire only what is dominated.** A stale shard is deleted only when a live shard already
///    contains all of it, so retirement never removes information from the store.
///
/// Actor reentrancy: every `await` in this type is a store call. State changes made while a call
/// is suspended (edits, other pulls) are never overwritten, because remote data is always
/// *joined into* the current state rather than assigned over a snapshot taken before the await.
public actor SettingsSyncEngine {
    public nonisolated let node: NodeID
    private let store: any ShardStore
    private let policy: SyncPolicy
    private let now: @Sendable () -> Int64

    private var clock: HybridLogicalClock
    private var state = SettingsState.empty
    /// What this engine believes its own key currently holds (`nil`: absent or unknown).
    private var cloudOwnState: SettingsState?
    /// Sizes (key + value bytes) of every *other* key, as of the last pull or write.
    private var otherKeyBytes: [String: Int] = [:]
    private var writeInFlight = false
    /// Bumped by `resetForAccountChange()`; in-flight work compares it after every await.
    private var generation = 0

    public static let systemMillis: @Sendable () -> Int64 = {
        Saturating.millis(fromSeconds: Date().timeIntervalSince1970)
    }

    public init(node: NodeID, store: any ShardStore, policy: SyncPolicy = .default,
                now: @escaping @Sendable () -> Int64 = SettingsSyncEngine.systemMillis) {
        self.node = node
        self.store = store
        self.policy = policy
        self.now = now
        self.clock = HybridLogicalClock(node: node)
    }

    private var ownKey: String { ShardCodec.key(for: node) }

    // MARK: Reading

    public var snapshot: SettingsState { state }

    public func value(of field: FieldKey) -> SettingValue? { state.value(of: field) }
    public func count(of field: FieldKey) -> Int64? { state.count(of: field) }
    public func members(of field: FieldKey) -> [String]? { state.members(of: field) }

    // MARK: Editing (local only until the next push)

    /// Sets a register-backed setting. Returns the timestamp the edit was issued at.
    @discardableResult
    public func set(_ value: SettingValue, for field: FieldKey) throws(SyncError) -> HLCTimestamp {
        try requireKind(.register, for: field)
        let stamp = clock.tick(now: now())
        merge(field, .register(LWWRegister(value: value, stamp: stamp)))
        return stamp
    }

    /// Adds `delta` (which may be negative) to a counter-backed setting.
    public func increment(_ field: FieldKey, by delta: Int64 = 1) throws(SyncError) {
        try requireKind(.counter, for: field)
        let current: PNCounter
        if case let .counter(existing)? = state[field] { current = existing } else { current = PNCounter() }
        merge(field, .counter(current.adding(delta, by: node)))
    }

    public func insert(_ element: String, into field: FieldKey) throws(SyncError) {
        try requireKind(.set, for: field)
        try validate(element)
        let stamp = clock.tick(now: now())
        merge(field, .set(LWWElementSet().inserting(element, at: stamp)))
    }

    public func remove(_ element: String, from field: FieldKey) throws(SyncError) {
        try requireKind(.set, for: field)
        try validate(element)
        let stamp = clock.tick(now: now())
        merge(field, .set(LWWElementSet().removing(element, at: stamp)))
    }

    private func merge(_ field: FieldKey, _ fieldState: FieldState) {
        state = state.joined(with: SettingsState(fields: [field: fieldState]))
    }

    private func requireKind(_ kind: FieldState.Kind, for field: FieldKey) throws(SyncError) {
        if let existing = state[field], existing.kind != kind {
            throw .kindMismatch(field: field, existing: existing.kind, attempted: kind)
        }
    }

    private func validate(_ element: String) throws(SyncError) {
        guard (1...64).contains(element.utf8.count) else { throw .invalidElement(element) }
    }

    // MARK: Sync

    /// `pull()` then `push()`.
    @discardableResult
    public func sync() async throws(SyncError) -> (PullReport, PushOutcome) {
        let report = await pull()
        let outcome = try await push()
        return (report, outcome)
    }

    /// Reads every shard, joins them into local state, and retires stale shards that a live
    /// shard dominates.
    public func pull() async -> PullReport {
        let startGeneration = generation
        var events: [SyncEvent] = []
        var shards: [ShardEnvelope] = []
        var sizes: [String: Int] = [:]
        var ownOnCloud: SettingsState?

        for key in await store.allKeys().sorted() {
            guard let data = await store.data(forKey: key) else { continue }
            if key != ownKey { sizes[key] = Saturating.add(key.utf8.count, data.count) }
            guard ShardCodec.node(forKey: key) != nil else { continue }
            switch ShardCodec.decode(data, key: key) {
            case let .shard(envelope):
                if envelope.node == node { ownOnCloud = envelope.state }
                shards.append(envelope)
            case let .newerFormat(version):
                events.append(.unreadableShard(key: key, reason: .newerFormat(version)))
            case .corrupt:
                events.append(.unreadableShard(key: key, reason: .corrupt))
            }
        }

        guard generation == startGeneration else { return Self.abandonedReport }

        // No suspension from here until retirement: the merge below is atomic on the actor.
        otherKeyBytes = sizes
        cloudOwnState = ownOnCloud
        let remote = shards.reduce(SettingsState.empty) { $0.joined(with: $1.state) }
        let before = state
        state = state.joined(with: remote)
        if let latest = remote.maxStamp { clock.observe(latest) }
        events += Self.mergeEvents(before: before, after: state)
        let current = now()
        events += Self.skewEvents(in: remote, local: node, now: current, tolerance: policy.maxForwardSkewMillis)

        let plan = Self.retirementPlan(shards: shards, owner: node, now: current,
                                       staleAfterMillis: policy.staleAfterMillis)
        for retirement in plan {
            guard generation == startGeneration else { break }
            let key = ShardCodec.key(for: retirement.victim)
            await store.removeValue(forKey: key)
            otherKeyBytes[key] = nil
            events.append(.retiredShard(node: retirement.victim, dominatedBy: retirement.dominator))
        }

        return PullReport(shardsMerged: shards.count, changed: state != before, events: events, abandoned: false)
    }

    /// Writes this install's full state to its own key if the store does not already hold it.
    ///
    /// At most one write is in flight. A push that arrives while another is writing returns
    /// `.coalesced`; the writing push loops until the store holds the state current at the time
    /// it finishes, so every successive write contains the previous one.
    @discardableResult
    public func push() async throws(SyncError) -> PushOutcome {
        guard !writeInFlight else { return .coalesced }
        writeInFlight = true
        defer { writeInFlight = false }
        let startGeneration = generation
        var written: Int?

        while needsWrite {
            let snapshot = state
            let envelope = ShardEnvelope(node: node, writtenAtMillis: now(), state: snapshot)
            let data: Data
            do {
                data = try ShardCodec.encode(envelope)
            } catch {
                throw .encodingFailed
            }
            let ownBytes = Saturating.add(ownKey.utf8.count, data.count)
            let projectedBytes = otherKeyBytes.values.reduce(ownBytes, Saturating.add)
            guard projectedBytes <= policy.quota.usableBytes else {
                throw .quotaExceeded(projectedBytes: projectedBytes, limitBytes: policy.quota.usableBytes)
            }
            let projectedKeys = Saturating.add(otherKeyBytes.count, 1)
            guard projectedKeys <= policy.quota.maxKeys else {
                throw .keyLimitExceeded(projectedKeys: projectedKeys, limitKeys: policy.quota.maxKeys)
            }

            await store.setData(data, forKey: ownKey)

            guard generation == startGeneration else {
                // The write may have landed in the new account's store: take it back.
                await store.removeValue(forKey: ownKey)
                return .withdrawnAfterAccountChange
            }
            cloudOwnState = snapshot
            written = ownBytes
        }
        return written.map { .written(bytes: $0) } ?? .unchanged
    }

    private var needsWrite: Bool {
        if let cloudOwnState { return cloudOwnState != state }
        return !state.fields.isEmpty
    }

    /// Call when the iCloud account changes, then `pull()`. Drops all local state so the previous
    /// account's settings are never written into the new account. Pulls and pushes already in
    /// flight notice the change after their next await: a pull discards what it read, and a push
    /// deletes the key it just wrote.
    public func resetForAccountChange() {
        generation = Saturating.add(generation, 1)
        state = .empty
        cloudOwnState = nil
        otherKeyBytes = [:]
    }

    // MARK: Pure policy (internal for tests)

    private static let abandonedReport = PullReport(shardsMerged: 0, changed: false, events: [], abandoned: true)

    struct Retirement: Equatable {
        let victim: NodeID
        let dominator: NodeID
    }

    /// Which shards to delete. A shard is retired only if it is stale, is not the owner's, and
    /// some *other* shard that is live (fresh, or the owner's own) dominates it. Because live
    /// shards only grow, a shard that dominates the victim now still dominates it after any later
    /// write, so the deletion never removes information from the store.
    static func retirementPlan(shards: [ShardEnvelope], owner: NodeID, now: Int64,
                               staleAfterMillis: Int64) -> [Retirement] {
        func isStale(_ shard: ShardEnvelope) -> Bool {
            Saturating.subtract(now, shard.writtenAtMillis) > staleAfterMillis
        }
        let live = shards.filter { $0.node == owner || !isStale($0) }
        var plan: [Retirement] = []
        for candidate in shards.sorted(by: { $0.node < $1.node })
        where candidate.node != owner && isStale(candidate) {
            if let dominator = live.first(where: { $0.node != candidate.node && $0.state.dominates(candidate.state) }) {
                plan.append(Retirement(victim: candidate.node, dominator: dominator.node))
            }
        }
        return plan
    }

    static func mergeEvents(before: SettingsState, after: SettingsState) -> [SyncEvent] {
        var events: [SyncEvent] = []
        for (field, now) in after.fields.sorted(by: { $0.key < $1.key }) {
            guard let previous = before[field] else { continue }
            if previous.kind != now.kind {
                events.append(.kindConflict(field: field, winner: now.kind))
            } else if case let .register(old) = previous, case let .register(new) = now,
                      old.value != new.value {
                events.append(.overridden(field: field, previous: old.value, current: new.value, by: new.stamp.node))
            }
        }
        return events
    }

    static func skewEvents(in state: SettingsState, local: NodeID, now: Int64, tolerance: Int64) -> [SyncEvent] {
        var latestByNode: [NodeID: Int64] = [:]
        for stamp in state.allStamps where stamp.node != local {
            latestByNode[stamp.node] = max(latestByNode[stamp.node] ?? .min, stamp.wallMillis)
        }
        let threshold = Saturating.add(now, tolerance)
        return latestByNode.sorted(by: { $0.key < $1.key }).compactMap { node, wall in
            wall > threshold ? .clockSkew(node: node, aheadByMillis: Saturating.subtract(wall, now)) : nil
        }
    }
}

extension SettingsState {
    /// Every timestamp in the state (register stamps and set marks).
    var allStamps: [HLCTimestamp] {
        var stamps: [HLCTimestamp] = []
        for field in fields.values {
            switch field {
            case let .register(register):
                stamps.append(register.stamp)
            case .counter:
                break
            case let .set(set):
                for marks in set.elements.values {
                    if let added = marks.added { stamps.append(added) }
                    if let removed = marks.removed { stamps.append(removed) }
                }
            }
        }
        return stamps
    }
}
