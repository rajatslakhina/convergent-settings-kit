import Foundation

/// Keeps one install's settings convergent with every other install on the same account.
///
/// The design in four rules:
/// 1. **One writer per key.** Each install writes only `cs.shard.<its NodeID>`. Other installs
///    never write it; they may only delete it, under rule 4.
/// 2. **Shards hold the full state, and they only grow.** A shard is this install's entire merged
///    state. Before it accepts edits or writes, an engine reads and joins whatever its own key
///    already holds, so an app relaunch never writes less than its shard held. Writes are
///    serialised: a push that finds another in flight waits for it, then writes whatever is
///    still missing.
/// 3. **Merge is a join.** Readers fold every shard with `joined(with:)`, whose laws make the
///    result independent of arrival order and duplication.
/// 4. **Retire only what a fresh shard dominates, from a current view.** A stale shard is deleted
///    only when a *fresh* shard already contains all of it, only when the store reports its view
///    as current, and only if the victim's bytes are unchanged when re-read just before the
///    delete. For deletions planned from the same view, every dominator was written after its
///    victim, so deletions cannot form a cycle. Engines rewrite their own shard once it is half
///    way to stale, so installs in use stay fresh.
///
/// Actor reentrancy: every `await` in this type is either a store call or a wait for the push in
/// flight. After an await, and before using anything it read, the code re-checks `writeInFlight`
/// or `generation` (a pull checks once, after all its reads; the withdrawal path after an
/// account change is already abandoning its work, so it does not re-check). Settings changes
/// made while a call is suspended (edits, other pulls) are never overwritten, because remote data is always
/// *joined into* the current `state` rather than assigned over a snapshot taken before the await.
/// Bookkeeping (what the engine believes its own key holds, other keys' sizes) may be refreshed
/// from a read that a concurrent write has since overtaken; the effect is a redundant write. A
/// pull waits for any push already writing, so it never reads a write that is being withdrawn.
///
/// State is held in memory. The store's own on-device copy is the durable record, so an edit
/// survives an app kill only once it has been pushed.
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
    /// Sizes (key + value bytes) of every *other* key; `nil` until measured.
    private var otherKeyBytes: [String: Int]?
    private var writeInFlight = false
    private var writeWaiters: [CheckedContinuation<Void, Never>] = []
    /// How many pushes, and how many pulls or loads, have waited behind a push (for tests).
    private(set) var pushesThatWaited = 0
    private(set) var pullsThatWaited = 0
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

    /// Sets a register-backed setting. Text is stored in Unicode Normalization Form C.
    /// Returns the timestamp the edit was issued at.
    @discardableResult
    public func set(_ value: SettingValue, for field: FieldKey) throws(SyncError) -> HLCTimestamp {
        try requireKind(.register, for: field)
        let stamp = clock.tick(now: now())
        merge(field, .register(LWWRegister(value: value.normalized, stamp: stamp)))
        return stamp
    }

    /// Adds `delta` (which may be negative) to a counter-backed setting.
    public func increment(_ field: FieldKey, by delta: Int64 = 1) throws(SyncError) {
        try requireKind(.counter, for: field)
        let current: PNCounter
        if case let .counter(existing)? = state[field] { current = existing } else { current = PNCounter() }
        merge(field, .counter(current.adding(delta, by: node)))
    }

    /// Adds `element` (normalised to NFC) to a set-backed setting. Returns the timestamp of the add.
    @discardableResult
    public func insert(_ element: String, into field: FieldKey) throws(SyncError) -> HLCTimestamp {
        try requireKind(.set, for: field)
        let element = try validated(element)
        let stamp = clock.tick(now: now())
        merge(field, .set(LWWElementSet().inserting(element, at: stamp)))
        return stamp
    }

    /// Removes `element` (normalised to NFC) from a set-backed setting. Returns the timestamp.
    @discardableResult
    public func remove(_ element: String, from field: FieldKey) throws(SyncError) -> HLCTimestamp {
        try requireKind(.set, for: field)
        let element = try validated(element)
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

    private func validated(_ element: String) throws(SyncError) -> String {
        let normalized = element.precomposedStringWithCanonicalMapping
        guard (1...64).contains(normalized.utf8.count) else { throw .invalidElement(element) }
        return normalized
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
    /// shard dominates (only when the store reports its view as current).
    public func pull() async -> PullReport {
        // Let an in-flight push finish first, including a withdrawal after an account change,
        // so this pull never reads a write that is about to be taken back.
        await waitForWriter()
        let startGeneration = generation
        var events: [SyncEvent] = []
        var shards: [(envelope: ShardEnvelope, bytes: Data)] = []
        var ownOnCloud: ShardEnvelope?
        var ownKeyIsNewer = false

        let viewIsCurrent = await store.viewIsCurrent()
        let sizes = await store.entrySizes()
        for key in sizes.keys.sorted() where ShardCodec.node(forKey: key) != nil {
            guard let data = await store.data(forKey: key) else { continue }
            switch ShardCodec.decode(data, key: key) {
            case let .shard(envelope):
                if envelope.node == node { ownOnCloud = envelope }
                shards.append((envelope, data))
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
        var accepted: [(envelope: ShardEnvelope, bytes: Data)] = []
        for shard in shards {
            // This install's own shard is always merged: it holds this install's own writes,
            // and skipping it would let the next push overwrite them with less.
            if shard.envelope.node != node, let latest = shard.envelope.state.maxStamp, latest.wallMillis > horizon {
                events.append(.unreadableShard(key: ShardCodec.key(for: shard.envelope.node), reason: .timestampsTooFarAhead))
            } else {
                accepted.append(shard)
            }
        }

        otherKeyBytes = sizes.filter { $0.key != ownKey }
        cloudOwnState = ownOnCloud?.state
        cloudOwnWrittenAt = ownOnCloud?.writtenAtMillis
        // An own key in a newer format stays "not loaded": edits and pushes keep refusing.
        let wasLoaded = ownKeyLoaded
        ownKeyLoaded = !ownKeyIsNewer
        let remote = accepted.reduce(SettingsState.empty) { $0.joined(with: $1.envelope.state) }
        let before = state
        state = state.joined(with: remote)
        if let latest = remote.maxStamp { clock.observe(latest) }
        // On a first pull after a relaunch, this install's own values live in its shard, not
        // in memory: compare against them so an override of this install's value is reported.
        let eventBaseline = wasLoaded ? before : before.joined(with: ownOnCloud?.state ?? .empty)
        events += Self.mergeEvents(before: eventBaseline, after: state)
        events += Self.skewEvents(in: remote, local: node, now: current, tolerance: policy.maxForwardSkewMillis)

        guard viewIsCurrent else {
            return PullReport(shardsMerged: accepted.count, changed: state != before, events: events, abandoned: false)
        }
        let plan = Self.retirementPlan(shards: accepted.map(\.envelope), owner: node, now: current,
                                       staleAfterMillis: policy.staleAfterMillis)
        let plannedBytes = Dictionary(accepted.map { ($0.envelope.node, $0.bytes) }, uniquingKeysWith: { first, _ in first })
        for retirement in plan {
            let key = ShardCodec.key(for: retirement.victim)
            // Re-read just before deleting: if the victim has been rewritten since the plan was
            // made, it is no longer the version the plan was checked against.
            let latest = await store.data(forKey: key)
            guard generation == startGeneration else { return Self.abandonedReport }
            guard let latest, latest == plannedBytes[retirement.victim] else { continue }
            await store.removeValue(forKey: key)
            guard generation == startGeneration else { return Self.abandonedReport }
            otherKeyBytes?[key] = nil
            events.append(.retiredShard(node: retirement.victim, dominatedBy: retirement.dominator))
        }

        return PullReport(shardsMerged: accepted.count, changed: state != before, events: events, abandoned: false)
    }

    /// Writes this install's full state to its own key if the store does not already hold it,
    /// or once the stored copy is half way to stale (a heartbeat that keeps an install in use
    /// from ever looking stale to its peers).
    ///
    /// Pushes are serialised. A push that finds another in flight waits for it to finish, then
    /// runs its own check, so its outcome and any error describe the state current when it ran.
    @discardableResult
    public func push() async throws(SyncError) -> PushOutcome {
        while writeInFlight {
            pushesThatWaited = Saturating.add(pushesThatWaited, 1)
            await withCheckedContinuation { writeWaiters.append($0) }
        }
        writeInFlight = true
        defer {
            writeInFlight = false
            let waiters = writeWaiters
            writeWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
        let startGeneration = generation

        if !ownKeyLoaded {
            try await loadOwnShard()
        }
        let sizes: [String: Int]? = otherKeyBytes == nil ? await store.entrySizes() : nil
        guard generation == startGeneration else { return .withdrawnAfterAccountChange }
        if let sizes {
            otherKeyBytes = sizes.filter { $0.key != ownKey }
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
            let others = otherKeyBytes ?? [:]
            let ownBytes = Saturating.add(ownKey.utf8.count, data.count)
            let projectedBytes = others.values.reduce(ownBytes, Saturating.add)
            guard projectedBytes <= policy.quota.usableBytes else {
                throw .quotaExceeded(projectedBytes: projectedBytes, limitBytes: policy.quota.usableBytes)
            }
            let projectedKeys = Saturating.add(others.count, 1)
            guard projectedKeys <= policy.quota.maxKeys else {
                throw .keyLimitExceeded(projectedKeys: projectedKeys, limitKeys: policy.quota.maxKeys)
            }

            await store.setData(data, forKey: ownKey)

            guard generation == startGeneration else {
                // The write may have landed in the new account's store: take it back, unless
                // the key no longer holds exactly what this push wrote.
                if await store.data(forKey: ownKey) == data {
                    await store.removeValue(forKey: ownKey)
                }
                cloudOwnState = nil
                cloudOwnWrittenAt = nil
                return .withdrawnAfterAccountChange
            }
            cloudOwnState = snapshot
            cloudOwnWrittenAt = writtenAt
            written = ownBytes
        }
        return written.map { .written(bytes: $0) } ?? .unchanged
    }

    /// Waits until no push is writing.
    private func waitForWriter() async {
        while writeInFlight {
            pullsThatWaited = Saturating.add(pullsThatWaited, 1)
            await withCheckedContinuation { writeWaiters.append($0) }
        }
    }

    /// Reads this install's own key and joins it into memory, so edits build on what the install
    /// already wrote. Call at launch (or call `pull()`, which does this and more) before editing;
    /// edits throw `SyncError.notLoaded` until one of them has run.
    ///
    /// Throws `ownShardWrittenByNewerVersion` if the key holds a newer format, which the engine
    /// will neither merge nor overwrite, and `accountChanged` if `resetForAccountChange()` ran
    /// while it was reading.
    public func load() async throws(SyncError) {
        // Like pull(): never read a write that an in-flight push is about to withdraw.
        await waitForWriter()
        guard !ownKeyLoaded else { return }
        let startGeneration = generation
        try await loadOwnShard()
        guard generation == startGeneration else { throw .accountChanged }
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

    /// Call when the iCloud account changes, then `sync()`. Drops all local state so the previous
    /// account's settings are never written into the new account. Work already in flight notices
    /// the change after its next await: a pull discards what it read and stops retiring, a push
    /// deletes the key it just wrote if a read just before the delete still shows that write (not
    /// atomic; see the README's *Honest limits*), and `load()` throws `accountChanged`. A `load()`
    /// or `pull()` started after the reset waits for any push in flight first.
    public func resetForAccountChange() {
        generation = Saturating.add(generation, 1)
        state = .empty
        cloudOwnState = nil
        cloudOwnWrittenAt = nil
        ownKeyLoaded = false
        otherKeyBytes = nil
    }

    // MARK: Pure policy (internal for tests)

    private static let abandonedReport = PullReport(shardsMerged: 0, changed: false, events: [], abandoned: true)

    struct Retirement: Equatable {
        let victim: NodeID
        let dominator: NodeID
    }

    /// Which shards to delete. A shard is retired only if it is stale, is not the owner's, and a
    /// *fresh* shard dominates it. Fresh and stale are judged against the same `now`, so every
    /// dominator was written later than its victim: deletions planned from one view by any
    /// number of devices, whatever their clocks, cannot form a cycle, and the latest write
    /// holding a given piece of information is never deleted.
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
