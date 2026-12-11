import Foundation

/// Keeps one install's settings convergent with every other install on the same account.
///
/// The design in four rules:
/// 1. **One writer per key.** Each install writes only `cs.shard.<its NodeID>`. Other installs
///    never write it; they may only delete it, under rule 4.
/// 2. **Shards hold the full state, and they only grow.** A shard is this install's entire merged
///    state. Before its first write, an engine reads and joins whatever its own key already holds,
///    so a fresh engine (after an app relaunch) never overwrites its shard with less. Writes are
///    serialised (at most one in flight) and each writes the state current at that moment.
/// 3. **Merge is a join.** Readers fold every shard with `joined(with:)`, whose laws make the
///    result independent of arrival order and duplication.
/// 4. **Retire only what a fresh shard dominates.** A stale shard is deleted only when a *fresh*
///    shard (written within `staleAfterMillis`) already contains all of it. A dominator always
///    has a later write time than its victim, so deletions cannot form a cycle, and the latest
///    write holding any piece of information is never deleted. Engines rewrite their own shard
///    at least every `staleAfterMillis / 2` while they keep pushing, so installs in use stay fresh.
///
/// Actor reentrancy: every `await` in this type is a store call. State changes made while a call
/// is suspended (edits, other pulls) are never overwritten, because remote data is always
/// *joined into* the current state rather than assigned over a snapshot taken before the await.
///
/// State is held in memory. The store's own on-device copy is the durable record, so an edit
/// survives an app kill only once it has been pushed. A new engine must `load()` (or `pull()`)
/// before it accepts edits: an increment or a timestamp issued without the install's previous
/// state would lose to that state when the two are joined.
public actor SettingsSyncEngine {
    public nonisolated let node: NodeID
    private let store: any ShardStore
    private let policy: SyncPolicy
    private let now: @Sendable () -> Int64

    private var clock: HybridLogicalClock
    private var state = SettingsState.empty
    /// What this engine believes its own key currently holds (`nil`: absent).
    private var cloudOwnState: SettingsState?
    /// The write time of the own shard currently in the store, if known.
    private var cloudOwnWrittenAt: Int64?
    /// Whether this engine has read its own key since it was created or reset.
    private var ownKeyLoaded = false
    /// Sizes (key + value bytes) of every *other* key, as of the last pull.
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

    // MARK: Editing (in memory until the next push)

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

    /// Adds `element` to a set-backed setting. Returns the timestamp of the add.
    @discardableResult
    public func insert(_ element: String, into field: FieldKey) throws(SyncError) -> HLCTimestamp {
        try requireKind(.set, for: field)
        try validate(element)
        let stamp = clock.tick(now: now())
        merge(field, .set(LWWElementSet().inserting(element, at: stamp)))
        return stamp
    }

    /// Removes `element` from a set-backed setting. Returns the timestamp of the remove.
    @discardableResult
    public func remove(_ element: String, from field: FieldKey) throws(SyncError) -> HLCTimestamp {
        try requireKind(.set, for: field)
        try validate(element)
        let stamp = clock.tick(now: now())
        merge(field, .set(LWWElementSet().removing(element, at: stamp)))
        return stamp
    }

    private func merge(_ field: FieldKey, _ fieldState: FieldState) {
        state = state.joined(with: SettingsState(fields: [field: fieldState]))
    }

    private func requireKind(_ kind: FieldState.Kind, for field: FieldKey) throws(SyncError) {
        guard ownKeyLoaded else { throw .notLoaded }
        if let existing = state[field], existing.kind != kind {
            throw .kindMismatch(field: field, existing: existing.kind, attempted: kind)
        }
    }

    private func validate(_ element: String) throws(SyncError) {
        guard (1...64).contains(element.utf8.count) else { throw .invalidElement(element) }
    }

    // MARK: Sync

    /// `pull()` then `push()`. Never throws: a failed push is returned next to the pull report,
    /// so the pull's events are never lost.
    @discardableResult
    public func sync() async -> SyncReport {
        let report = await pull()
        let outcome: Result<PushOutcome, SyncError>
        do {
            outcome = .success(try await push())
        } catch {
            outcome = .failure(error)
        }
        return SyncReport(pull: report, push: outcome)
    }

    /// Reads every shard, joins them into local state, and retires stale shards that a fresh
    /// shard dominates.
    public func pull() async -> PullReport {
        let startGeneration = generation
        var events: [SyncEvent] = []
        var shards: [ShardEnvelope] = []
        var ownOnCloud: ShardEnvelope?
        var ownKeyIsNewer = false

        let sizes = await store.entrySizes()
        for key in sizes.keys.sorted() where ShardCodec.node(forKey: key) != nil {
            guard let data = await store.data(forKey: key) else { continue }
            switch ShardCodec.decode(data, key: key) {
            case let .shard(envelope):
                if envelope.node == node { ownOnCloud = envelope }
                shards.append(envelope)
            case let .newerFormat(version):
                if key == ownKey { ownKeyIsNewer = true }
                events.append(.unreadableShard(key: key, reason: .newerFormat(version)))
            case .corrupt:
                events.append(.unreadableShard(key: key, reason: .corrupt))
            }
        }

        guard generation == startGeneration else { return Self.abandonedReport }

        // No suspension from here until retirement: the merge below is atomic on the actor.
        let current = now()
        let horizon = Saturating.add(current, policy.maxAcceptedFutureMillis)
        var accepted: [ShardEnvelope] = []
        for shard in shards {
            if let latest = shard.state.maxStamp, latest.wallMillis > horizon {
                events.append(.unreadableShard(key: ShardCodec.key(for: shard.node), reason: .timestampsTooFarAhead))
            } else {
                accepted.append(shard)
            }
        }

        otherKeyBytes = sizes.filter { $0.key != ownKey }
        cloudOwnState = ownOnCloud?.state
        cloudOwnWrittenAt = ownOnCloud?.writtenAtMillis
        // An own key in a newer format stays "not loaded": edits and pushes keep refusing.
        ownKeyLoaded = !ownKeyIsNewer
        let remote = accepted.reduce(SettingsState.empty) { $0.joined(with: $1.state) }
        let before = state
        state = state.joined(with: remote)
        if let latest = remote.maxStamp { clock.observe(latest) }
        events += Self.mergeEvents(before: before, after: state)
        events += Self.skewEvents(in: remote, local: node, now: current, tolerance: policy.maxForwardSkewMillis)

        let plan = Self.retirementPlan(shards: accepted, owner: node, now: current,
                                       staleAfterMillis: policy.staleAfterMillis)
        for retirement in plan {
            let key = ShardCodec.key(for: retirement.victim)
            await store.removeValue(forKey: key)
            guard generation == startGeneration else { return Self.abandonedReport }
            otherKeyBytes[key] = nil
            events.append(.retiredShard(node: retirement.victim, dominatedBy: retirement.dominator))
        }

        return PullReport(shardsMerged: accepted.count, changed: state != before, events: events, abandoned: false)
    }

    /// Writes this install's full state to its own key if the store does not already hold it,
    /// or once the stored copy is older than half of `staleAfterMillis` (a heartbeat that keeps
    /// an install in use from ever looking stale to its peers).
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

        if !ownKeyLoaded {
            try await loadOwnShard()
            guard generation == startGeneration else { return .withdrawnAfterAccountChange }
        }

        var heartbeatDue = ownShardIsAgeing
        var written: Int?
        while heartbeatDue || cloudOwnState != state {
            heartbeatDue = false
            if cloudOwnState == nil && state.fields.isEmpty { break }  // nothing to say yet
            let snapshot = state
            let writtenAt = now()
            let envelope = ShardEnvelope(node: node, writtenAtMillis: writtenAt, state: snapshot)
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
            cloudOwnWrittenAt = writtenAt
            written = ownBytes
        }
        return written.map { .written(bytes: $0) } ?? .unchanged
    }

    /// Reads this install's own key and joins it into memory, so edits build on what the install
    /// already wrote. Call at launch (or call `pull()`, which does this and more) before editing;
    /// edits throw `SyncError.notLoaded` until one of them has run. Throws
    /// `ownShardWrittenByNewerVersion` if the key holds a newer format, which the engine will
    /// neither merge nor overwrite.
    public func load() async throws(SyncError) {
        guard !ownKeyLoaded else { return }
        try await loadOwnShard()
    }

    private func loadOwnShard() async throws(SyncError) {
        let startGeneration = generation
        let data = await store.data(forKey: ownKey)
        guard generation == startGeneration else { return }
        if let data {
            switch ShardCodec.decode(data, key: ownKey) {
            case let .shard(envelope):
                state = state.joined(with: envelope.state)
                if let latest = envelope.state.maxStamp { clock.observe(latest) }
                cloudOwnState = envelope.state
                cloudOwnWrittenAt = envelope.writtenAtMillis
            case let .newerFormat(version):
                throw .ownShardWrittenByNewerVersion(version)
            case .corrupt:
                break  // Nothing recoverable; the next write replaces it.
            }
        }
        ownKeyLoaded = true
    }

    /// The stored own shard exists and is older than half the staleness threshold.
    private var ownShardIsAgeing: Bool {
        guard cloudOwnState != nil, let writtenAt = cloudOwnWrittenAt else { return false }
        return Saturating.subtract(now(), writtenAt) > policy.staleAfterMillis / 2
    }

    /// Call when the iCloud account changes, then `pull()`. Drops all local state so the previous
    /// account's settings are never written into the new account. Pulls and pushes already in
    /// flight notice the change after their next await: a pull discards what it read and stops
    /// retiring, and a push deletes the key it just wrote.
    public func resetForAccountChange() {
        generation = Saturating.add(generation, 1)
        state = .empty
        cloudOwnState = nil
        cloudOwnWrittenAt = nil
        ownKeyLoaded = false
        otherKeyBytes = [:]
    }

    // MARK: Pure policy (internal for tests)

    private static let abandonedReport = PullReport(shardsMerged: 0, changed: false, events: [], abandoned: true)

    struct Retirement: Equatable {
        let victim: NodeID
        let dominator: NodeID
    }

    /// Which shards to delete. A shard is retired only if it is stale, is not the owner's, and a
    /// *fresh* shard dominates it. Fresh and stale are judged against the same `now`, so every
    /// dominator was written later than its victim: deletions made by any number of devices,
    /// whatever their clocks, cannot form a cycle, and the latest write holding a given piece of
    /// information is never deleted.
    static func retirementPlan(shards: [ShardEnvelope], owner: NodeID, now: Int64,
                               staleAfterMillis: Int64) -> [Retirement] {
        func isStale(_ shard: ShardEnvelope) -> Bool {
            Saturating.subtract(now, shard.writtenAtMillis) > staleAfterMillis
        }
        let fresh = shards.filter { !isStale($0) }
        var plan: [Retirement] = []
        for candidate in shards.sorted(by: { $0.node < $1.node })
        where candidate.node != owner && isStale(candidate) {
            if let dominator = fresh.first(where: { $0.state.dominates(candidate.state) }) {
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
