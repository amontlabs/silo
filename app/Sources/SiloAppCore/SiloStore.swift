import Foundation
import Observation
import SiloClient

/// Where the store's connection to the engine stands. A connection is held only in the phases
/// that have one, so no phase can name a connection it does not have.
enum SessionPhase {
    /// No connection; the session tries again on its own. `lastError` is why the last one ended.
    case disconnected(lastError: SiloError?)
    /// Connected or connecting, reading the whole state for the first time.
    case syncing
    /// Following the engine on `connection`: what is shown is the engine's state.
    case live(EngineConnection)
    /// Reading the whole state again: on the connection shown when it is the same one, whose
    /// reads go on (`M5`), or on a new one being made, when it is nil.
    case resyncing(EngineConnection?, reason: ResyncReason)

    var connectionState: ConnectionState {
        switch self {
        case .disconnected(let error): .disconnected(lastError: error)
        case .syncing: .syncing
        case .live: .live
        case .resyncing(_, let reason): .resyncing(reason: reason)
        }
    }

    /// The connection whose answers the store keeps.
    var connection: EngineConnection? {
        switch self {
        case .live(let c): c
        case .resyncing(let c, _): c
        case .disconnected, .syncing: nil
        }
    }
}

/// One read the store makes of the engine: what it reads, and the entry that keeps its answer.
enum ReadKey: Hashable, Sendable {
    case engineStatus
    /// The engine's own record.
    case engineRecord
    case checkpoints(UInt64)
    case records(UInt64)
    case recordHead(UInt64)
    case recordVerify(UInt64)
    case hosts(UInt64)
    case sshInfo(UInt64)
    case receipts(ReceiptQueryKey)
    case receipt(ReceiptKey)
    case diff(DiffKey)

    /// The computer the read is of: its answer is kept only while the store keeps that
    /// computer's reads. Nil for a read of the engine as a whole.
    var computer: UInt64? {
        switch self {
        case .engineStatus, .engineRecord: nil
        case .checkpoints(let c), .records(let c), .recordHead(let c), .recordVerify(let c), .hosts(let c), .sshInfo(let c): c
        case .receipts(let query): query.computer
        case .receipt(.receipt): nil
        case .receipt(.between(let c, _, _)): c
        case .diff(let diff): diff.computer
        }
    }

    /// Whether History is built from the read's answer: a record's lines.
    var feedsHistory: Bool {
        switch self {
        case .engineRecord, .records: true
        case .engineStatus, .checkpoints, .recordHead, .recordVerify, .hosts, .sshInfo, .receipts, .receipt, .diff: false
        }
    }

    /// What the read is, as a trace names it: never what it asks for beyond its computer.
    var traceName: String {
        switch self {
        case .engineStatus: "engineStatus"
        case .engineRecord: "engineRecord"
        case .checkpoints: "checkpoints"
        case .records: "records"
        case .recordHead: "recordHead"
        case .recordVerify: "recordVerify"
        case .hosts: "hosts"
        case .sshInfo: "sshInfo"
        case .receipts: "receipts"
        case .receipt: "receipt"
        case .diff: "diff"
        }
    }
}

/// What the app shows, and the one place it changes.
///
/// It follows the protocol checked in the `## Protocol model` notes of `mac-app`. The state shown
/// is always one `libsilo_client` handed out with `snapshot()`, which follows the engine and
/// applies its events itself (`mac-app-language`: the app holds no logic):
/// - `projection` changes only when a connection's first state lands, when `follow` delivered
///   events together with the state they lead to, or when the state was read again. An action
///   never changes it (`AppShowsOnlyRealStates`); within a history its event number never goes
///   back (`NeverAheadOfEngine`).
/// - Every other read goes through one entry per `ReadKey`, a `LoadState` that holds at most
///   one read under way and one asked after it, each with a `ReadNumber` never given twice. An
///   answer is kept only when it came on the connection shown, its entry still exists, and its
///   number is the read under way (`OneLiveReadPerKey`, `NoOlderAnswerKept`,
///   `AuxCacheMatchesHistory`). Every read dropped (a new connection, a computer gone, a new
///   history, an entry evicted) tells whoever waits on it at once (`EveryAskSettles`). The
///   connection's one handle is pinned by the library to the history it opened on, the one
///   shown: no action or read of it is carried out or answered in another
///   (`NoCrossHistoryMutation`, `NoCrossHistoryReadCommit`). One that fails with
///   `historyChanged` replaces the connection at once.
/// - An action resolves when the engine says how it ended, when a later state shows it ended,
///   or once a new connection is live after its outcome became unknown (`NoStuckCompletedOp`,
///   `ActionsEventuallyResolve`).
///
/// Every call of the engine runs off the main actor, one at a time per connection, actions
/// before reads (`CallQueue`).
@MainActor
@Observable
public final class SiloStore {
    // -----------------------------------------------------------------------------------------
    // The protocol's state
    // -----------------------------------------------------------------------------------------

    private(set) var phase: SessionPhase = .disconnected(lastError: nil)
    public var connectionState: ConnectionState { phase.connectionState }
    /// Goes up on every connection, every state read again and every disconnection: views
    /// that read on their own read again when it changes.
    public private(set) var epoch: UInt64 = 0 {
        didSet { tracer?.record(category: .store, name: "store.epoch", fields: ["epoch": String(epoch)]) }
    }
    public private(set) var projection: SiloProjection?
    /// Actions asked for and not resolved, oldest first.
    public private(set) var pendingActions: [PendingAction] = []
    /// How each action sent ended, by the id `perform` returned.
    public private(set) var actionOutcomes = ActionOutcomes()
    /// How each operation of this history ended, as `follow` said.
    public private(set) var completedOpsInHistory = CompletedOps()
    /// The highest operation number seen in this history. Operations are numbered in the order
    /// the engine starts them, so one numbered at most this and not running has ended.
    public private(set) var highestObservedOpId: UInt64 = 0

    // -----------------------------------------------------------------------------------------
    // Reads of this history
    // -----------------------------------------------------------------------------------------

    public private(set) var engineStatus: LoadState<EngineStatus> = .idle
    public private(set) var checkpointsByComputer: [UInt64: LoadState<[CheckpointRow]>] = [:]
    public private(set) var recordsByComputer: [UInt64: LoadState<RecordLog>] = [:]
    /// Per computer, a number that changes whenever the lines held of its record change, so a
    /// view tells a new record from the one it worked from without reading every line. Each
    /// change takes the next number of `lastRecordVersion`, so a number is never given twice,
    /// even to a record dropped and read again. A computer with no entry holds no line.
    public private(set) var recordVersionByComputer: [UInt64: UInt64] = [:]
    /// The engine's own record, which holds every event: the secrets' too, and those of
    /// computers dropped before the app started.
    public private(set) var engineRecord: LoadState<RecordLog> = .idle
    public private(set) var recordVerifyByComputer: [UInt64: LoadState<RecordVerify>] = [:]
    public private(set) var recordHeadByComputer: [UInt64: LoadState<RecordHead>] = [:]
    public private(set) var hostsByComputer: [UInt64: LoadState<HostLists>] = [:]
    public private(set) var sshInfoByComputer: [UInt64: LoadState<SshInfo>] = [:]
    public private(set) var receiptsByQuery: [ReceiptQueryKey: LoadState<[ReceiptSummary]>] = [:]
    public static let detailCacheCapacity = 64
    public private(set) var receiptDetailCache = LRUCache<ReceiptKey, LoadState<ReceiptDetail>>(capacity: detailCacheCapacity)
    public private(set) var diffCache = LRUCache<DiffKey, LoadState<[DiffRow]>>(capacity: detailCacheCapacity)
    /// The name of every computer seen in this history, dropped ones too.
    public private(set) var observedComputerNames: [UInt64: String] = [:]
    /// The name each computer was set up with, as the events History is built from say: a
    /// computer dropped before the app started is named here, never in a state the app saw.
    public private(set) var historyComputerNames: [UInt64: String] = [:]
    /// Newest first.
    public private(set) var historyEntries: [HistoryEntry] = []

    // -----------------------------------------------------------------------------------------
    // What the person sees and chose
    // -----------------------------------------------------------------------------------------

    public private(set) var toasts = ToastQueue()
    /// Changed through `showOverview`, `openComputer` and `openReceipt`, which open only a
    /// computer the state shown holds.
    public internal(set) var activeView: ActiveView = .overview {
        didSet {
            guard activeView != oldValue else { return }
            tracer?.record(category: .store, name: "store.activeView", fields: ["view": Self.traceName(activeView)])
        }
    }
    public var overviewMode: OverviewMode = .timeline {
        didSet {
            guard overviewMode != oldValue else { return }
            tracer?.record(category: .store, name: "store.overviewMode", fields: ["mode": overviewMode.rawValue])
        }
    }
    /// History shows only this computer's entries when set.
    public var historyFilter: UInt64?
    /// History shows only entries of these kinds when any is picked. Kept here, not by a view,
    /// so the filters stay while the person opens a computer and comes back.
    public var historyCategories: Set<HistoryCategory> = []
    /// History shows only entries of these computers when any is picked. Ids belong to one
    /// history of the engine, so they are dropped when it has another.
    public var historyComputers: Set<UInt64> = []
    public private(set) var scopeByComputer: [UInt64: ComputerScope] = [:]
    public private(set) var lensByComputer: [UInt64: ComputerLens] = [:]
    /// The order of the computers' tabs, kept per history. Every computer is a peer and has one.
    public private(set) var peerTabOrder: [UInt64] = []

    // -----------------------------------------------------------------------------------------
    // Inside
    // -----------------------------------------------------------------------------------------

    @ObservationIgnored let session: EngineSessionController
    /// The events `follow` delivered in this history, for History until the record holds them.
    @ObservationIgnored private var liveEvents: [EventRecord] = []
    /// Events of this history went by that `liveEvents` does not hold: more came than it keeps,
    /// or a state read again skipped some.
    @ObservationIgnored private var liveEventsSkipped = false
    /// History's events miss something the shown state holds: a secret whose adding is in no
    /// event read, or a dropped computer whose record was never read and whose setup is in no
    /// event read.
    private var historyLacksEvents = false
    static let liveEventsCapacity = 2_000
    /// History's items read from each computer's record, decoded off the main actor.
    @ObservationIgnored private var recordItemsByComputer: [UInt64: [HistoryBuilder.Item]] = [:]
    /// History's items read from the engine's own record.
    @ObservationIgnored private var engineRecordItems: [HistoryBuilder.Item] = []
    /// The last number given in `recordVersionByComputer`. It only goes up.
    @ObservationIgnored private var lastRecordVersion: UInt64 = 0
    /// The last `ReadNumber` given. It only goes up, for the life of the store.
    @ObservationIgnored private var lastReadNumber: UInt64 = 0
    /// Who waits on each read asked: told whether its answer was kept once it is, or at once
    /// when the read is dropped.
    @ObservationIgnored private var readWaiters: [ReadNumber: [CheckedContinuation<Bool, Never>]] = [:]
    @ObservationIgnored private var nextActionId: UInt64 = 1
    /// History's builds: how many were asked for, the newest asked for that landed, the one
    /// running, and a number a new history raises, so a build of the history before lands nothing.
    @ObservationIgnored private var historyAsked: UInt64 = 0
    @ObservationIgnored private var historyLanded: UInt64 = 0
    @ObservationIgnored private var historyBuild: Task<Void, Never>?
    @ObservationIgnored private var historyGeneration: UInt64 = 0
    @ObservationIgnored private var tasks: [UInt64: Task<Void, Never>] = [:]
    @ObservationIgnored private var nextTaskId: UInt64 = 1
    /// Goes up with each `start` and `stop`, so a `stop` that finishes after a new `start` leaves
    /// the new run alone.
    @ObservationIgnored private var lifecycle: UInt64 = 0
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private let peerTabOrderKey: String
    /// Told of every projection the store shows, and of every connection state, in order: for
    /// the tests of the protocol.
    @ObservationIgnored var projectionObserver: ((SiloProjection) -> Void)?
    @ObservationIgnored var connectionObserver: ((ConnectionState) -> Void)?
    /// Records the store's changes in category `store` when tracing is on. Its fields never
    /// hold a secret's value: actions are named by their kind only.
    @ObservationIgnored private let tracer: AppTracer?

    public init(
        clientFactory: @escaping EngineSessionController.ClientFactory,
        followTimeoutMs: Int32 = 1000,
        reconnectBackoff: ReconnectPolicy = .standard,
        defaults: UserDefaults? = nil,
        peerTabOrderKey: String = "silo.peerTabOrder",
        tracer: AppTracer? = nil
    ) {
        session = EngineSessionController(
            clientFactory: clientFactory, followTimeoutMs: followTimeoutMs, reconnectBackoff: reconnectBackoff)
        self.defaults = defaults
        self.peerTabOrderKey = peerTabOrderKey
        self.tracer = tracer
        if let tracer, tracer.isEnabled {
            // Held weakly: a store that is gone is left out of every snapshot.
            tracer.registerStateDumper(name: "store") { [weak self] in self?.traceState() }
        }
    }

    deinit {
        session.shutDown()
    }

    /// Connects to the engine and follows it until `stop()`.
    public func start() {
        lifecycle += 1
        session.start(delegate: self)
    }

    /// Closes the connection and waits for every call the store started to return.
    public func stop() async {
        lifecycle += 1
        let mine = lifecycle
        // Everything that stops the run happens here, on the main actor, before any wait: a
        // `start` that comes while this waits starts a new run that nothing below touches.
        let retiring = session.shutDown()
        markDisconnected(nil)
        for loop in retiring { await loop.value }
        guard lifecycle == mine else { return }
        while let (id, task) = tasks.first {
            await task.value
            tasks[id] = nil
            guard lifecycle == mine else { return }
        }
        while let build = historyBuild {
            await build.value
            guard lifecycle == mine else { return }
        }
    }

    /// Connects again now instead of waiting out the rest of a backoff.
    public func reconnectNow() {
        session.reconnectNow()
    }

    private var isLive: Bool {
        if case .live = phase { return true }
        return false
    }

    private func show(_ p: SiloProjection) {
        projection = p
        projectionObserver?(p)
        tracer?.record(category: .store, name: "store.projection", fields: [
            "history": String(p.history.prefix(8)), "seq": String(p.seq), "computers": String(p.computers.count),
            "secrets": String(p.secrets.count), "pending": String(self.pendingActions.count),
        ])
    }

    private func setPhase(_ p: SessionPhase) {
        phase = p
        let s = p.connectionState
        connectionObserver?(s)
        tracer?.record(category: .store, name: "store.connection", fields: Self.traceFields(s))
    }

    // -----------------------------------------------------------------------------------------
    // Tracing
    // -----------------------------------------------------------------------------------------

    /// What a snapshot of the tracer shows of the store: counts and names, never a value.
    private func traceState() -> [String: String] {
        var state = Self.traceFields(connectionState)
        state["epoch"] = String(epoch)
        state["history"] = projection.map { String($0.history.prefix(8)) } ?? "none"
        state["seq"] = projection.map { String($0.seq) } ?? "none"
        state["computers"] = String(projection?.computers.count ?? 0)
        state["secrets"] = String(projection?.secrets.count ?? 0)
        state["pending"] = String(pendingActions.count)
        state["activeView"] = Self.traceName(activeView)
        state["overviewMode"] = overviewMode.rawValue
        return state
    }

    private static func traceFields(_ s: ConnectionState) -> [String: String] {
        switch s {
        case .disconnected(let error):
            var fields = ["state": "disconnected"]
            if let error { fields["error"] = traceCode(error) }
            return fields
        case .syncing: return ["state": "syncing"]
        case .live: return ["state": "live"]
        case .resyncing(let reason): return ["state": "resyncing", "reason": "\(reason)"]
        }
    }

    /// The name of an error's code, without the text it came with.
    private static func traceCode(_ error: SiloError) -> String {
        switch error {
        case .failed(let code, _): "\(code)"
        case .decodingFailed: "decodingFailed"
        case .unsupportedVersion: "unsupportedVersion"
        }
    }

    private static func traceName(_ view: ActiveView) -> String {
        switch view {
        case .overview: "overview"
        case .computer(let id): "computer:\(id)"
        }
    }

    /// `more` is built only when the store's events are traced.
    private func traceAction(
        _ name: String, _ id: UInt64?, _ summary: ActionSummary, _ more: @autoclosure () -> [String: String] = [:]
    ) {
        tracer?.record(category: .store, name: name, fields: {
            var fields = more()
            fields["kind"] = summary.kind.rawValue
            if let id { fields["action"] = String(id) }
            if let c = summary.computer { fields["computer"] = String(c) }
            return fields
        }())
    }

    // -----------------------------------------------------------------------------------------
    // Tasks
    // -----------------------------------------------------------------------------------------

    /// Runs `op` in a task the store waits for in `stop()`, and returns its result.
    private func tracked<T: Sendable>(_ op: @escaping @MainActor () async -> T) async -> T {
        let task = Task { @MainActor in await op() }
        let id = register(task)
        let value = await task.value
        tasks[id] = nil
        return value
    }

    /// Starts `op` in a task the store waits for in `stop()`.
    private func spawn(_ op: @escaping @MainActor () async -> Void) {
        let task = Task { @MainActor in await op() }
        let id = register(task)
        Task { @MainActor [weak self] in
            await task.value
            self?.tasks[id] = nil
        }
    }

    private func register<T: Sendable>(_ task: Task<T, Never>) -> UInt64 {
        let id = nextTaskId
        nextTaskId += 1
        tasks[id] = Task { _ = await task.value }
        return id
    }

    // -----------------------------------------------------------------------------------------
    // States from the engine
    // -----------------------------------------------------------------------------------------

    private func markDisconnected(_ error: SiloError?) {
        epoch += 1
        setPhase(.disconnected(lastError: error))
        abandonAll()
    }

    /// A state that replaces the one shown, on connection `c`: a connection's first, or one
    /// read again.
    private func commitWhole(_ snapshot: SiloProjection, whole: Bool, ticket: UInt64, on c: EngineConnection) {
        if projection?.history != snapshot.history {
            wipeHistory(for: snapshot.history)
        } else if let p = projection, snapshot.seq > p.seq {
            // The events between the two states were not delivered one by one.
            liveEventsSkipped = true
        }
        highestObservedOpId = max(highestObservedOpId, snapshot.operations.map(\.id).max() ?? 0)
        show(snapshot)
        setPhase(.live(c))
        resolvePending(whole: whole, ticket: ticket)
        projectionChanged()
        for computer in snapshot.computers {
            refresh(.checkpoints(computer.id))
            refresh(.records(computer.id))
            // The events that changed its hosts may be among those not delivered one by one:
            // a list a view asked for is read again with the state.
            if hostsByComputer[computer.id] != nil { refresh(.hosts(computer.id)) }
        }
        refresh(.engineRecord)
    }

    /// Takes how operations ended from `events` of the history shown.
    private func noteOperations(_ events: [EventRecord]) {
        for record in events {
            switch record.event {
            case .operationStarted(let e):
                highestObservedOpId = max(highestObservedOpId, e.op)
            case .operationFinished(let op, let outcome, _):
                highestObservedOpId = max(highestObservedOpId, op)
                completedOpsInHistory.record(op, outcome)
            case .sessionRegistered, .sessionEvicted, .callRefused, .computerAdded, .computerState, .computerDropped,
                 .computerCheckpoint, .networkMode, .hostAllowed, .hostRevoked, .secretAdded, .secretHost,
                 .secretAttached, .secretDetached, .secretDeleted, .linkRequested, .linkResolved, .portOpening,
                 .portState, .portClosed:
                break
            }
        }
    }

    /// Resolves what the state shown now settles.
    private func resolvePending(whole: Bool, ticket: UInt64) {
        guard let p = projection else { return }
        let running = Set(p.operations.map(\.id))
        for action in pendingActions {
            switch action.phase {
            case .sending:
                break
            case .waitingOp(let op, let acceptTicket):
                if let outcome = completedOpsInHistory[op] {
                    resolveFinished(action.id, outcome: outcome)
                } else if !running.contains(op), highestObservedOpId >= op || (whole && ticket > acceptTicket) {
                    // It ended, in events the store was not handed one by one: how is not known.
                    resolve(action.id, .unknown)
                }
            case .unknownOutcome(let lost):
                if case .live(let c) = phase, c.id > lost { resolve(action.id, .unknown) }
            }
        }
    }

    /// What depends on the projection: names, tabs, navigation, caches, History.
    private func projectionChanged() {
        guard let p = projection else { return }
        for c in p.computers { observedComputerNames[c.id] = c.name }
        syncPeerTabs()
        let present = Set(p.computers.map(\.id))
        if case .computer(let id) = activeView, !present.contains(id) { activeView = .overview }
        pruneComputers(keeping: present)
        rebuildHistory()
    }

    /// Drops what was read of computers that are gone, and every read of them under way. Their
    /// History stays, and so do the records of gone computers a present one was forked from, at
    /// any depth: a receipt that starts on one of them is cut from its record.
    private func pruneComputers(keeping present: Set<UInt64>) {
        func keep<V>(_ d: inout [UInt64: V], _ kept: Set<UInt64> = present) {
            if d.keys.contains(where: { !kept.contains($0) }) { d = d.filter { kept.contains($0.key) } }
        }
        let recordsKept = present.union(ancestorsOfPresent(present))
        drop(&checkpointsByComputer) { !present.contains($0) }
        drop(&recordsByComputer) { !recordsKept.contains($0) }
        keep(&recordVersionByComputer, recordsKept)
        drop(&recordVerifyByComputer) { !present.contains($0) }
        drop(&recordHeadByComputer) { !present.contains($0) }
        drop(&hostsByComputer) { !present.contains($0) }
        drop(&sshInfoByComputer) { !present.contains($0) }
        keep(&scopeByComputer)
        keep(&lensByComputer)
        drop(&receiptsByQuery) { !present.contains($0.computer) }
        if diffCache.keys.contains(where: { !present.contains($0.computer) }) {
            retire(diffCache.removeAll { !present.contains($0.computer) })
        }
        func gone(_ key: ReceiptKey) -> Bool {
            if case .between(let c, _, _) = key { return !present.contains(c) }
            return false
        }
        if receiptDetailCache.keys.contains(where: gone) {
            retire(receiptDetailCache.removeAll(where: gone))
        }
    }

    /// Removes the entries of `d` whose key `gone` names, and drops every read of them.
    private func drop<K: Hashable, V>(_ d: inout [K: LoadState<V>], where gone: (K) -> Bool) {
        guard d.keys.contains(where: gone) else { return }
        var kept: [K: LoadState<V>] = [:]
        var dropped: [ReadNumber] = []
        for (key, var state) in d {
            if gone(key) { dropped += state.abandon() } else { kept[key] = state }
        }
        d = kept
        resume(dropped, kept: false)
    }

    /// Drops every read of entries removed from a cache.
    private func retire<V>(_ removed: [LoadState<V>]) {
        var dropped: [ReadNumber] = []
        for var state in removed { dropped += state.abandon() }
        resume(dropped, kept: false)
    }

    /// The computers present ones were forked from, at any depth, as the state shown names
    /// them and, for one that is gone, as its record held names its own source.
    private func ancestorsOfPresent(_ present: Set<UInt64>) -> Set<UInt64> {
        var found = Set<UInt64>()
        for start in present {
            var current = projection?.computer(start)?.parentComputer
            while let c = current, !present.contains(c), found.insert(c).inserted {
                guard case .fork(let parent, _) = ReceiptCut.origin(of: c, store: self) else { break }
                current = parent
            }
        }
        return found
    }

    /// A new history: nothing read in the old one holds in it, and no read of it goes on.
    private func wipeHistory(for history: String) {
        abandonAll()
        // An action of the old history that had not resolved never will: its outcome is not
        // known. Outcomes of the old history go.
        let unresolved = actionOutcomes.pending
        actionOutcomes = ActionOutcomes()
        for id in unresolved { actionOutcomes.record(id, .unknown) }
        checkpointsByComputer = [:]
        recordsByComputer = [:]
        recordVersionByComputer = [:]
        engineRecord = .idle
        recordVerifyByComputer = [:]
        recordHeadByComputer = [:]
        hostsByComputer = [:]
        sshInfoByComputer = [:]
        receiptsByQuery = [:]
        receiptDetailCache.removeAll()
        diffCache.removeAll()
        completedOpsInHistory = CompletedOps()
        highestObservedOpId = 0
        observedComputerNames = [:]
        historyComputerNames = [:]
        historyEntries = []
        historyGeneration += 1
        pendingActions = []
        liveEvents = []
        liveEventsSkipped = false
        historyLacksEvents = false
        recordItemsByComputer = [:]
        engineRecordItems = []
        engineStatus = .idle
        scopeByComputer = [:]
        lensByComputer = [:]
        historyFilter = nil
        historyComputers = []
        activeView = .overview
        peerTabOrder = savedPeerTabOrder(history)
    }

    /// Drops every read under way or asked, of every entry: none of their answers will be
    /// kept, and every one waiting on them is told at once. Values read stay.
    private func abandonAll() {
        func idle<K: Hashable, V>(_ d: inout [K: LoadState<V>]) {
            guard d.values.contains(where: \.isLoading) else { return }
            for key in Array(d.keys) { _ = d[key]?.abandon() }
        }
        if engineStatus.isLoading { _ = engineStatus.abandon() }
        if engineRecord.isLoading { _ = engineRecord.abandon() }
        idle(&checkpointsByComputer)
        idle(&recordsByComputer)
        idle(&recordVerifyByComputer)
        idle(&recordHeadByComputer)
        idle(&hostsByComputer)
        idle(&sshInfoByComputer)
        idle(&receiptsByQuery)
        if receiptDetailCache.keys.contains(where: { receiptDetailCache.peek($0)?.isLoading == true }) {
            receiptDetailCache.modifyAll { _ = $0.abandon() }
        }
        if diffCache.keys.contains(where: { diffCache.peek($0)?.isLoading == true }) {
            diffCache.modifyAll { _ = $0.abandon() }
        }
        // No read is under way any more: whoever still waits waits on a read dropped.
        let waiting = readWaiters
        readWaiters = [:]
        for continuation in waiting.values.joined() { continuation.resume(returning: false) }
    }

    // -----------------------------------------------------------------------------------------
    // Actions
    // -----------------------------------------------------------------------------------------

    /// How the action `id` that `perform` returned ended, as far as the store knows: nil for an
    /// id it never returned, or one too old to be kept.
    public func actionOutcome(for id: UInt64) -> ActionOutcome? {
        actionOutcomes[id]
    }

    /// Sends `action` to the engine and returns once the engine answered the call, with the
    /// pending action's id (nil when it was not sent). The shown state does not change here:
    /// the action is pending until the engine's state shows its end.
    ///
    /// `history` is the history the view that asked for it was drawn in. The connection is the
    /// one of the history shown when the action is sent, so an action that names something by
    /// its number (`UserAction.namesByNumber`) is sent only while the store shows that history:
    /// in another, the same number names another thing. Every view passes it.
    @discardableResult
    public func perform(_ action: UserAction, history shownIn: String? = nil) async -> UInt64? {
        // A secret's value is wiped whatever happens: sent, refused, or never sent because no
        // thread could be made or the connection was closed.
        defer { action.discard() }
        if action.namesByNumber, let shownIn, shownIn != projection?.history {
            traceAction("store.action.unsent", nil, action.summary, ["reason": "otherHistory"])
            toasts.push(.warning, UserText.otherHistory)
            return nil
        }
        guard case .live(let c) = phase, let p = projection else {
            traceAction("store.action.unsent", nil, action.summary, ["reason": "notConnected"])
            toasts.push(.warning, UserText.notConnectedForAction)
            return nil
        }
        let id = nextActionId
        nextActionId += 1
        pendingActions.append(PendingAction(id: id, summary: action.summary, phase: .sending))
        actionOutcomes.record(id, .pending)
        traceAction("store.action.start", id, action.summary)
        let history = p.history
        let client = c.client
        let controller = session
        let calls = c.calls
        let answer = await tracked {
            await calls.submit(.action) { () throws(SiloError) -> CallAnswer in
                // Actions run one at a time on the connection's handle, before any read waiting.
                // Once the engine has another history than the one the handle opened on, the
                // library carries out no call of it there: each fails with `historyChanged`, or
                // `outcomeUnknown` when it was already sent.
                let result = Result { () throws(SiloError) -> SiloAcceptedResult in try action.call(on: client) }
                return CallAnswer(result: result, ticket: controller.currentTicket)
            }
        }
        switch answer {
        case .success(let a): callReturned(id, a.result, ticket: a.ticket, history: history, connection: c.id)
        case .failure(let e): callReturned(id, .failure(e), ticket: 0, history: history, connection: c.id)
        }
        return id
    }

    /// Sends a revert from History, only if the engine still has the history it was offered in.
    @discardableResult
    public func performRevert(_ revert: HistoryRevertAction) async -> UInt64? {
        guard projection?.history == revert.history else {
            toasts.push(.warning, UserText.otherHistory)
            return nil
        }
        return await perform(revert.action, history: revert.history)
    }

    private struct CallAnswer: Sendable {
        let result: Result<SiloAcceptedResult, SiloError>
        /// The session's ticket right after the call returned.
        let ticket: UInt64
    }

    private func callReturned(
        _ id: UInt64, _ result: Result<SiloAcceptedResult, SiloError>, ticket: UInt64, history: String,
        connection: UInt64
    ) {
        guard let index = pendingActions.firstIndex(where: { $0.id == id }) else { return }
        if tracer?.isEnabled == true {
            let answer: [String: String] = switch result {
            case .success(let a): ["answer": "accepted", "op": a.op.map { String($0) } ?? "none"]
            case .failure(let e): ["answer": "failed", "error": Self.traceCode(e)]
            }
            traceAction("store.action.answer", id, pendingActions[index].summary, answer)
        }
        // The history changed while the call was on its way: nothing of the old one is shown.
        guard projection?.history == history else {
            resolve(id, .unknown)
            return
        }
        switch result {
        case .success(let accepted):
            if let details = accepted.secretDetails, let placeholder = details.placeholder {
                toasts.push(
                    .success, UserText.placeholderReady(name: details.secretName),
                    detail: ToastItem.CopyableDetail(title: "Placeholder", text: placeholder))
            }
            guard let op = accepted.op, !accepted.isUnchanged else {
                resolve(id, .succeeded)
                return
            }
            let running = projection?.operations.contains { $0.id == op } ?? false
            if let outcome = completedOpsInHistory[op] {
                // `follow` delivered the end before the call returned.
                resolveFinished(id, outcome: outcome)
            } else if !running && highestObservedOpId >= op {
                // It ended, in events the store was not handed one by one: how is not known.
                resolve(id, .unknown)
            } else {
                // Running, or not yet in the state shown: the state may be one step behind the
                // engine's answer.
                pendingActions[index].phase = .waitingOp(op, acceptTicket: ticket)
            }
        case .failure(let error) where error.code == .historyChanged:
            // The library refused the call before sending it: the engine has a new history, and
            // nothing was changed. The connection is of the old one: it is replaced at once.
            resolve(id, .failed(error))
            toasts.push(.warning, UserText.otherHistory)
            replaceConnection(connection, reason: .historyMismatch)
        case .failure(let error) where Self.outcomeIsUnknown(error):
            // Only the state of a connection opened after this answer can say what happened: one
            // already open, even a replacement, may have read its state before the call landed.
            let lostAfter = max(connection, session.highestConnectionId)
            pendingActions[index].phase = .unknownOutcome(connection: lostAfter)
            actionOutcomes.record(id, .unknown)
            toasts.push(.warning, UserText.outcomeUnknown(error))
            if let active = session.activeConnectionId, active <= lostAfter {
                replaceConnection(active, reason: .outcomeUnknown)
            }
            resolvePending(whole: false, ticket: 0)
        case .failure(let error) where error.code == .handleClosed:
            // The call waited behind the close of its connection, which the app closed to connect
            // again: the library never sent it, and nothing was changed. The connection that
            // replaced the closed one stays.
            resolve(id, .failed(error))
            toasts.push(.warning, UserText.connectionReplacedForAction)
        case .failure(let error):
            // Refused: the engine changed nothing.
            resolve(id, .failed(error))
            toasts.push(.error, error.userMessage)
        }
    }

    /// Has the session replace connection `id` at once, if it is still the open one. When it is
    /// the one shown, nothing more is taken from it, and every read on it is dropped.
    private func replaceConnection(_ id: UInt64, reason: ResyncReason) {
        guard session.restartConnection(ifCurrent: id, reason: reason), id == phase.connection?.id else { return }
        epoch += 1
        setPhase(.resyncing(nil, reason: reason))
        abandonAll()
    }

    private func resolveFinished(_ id: UInt64, outcome: OperationOutcome) {
        switch outcome {
        case .done:
            resolve(id, .succeeded)
        case .failed(let code):
            resolve(id, .failed(.failed(code, message: code.engineName ?? "")))
            toasts.push(.error, UserText.operationFailed(code))
        }
    }

    /// The action `id` resolved: it is no longer pending, and ended as `outcome` says. One whose
    /// outcome became unknown stays unknown.
    private func resolve(_ id: UInt64, _ outcome: ActionOutcome) {
        if tracer?.isEnabled == true, let action = pendingActions.first(where: { $0.id == id }) {
            traceAction("store.action.resolved", id, action.summary)
        }
        pendingActions.removeAll { $0.id == id }
        if actionOutcomes[id] != .unknown { actionOutcomes.record(id, outcome) }
    }

    /// Whether the call may have been carried out though its answer did not say so: the
    /// engine's own refusals and the library's refusals made before anything was sent say it
    /// was not. Every code is named here, so a new one is classed when it is added; a code
    /// this build does not know may be anything, so it counts as unknown.
    nonisolated static func outcomeIsUnknown(_ error: SiloError) -> Bool {
        switch error {
        // The answer came and could not be read: what it said is not known.
        case .decodingFailed, .unsupportedVersion: return true
        case .failed(let code, _):
            switch code {
            // Said by the library once the request may have left whole (`client.zig`,
            // `noteUnresolved`): sent and not answered, the connection lost after sending,
            // or the reply not read.
            case .outcomeUnknown, .engineUnreachable, .sessionEvicted, .invalidHandle, .protocolViolation,
                 .outOfMemory, .versionUnsupported, .unauthenticated, .socketPathTooLong:
                return true
            // The engine's answer to the call: it refused it, and changed nothing. A driver's
            // failure or a write that failed is a refusal too when it is the call's answer; an
            // operation that ends with one says so in `operationFinished`.
            case .invalidInput, .numberTooLow, .contentDiffers, .sourceFull, .tableFull, .recordBehind, .notAllowed,
                 .diskTooSmall, .unknownComputer, .invalidState, .operationUnderWay, .computerRunning, .invalidHost,
                 .duplicateSecretName, .emptyHosts, .unknownSecret, .unknownCheckpoint, .unknownLink, .portBusy,
                 .expired, .unknownPort, .notSupportedInMvp, .unknownReceipt, .writeFailed, .stateDamaged, .logDamaged,
                 .driverFailed:
                return false
            // The library refused the call before sending anything.
            case .handleClosed, .invalidArgument, .notInitialized, .alreadyInitialized, .leftOpen, .invalidBuffer,
                 .historyChanged:
                return false
            case .unknown:
                return true
            }
        }
    }

    /// Whether a read failed because its connection is gone or of another history, not because
    /// of what it asked: its answer says nothing, and the connection is replaced. Every other
    /// failure is the read's own answer (`M2`), shown as its error.
    nonisolated static func readLostItsConnection(_ error: SiloError) -> Bool {
        switch error {
        case .decodingFailed, .unsupportedVersion: return false
        case .failed(let code, _):
            switch code {
            case .historyChanged, .handleClosed, .engineUnreachable, .sessionEvicted, .invalidHandle, .outcomeUnknown:
                return true
            // A read meets these only when its connection dropped and the library could not open
            // it again (`ReadClient.reconnect` in `engine/src/client/client.zig`): the handle no
            // longer reaches the engine. The new connection is opened by the session, which waits
            // out its backoff after an open that fails the same way, so this never spins.
            case .versionUnsupported, .unauthenticated, .socketPathTooLong:
                return true
            // `protocolViolation` and `outOfMemory` end the connection too, but the library opens
            // it again on the next call of the same handle: they are the read's own answer.
            case .invalidInput, .numberTooLow, .contentDiffers, .sourceFull, .tableFull, .recordBehind, .notAllowed,
                 .diskTooSmall, .unknownComputer, .invalidState, .operationUnderWay, .computerRunning, .invalidHost,
                 .duplicateSecretName, .emptyHosts, .unknownSecret, .unknownCheckpoint, .unknownLink, .portBusy,
                 .expired, .unknownPort, .notSupportedInMvp, .unknownReceipt, .writeFailed, .stateDamaged, .logDamaged,
                 .driverFailed, .invalidArgument, .outOfMemory, .notInitialized, .alreadyInitialized, .leftOpen,
                 .protocolViolation, .invalidBuffer, .unknown:
                return false
            }
        }
    }

    /// Why a connection a read found gone is replaced.
    private static func replacementReason(_ error: SiloError) -> ResyncReason {
        switch error.code {
        case .historyChanged: .historyMismatch
        case .sessionEvicted: .sessionEvicted
        default: .reconnected
        }
    }

    public func dismissToast(_ id: UInt64) {
        toasts.dismiss(id)
    }

    // -----------------------------------------------------------------------------------------
    // Reads
    // -----------------------------------------------------------------------------------------

    @discardableResult
    public func loadEngineStatus() async -> Bool { await read(.engineStatus) }

    @discardableResult
    public func loadCheckpoints(computer c: UInt64) async -> Bool { await read(.checkpoints(c)) }

    /// Reads a computer's record: the lines after the last one held, or all of it when `full`
    /// or when none is held. Lines are merged and decoded off the main actor. A whole read asked
    /// while another read of the record is under way is not undone by it: the read after it is
    /// whole (`FullReadNeverUndone`).
    @discardableResult
    public func loadRecords(computer c: UInt64, full: Bool = false) async -> Bool { await read(.records(c), full: full) }

    /// Reads the engine's own record as `loadRecords` reads a computer's.
    @discardableResult
    public func loadEngineRecord(full: Bool = false) async -> Bool { await read(.engineRecord, full: full) }

    @discardableResult
    public func loadRecordHead(computer c: UInt64) async -> Bool { await read(.recordHead(c)) }

    @discardableResult
    public func verifyRecord(computer c: UInt64) async -> Bool { await read(.recordVerify(c)) }

    @discardableResult
    public func loadHosts(computer c: UInt64) async -> Bool { await read(.hosts(c)) }

    @discardableResult
    public func loadSshInfo(computer c: UInt64) async -> Bool { await read(.sshInfo(c)) }

    @discardableResult
    public func loadReceipts(_ key: ReceiptQueryKey) async -> Bool { await read(.receipts(key)) }

    @discardableResult
    public func loadReceipt(_ key: ReceiptKey) async -> Bool { await read(.receipt(key)) }

    @discardableResult
    public func loadDiff(_ key: DiffKey) async -> Bool { await read(.diff(key)) }

    /// Asks for `key` and waits until the read that answers the ask ends. True when its answer
    /// was kept (a value, an error or "unsupported"); false when the read was refused or
    /// dropped. Every ask returns: a dropped read tells its waiters at once.
    private func read(_ key: ReadKey, full: Bool = false) async -> Bool {
        let kept = await withCheckedContinuation { continuation in
            // Asked and registered in one step on the main actor: no answer can come between.
            guard let number = ask(key, full: full) else {
                continuation.resume(returning: false)
                return
            }
            readWaiters[number, default: []].append(continuation)
        }
        // A record read kept is in History once its build lands.
        if kept, key.feedsHistory { await historySettled() }
        return kept
    }

    /// Asks for `key` without waiting for it: for the reads the store makes on its own.
    private func refresh(_ key: ReadKey, full: Bool = false) {
        _ = ask(key, full: full)
    }

    /// Asks for `key` on the connection shown: starts a read now, or, while one is under way,
    /// joins the one asked after it. Returns the number of the read that answers the ask; nil
    /// when the store reads nothing now: no connection is live, or the computer read is not
    /// kept. A refused ask leaves no entry behind.
    private func ask(_ key: ReadKey, full: Bool) -> ReadNumber? {
        guard case .live(let c) = phase, keeps(key) else { return nil }
        let asked: ReadAsk
        switch key {
        case .engineStatus: asked = ask(slot(\.engineStatus), full)
        case .engineRecord: asked = ask(recordSlot(nil), full)
        case .checkpoints(let id): asked = ask(slot(\.checkpointsByComputer, id), full)
        case .records(let id): asked = ask(recordSlot(id), full)
        case .recordHead(let id): asked = ask(slot(\.recordHeadByComputer, id), full)
        case .recordVerify(let id): asked = ask(slot(\.recordVerifyByComputer, id), full)
        case .hosts(let id): asked = ask(slot(\.hostsByComputer, id), full)
        case .sshInfo(let id): asked = ask(slot(\.sshInfoByComputer, id), full)
        case .receipts(let query): asked = ask(slot(\.receiptsByQuery, query), full)
        case .receipt(let receipt): asked = ask(receiptSlot(receipt), full)
        case .diff(let diff): asked = ask(diffSlot(diff), full)
        }
        if case .start(let n, let full) = asked { dispatch(key, n, full: full, on: c) }
        return asked.number
    }

    private func ask<V>(_ slot: Slot<V>, _ full: Bool) -> ReadAsk {
        var state = slot.get() ?? .idle
        let asked = state.ask(full: full, number: nextReadNumber)
        slot.put(state)
        return asked
    }

    private func nextReadNumber() -> ReadNumber {
        lastReadNumber += 1
        return ReadNumber(value: lastReadNumber)
    }

    /// Whether the store keeps what is read for `key`: a computer's reads only while it is
    /// present, its record also while a present computer was forked from it, as
    /// `pruneComputers` keeps them. A read of the engine as a whole is kept while a state is
    /// shown.
    private func keeps(_ key: ReadKey) -> Bool {
        guard let p = projection else { return false }
        guard let c = key.computer else { return true }
        if p.computer(c) != nil { return true }
        guard case .records = key else { return false }
        return ancestorsOfPresent(Set(p.computers.map(\.id))).contains(c)
    }

    /// Starts read `n` of `key` on connection `c`, in the connection's queue.
    private func dispatch(_ key: ReadKey, _ n: ReadNumber, full: Bool, on c: EngineConnection) {
        switch key {
        case .engineStatus:
            carry(key, n, c, slot(\.engineStatus)) { client throws(SiloError) in try client.engineStatus() }
        case .engineRecord:
            carryRecord(nil, n, full: full, on: c)
        case .checkpoints(let id):
            carry(key, n, c, slot(\.checkpointsByComputer, id)) { client throws(SiloError) in try client.checkpointsList(computer: id) }
        case .records(let id):
            carryRecord(id, n, full: full, on: c)
        case .recordHead(let id):
            carry(key, n, c, slot(\.recordHeadByComputer, id)) { client throws(SiloError) in try client.recordHead(computer: id) }
        case .recordVerify(let id):
            carry(key, n, c, slot(\.recordVerifyByComputer, id)) { client throws(SiloError) in try client.recordVerify(computer: id) }
        case .hosts(let id):
            carry(key, n, c, slot(\.hostsByComputer, id)) { client throws(SiloError) in try client.networkListHosts(computer: id) }
        case .sshInfo(let id):
            carry(key, n, c, slot(\.sshInfoByComputer, id)) { client throws(SiloError) in try client.computersSshInfo(computer: id) }
        case .receipts(let q):
            carry(key, n, c, slot(\.receiptsByQuery, q)) { client throws(SiloError) in
                try client.receiptsList(computer: q.computer, sinceNs: q.sinceNs, untilNs: q.untilNs)
            }
        case .receipt(let receipt):
            carry(key, n, c, receiptSlot(receipt)) { client throws(SiloError) in
                switch receipt {
                case .receipt(let id): try client.receiptsGet(receipt: id)
                case .between(let computer, let from, let to): try client.receiptsGetBetween(computer: computer, from: from, to: to)
                }
            }
        case .diff(let d):
            carry(key, n, c, diffSlot(d)) { client throws(SiloError) in
                try client.checkpointsDiff(computer: d.computer, from: d.from, to: d.to)
            }
        }
    }

    /// Carries out read `n` of `key` and settles its answer.
    private func carry<V: Sendable & Equatable>(
        _ key: ReadKey, _ n: ReadNumber, _ c: EngineConnection, _ slot: Slot<V>,
        _ body: @escaping @Sendable (any SiloClientProtocol) throws(SiloError) -> V
    ) {
        let client = c.client
        let calls = c.calls
        spawn {
            let result = await calls.submit(.read) { () throws(SiloError) -> V in try body(client) }
            self.settle(key, n, c, slot, result)
        }
    }

    /// Reads a record, the engine's own when `computer` is nil, past the lines held now: those
    /// the read before kept, since only one read of an entry is under way at a time. It goes on
    /// after the last line held by its seq, never by its time, which a wall clock that stepped
    /// back would put after lines still to read. A whole read starts from nothing.
    private func carryRecord(_ computer: UInt64?, _ n: ReadNumber, full: Bool, on c: EngineConnection) {
        let key: ReadKey = computer.map { .records($0) } ?? .engineRecord
        let slot = recordSlot(computer)
        let before = slot.get()?.value
        let base = full ? nil : before
        let query = RecordQuery(computer: computer, afterSeq: base?.lastSeq)
        let client = c.client
        let calls = c.calls
        spawn {
            let answer = await calls.submit(.read) { () throws(SiloError) -> RecordRead in
                let lines = try client.recordQuery(query)
                var log = base ?? RecordLog()
                let merged = log.merge(lines)
                // Compared byte for byte off the main actor with the lines held when the read
                // started, which are still those held when it is kept. A read from those lines
                // compares only the lines it brought; a whole read compares every line, each
                // with `memcmp`.
                let changed = base != nil ? merged : !log.sameBytes(as: before)
                return RecordRead(log: log, items: HistoryBuilder.recordItems(log.lines), changed: changed)
            }
            let settled = self.settle(key, n, c, slot, answer.map(\.log)) { state in
                switch answer {
                case .success(let read):
                    if let computer {
                        if read.changed { self.recordLinesChanged(computer) }
                        self.recordItemsByComputer[computer] = read.items
                    } else {
                        self.engineRecordItems = read.items
                    }
                case .failure:
                    // An answer that the engine does not support this drops the lines held.
                    if let computer, before != nil, state.value == nil { self.recordLinesChanged(computer) }
                }
            }
            if settled { self.rebuildHistory() }
        }
    }

    private struct RecordRead: Sendable {
        let log: RecordLog
        let items: [HistoryBuilder.Item]
        /// Whether `log` holds other lines than were held when the read started.
        let changed: Bool
    }

    /// Takes the answer of read `n` of `key`, which came on connection `c`. It is kept only when
    /// `c` is the connection shown, the entry is still there, and `n` is its read under way;
    /// anything else is dropped as it is, and never replaces a connection. A failure that says
    /// the connection is gone keeps nothing, drops every read of the entry and replaces the
    /// connection. `kept` runs once the answer is kept, before anyone waiting on it is told.
    /// Returns whether it was kept.
    @discardableResult
    private func settle<V>(
        _ key: ReadKey, _ n: ReadNumber, _ c: EngineConnection, _ slot: Slot<V>, _ result: Result<V, SiloError>,
        kept: (LoadState<V>) -> Void = { _ in }
    ) -> Bool {
        // The entry is never made again here: what a drop or a new history removed stays gone.
        guard phase.connection?.id == c.id, var state = slot.get(), state.reading?.current == n else {
            traceReadAnswer(key, n, c, taken: "dropped")
            return false
        }
        if case .failure(let e) = result, Self.readLostItsConnection(e) {
            traceReadAnswer(key, n, c, taken: "lostConnection")
            let dropped = state.abandon()
            slot.put(state)
            resume(dropped, kept: false)
            replaceConnection(c.id, reason: Self.replacementReason(e))
            return false
        }
        guard let settled = state.settle(n, result) else {
            traceReadAnswer(key, n, c, taken: "dropped")
            return false
        }
        traceReadAnswer(key, n, c, taken: "kept")
        slot.put(state)
        kept(state)
        resume([n], kept: true)
        if case .startNext(let m, let full) = settled { dispatch(key, m, full: full, on: c) }
        return true
    }

    /// How the answer of read `n` of `key`, which came on connection `c`, was taken: kept,
    /// dropped as it is, or taken as the sign that the connection is gone.
    private func traceReadAnswer(_ key: ReadKey, _ n: ReadNumber, _ c: EngineConnection, taken: String) {
        tracer?.record(category: .store, name: "store.read.answer", fields: {
            var fields = ["read": key.traceName, "number": String(n.value), "connection": String(c.id), "taken": taken]
            if let computer = key.computer { fields["computer"] = String(computer) }
            return fields
        }())
    }

    /// Every read under way or asked, by entry, and every read someone waits on: for the tests
    /// of the protocol, which check that each waiter waits on a read under way or asked.
    var readsInFlight: (byEntry: [String: [ReadNumber]], waitedOn: Set<ReadNumber>) {
        var byEntry: [String: [ReadNumber]] = [:]
        func note<V>(_ name: String, _ state: LoadState<V>?) {
            guard let reading = state?.reading else { return }
            byEntry[name] = switch reading {
            case .one(let n): [n]
            case .oneThenAgain(let n, let m, _): [n, m]
            }
        }
        note("engineStatus", engineStatus)
        note("engineRecord", engineRecord)
        for (c, s) in checkpointsByComputer { note("checkpoints:\(c)", s) }
        for (c, s) in recordsByComputer { note("records:\(c)", s) }
        for (c, s) in recordVerifyByComputer { note("verify:\(c)", s) }
        for (c, s) in recordHeadByComputer { note("head:\(c)", s) }
        for (c, s) in hostsByComputer { note("hosts:\(c)", s) }
        for (c, s) in sshInfoByComputer { note("ssh:\(c)", s) }
        for (q, s) in receiptsByQuery { note("receipts:\(q)", s) }
        for k in receiptDetailCache.keys { note("receipt:\(k)", receiptDetailCache.peek(k)) }
        for k in diffCache.keys { note("diff:\(k)", diffCache.peek(k)) }
        return (byEntry, Set(readWaiters.keys))
    }

    /// Tells everyone waiting on `numbers` whether the read's answer was kept.
    private func resume(_ numbers: [ReadNumber], kept: Bool) {
        for n in numbers {
            for continuation in readWaiters.removeValue(forKey: n) ?? [] { continuation.resume(returning: kept) }
        }
    }

    /// Where one entry of the store's reads is kept: read and written in place.
    private struct Slot<V: Sendable & Equatable> {
        let get: @MainActor () -> LoadState<V>?
        let put: @MainActor (LoadState<V>) -> Void
    }

    private func slot<V>(_ path: ReferenceWritableKeyPath<SiloStore, LoadState<V>>) -> Slot<V> {
        Slot(get: { self[keyPath: path] }, put: { self[keyPath: path] = $0 })
    }

    private func slot<K: Hashable, V>(_ path: ReferenceWritableKeyPath<SiloStore, [K: LoadState<V>]>, _ key: K) -> Slot<V> {
        Slot(get: { self[keyPath: path][key] }, put: { self[keyPath: path][key] = $0 })
    }

    private func recordSlot(_ computer: UInt64?) -> Slot<RecordLog> {
        guard let computer else { return slot(\.engineRecord) }
        return slot(\.recordsByComputer, computer)
    }

    /// An entry of a cache: an entry being read is never evicted, and the reads of one that is
    /// are dropped.
    private func receiptSlot(_ key: ReceiptKey) -> Slot<ReceiptDetail> {
        Slot(get: { self.receiptDetailCache.peek(key) },
             put: { self.retire(self.receiptDetailCache.set(key, $0, protecting: \.isLoading)) })
    }

    private func diffSlot(_ key: DiffKey) -> Slot<[DiffRow]> {
        Slot(get: { self.diffCache.peek(key) }, put: { self.retire(self.diffCache.set(key, $0, protecting: \.isLoading)) })
    }

    /// The version of the record of `computer` (see `recordVersionByComputer`): 0 before a read
    /// has landed, or after the record is dropped or wiped.
    public func recordVersion(of computer: UInt64) -> UInt64 {
        recordVersionByComputer[computer] ?? 0
    }

    /// Gives the record of `computer` the next version, while the store keeps it.
    private func recordLinesChanged(_ computer: UInt64) {
        guard keeps(.records(computer)) else { return }
        lastRecordVersion += 1
        recordVersionByComputer[computer] = lastRecordVersion
    }

    /// A receipt as the app shows it, once read.
    public func receiptPresentation(_ key: ReceiptKey) -> ReceiptPresentation? {
        receiptDetailCache[key]?.value.map(ReceiptPresentation.init(detail:))
    }

    private enum ExportAnswer: Sendable {
        case done(ExportOutput)
        case refused(ExportFailure)
    }

    /// What an export exports: a receipt named by its id, or the span between two checkpoints.
    private enum ExportTarget: Sendable {
        case receipt(UInt64)
        case between(computer: UInt64, from: UInt64, to: UInt64)
    }

    /// Exports a receipt of the history shown. With `destPath`, the engine writes it there; the
    /// path is checked and its folder's links resolved off the main actor first. `history` names
    /// the history the receipt was shown in: once the store shows another, whose receipt of the
    /// same number is another, the export is refused with `otherHistory`. A caller that keeps a
    /// receipt's numbers past the moment it read them, as a Save panel does, passes it.
    public func exportReceipt(
        _ receipt: UInt64, format: ExportFormat, includeRecord: Bool = true, includeDiffs: Bool = true,
        destPath: String? = nil, history: String? = nil
    ) async -> Result<ExportOutput, ExportFailure> {
        await tracked {
            await self.exportNow(.receipt(receipt), format, includeRecord, includeDiffs, destPath, history)
        }
    }

    /// Exports the span from checkpoint `from` to checkpoint `to` of `computer`, as
    /// `exportReceipt` exports one receipt, `history` included. `from` may be a checkpoint of a
    /// computer `computer` was forked from.
    public func exportReceiptBetween(
        computer: UInt64, from: UInt64, to: UInt64, format: ExportFormat, includeRecord: Bool = true,
        includeDiffs: Bool = true, destPath: String? = nil, history: String? = nil
    ) async -> Result<ExportOutput, ExportFailure> {
        await tracked {
            await self.exportNow(
                .between(computer: computer, from: from, to: to), format, includeRecord, includeDiffs, destPath, history)
        }
    }

    private func exportNow(
        _ target: ExportTarget, _ format: ExportFormat, _ includeRecord: Bool, _ includeDiffs: Bool, _ destPath: String?,
        _ shownIn: String?
    ) async -> Result<ExportOutput, ExportFailure> {
        guard case .live(let c) = phase, let history = projection?.history else {
            toasts.push(.warning, ExportFailure.notConnected.userMessage)
            return .failure(.notConnected)
        }
        // The connection is pinned to the history shown now, so it would export that history's
        // receipt of the same number.
        if let shownIn, shownIn != history {
            toasts.push(.error, ExportFailure.otherHistory.userMessage)
            return .failure(.otherHistory)
        }
        let client = c.client
        let answer = await c.calls.submit(.read) { () throws(SiloError) -> ExportAnswer in
            var path: String?
            if let destPath {
                switch ExportPath.resolve(destPath) {
                case .failure(let f): return .refused(f)
                case .success(let p): path = p
                }
            }
            // The receipt's numbers are of the history shown, the one the handle is pinned to:
            // once the engine has another, the export fails with `historyChanged`.
            let out: ExportOutput
            switch target {
            case .receipt(let receipt):
                out = try client.receiptsExport(
                    receipt: receipt, format: format, includeRecord: includeRecord, includeDiffs: includeDiffs, destPath: path)
            case .between(let computer, let from, let to):
                out = try client.receiptsExportBetween(
                    computer: computer, from: from, to: to, format: format, includeRecord: includeRecord,
                    includeDiffs: includeDiffs, destPath: path)
            }
            return .done(out)
        }
        let result: Result<ExportOutput, ExportFailure>
        switch answer {
        case .success(.done(.inlineText)) where !(projection?.history == history && phase.connection?.id == c.id):
            // The connection shown changed while the text was made: it may not be of the receipt
            // shown.
            result = .failure(.otherHistory)
        case .success(.done(let out)): result = .success(out)
        case .success(.refused(let f)): result = .failure(f)
        case .failure(let e) where e.code == .historyChanged:
            replaceConnection(c.id, reason: .historyMismatch)
            result = .failure(.otherHistory)
        case .failure(let e): result = .failure(.engine(e))
        }
        switch result {
        case .success(.written): toasts.push(.success, UserText.exportWritten)
        case .success(.inlineText): break
        case .failure(let f): toasts.push(.error, f.userMessage)
        }
        return result
    }

    // -----------------------------------------------------------------------------------------
    // Reads the store keeps fresh on its own
    // -----------------------------------------------------------------------------------------

    /// Reads again what `events` made stale, so Overview and History have what they show. The
    /// state shown holds the rest: each kind of event says here what it refreshes, if anything.
    private func refresh(after events: [EventRecord]) {
        for record in events {
            switch record.event {
            case .computerAdded(let e):
                refresh(.checkpoints(e.computer))
                refresh(.records(e.computer))
            case .computerCheckpoint(let e):
                refresh(.checkpoints(e.computer))
            case .hostAllowed(let c, _), .hostRevoked(let c, _), .networkMode(let c, _):
                // Only lists a view asked for are kept fresh.
                if hostsByComputer[c] != nil { refresh(.hosts(c)) }
            case .secretAdded, .secretDeleted:
                // Only the engine's own record holds a secret's events.
                refresh(.engineRecord)
            case .operationFinished(_, _, let computer):
                // An operation's lines are in its computer's record once it ended.
                if let c = computer, projection?.computer(c) != nil { refresh(.records(c)) }
            case .computerDropped:
                // What was read of it goes with it (`pruneComputers`).
                break
            case .sessionRegistered, .sessionEvicted, .callRefused:
                // About connections to the engine: nothing the app reads.
                break
            case .computerState, .secretHost, .secretAttached, .secretDetached, .linkRequested, .linkResolved,
                 .portOpening, .portState, .portClosed, .operationStarted:
                // The state shown holds them; a computer's record is read again once the
                // operation that wrote them ends.
                break
            }
        }
    }

    // -----------------------------------------------------------------------------------------
    // History
    // -----------------------------------------------------------------------------------------

    /// What History is built from, read on the main actor: each part a value, copied in O(1).
    private struct HistoryInputs: Sendable {
        let itemsByComputer: [UInt64: [HistoryBuilder.Item]]
        let engineItems: [HistoryBuilder.Item]
        let liveEvents: [EventRecord]
        let projection: SiloProjection?
        let names: [UInt64: String]
        let engineRecordWhole: Bool
    }

    private struct HistoryBuilt: Sendable {
        let entries: [HistoryEntry]
        let lacksEvents: Bool
        let named: [UInt64: String]
    }

    /// Builds History again from what is read now. The build walks every event of every record
    /// held, so it runs off the main actor, one at a time: one asked for while another runs
    /// starts when that one lands, from what is read then. A build lands only in the history it
    /// was asked in.
    func rebuildHistory() {
        historyAsked += 1
        if historyBuild == nil { startHistoryBuild() }
    }

    private func startHistoryBuild() {
        let asked = historyAsked
        let generation = historyGeneration
        let inputs = HistoryInputs(
            itemsByComputer: recordItemsByComputer, engineItems: engineRecordItems, liveEvents: liveEvents,
            projection: projection, names: observedComputerNames,
            engineRecordWhole: engineRecord.value.map { !$0.isTruncated } ?? false)
        historyBuild = Task { @MainActor [weak self] in
            let built = await Self.buildHistory(inputs)
            guard let self else { return }
            if self.historyGeneration == generation {
                self.historyEntries = built.entries
                self.historyLacksEvents = built.lacksEvents
                if built.named != self.historyComputerNames { self.historyComputerNames = built.named }
            }
            self.historyLanded = asked
            self.historyBuild = nil
            if self.historyAsked > asked { self.startHistoryBuild() }
        }
    }

    /// Waits until History holds what was read, and the state shown, before this call.
    func historySettled() async {
        let asked = historyAsked
        while historyLanded < asked, let build = historyBuild { await build.value }
    }

    @concurrent
    private nonisolated static func buildHistory(_ inputs: HistoryInputs) async -> HistoryBuilt {
        // An event is kept once, from the first line that holds it: a computer's lines first,
        // then the engine's own, which hold the same fields for the events of each computer.
        let items = inputs.itemsByComputer.keys.sorted().flatMap { inputs.itemsByComputer[$0] ?? [] } + inputs.engineItems
        var complete = Set(inputs.itemsByComputer.keys)
        // The engine's own record holds every event: read whole, it holds every computer's.
        if inputs.engineRecordWhole { complete.formUnion(inputs.names.keys) }
        let entries = HistoryBuilder.build(
            recordItems: items, liveEvents: inputs.liveEvents, projection: inputs.projection, names: inputs.names,
            completeComputers: complete)
        var named: [UInt64: String] = [:]
        var secretsAdded = Set<UInt64>()
        var computersAdded = Set<UInt64>()
        for event in items.lazy.map(\.event) + inputs.liveEvents.lazy.map(\.event) {
            switch event {
            case .secretAdded(let s, _): secretsAdded.insert(s)
            case .computerAdded(let e):
                computersAdded.insert(e.computer)
                named[e.computer] = e.name
            default: break
            }
        }
        return HistoryBuilt(
            entries: entries,
            lacksEvents: lacksEvents(inputs, secretsAdded: secretsAdded, computersAdded: computersAdded),
            named: named)
    }

    /// Whether the shown state holds what no event read explains: a secret whose adding is in
    /// no record line or event read, or a dropped computer whose record was never read and
    /// whose setup is in none. The engine's own record holds both once it is read.
    private nonisolated static func lacksEvents(
        _ inputs: HistoryInputs, secretsAdded: Set<UInt64>, computersAdded: Set<UInt64>
    ) -> Bool {
        guard let p = inputs.projection else { return false }
        if p.secrets.contains(where: { !secretsAdded.contains($0.id) }) { return true }
        let present = Set(p.computers.map(\.id))
        return inputs.names.keys.contains {
            !present.contains($0) && inputs.itemsByComputer[$0] == nil && !computersAdded.contains($0)
        }
    }

    /// History as shown: every entry, or one computer's when `historyFilter` is set.
    public var visibleHistory: [HistoryEntry] {
        guard let filter = historyFilter else { return historyEntries }
        return historyEntries.filter { $0.computer == filter }
    }

    /// Whether History may lack entries: the engine's own record or a computer's is not read, is
    /// being read, could not be read or was cut to its limit; events went by that the store does
    /// not hold; or the shown state holds what no event read explains.
    public var historyIsPartial: Bool {
        guard let p = projection else { return true }
        if liveEventsSkipped || historyLacksEvents { return true }
        func partial(_ state: LoadState<RecordLog>?) -> Bool {
            guard let state, let log = state.value else { return true }
            return state.isLoading || state.error != nil || state.unsupportedReason != nil || log.isTruncated
        }
        if partial(engineRecord) { return true }
        return p.computers.contains { partial(recordsByComputer[$0.id]) }
    }

    // -----------------------------------------------------------------------------------------
    // Navigation
    // -----------------------------------------------------------------------------------------

    /// Opens Overview, in `mode` when one is given.
    public func showOverview(_ mode: OverviewMode? = nil) {
        if let mode { overviewMode = mode }
        activeView = .overview
    }

    public func openComputer(_ id: UInt64) {
        guard projection?.computer(id) != nil else { return }
        scopeByComputer[id] = .live
        activeView = .computer(id)
    }

    /// Opens a computer scoped to a receipt. A span that names no checkpoint, or the same one
    /// twice, or a computer that is gone, opens nothing.
    @discardableResult
    public func openReceipt(computer id: UInt64, span: ReceiptSpan) -> Bool {
        guard span.isValid, projection?.computer(id) != nil else { return false }
        scopeByComputer[id] = .receipt(span)
        activeView = .computer(id)
        return true
    }

    /// Shows computer `id` live again. A computer the state shown does not hold keeps nothing.
    public func returnToLive(computer id: UInt64) {
        guard projection?.computer(id) != nil else { return }
        scopeByComputer[id] = .live
    }

    public func scope(of id: UInt64) -> ComputerScope {
        scopeByComputer[id] ?? .live
    }

    /// Picks the lens computer `id` shows. A computer the state shown does not hold keeps
    /// nothing.
    public func selectLens(_ lens: ComputerLens, computer id: UInt64) {
        guard projection?.computer(id) != nil else { return }
        lensByComputer[id] = lens
    }

    public func lens(of id: UInt64) -> ComputerLens {
        lensByComputer[id] ?? .record
    }

    // -----------------------------------------------------------------------------------------
    // Tabs
    // -----------------------------------------------------------------------------------------

    private func tabKey(_ history: String) -> String { "\(peerTabOrderKey).\(history)" }

    private func savedPeerTabOrder(_ history: String) -> [UInt64] {
        let saved = (defaults?.array(forKey: tabKey(history)) as? [NSNumber])?.map(\.uint64Value) ?? []
        var seen = Set<UInt64>()
        return saved.filter { seen.insert($0).inserted }
    }

    private func syncPeerTabs() {
        guard let p = projection else { return }
        let present = Set(p.computers.map(\.id))
        var seen = Set<UInt64>()
        var order = peerTabOrder.filter { present.contains($0) && seen.insert($0).inserted }
        for c in p.computers where seen.insert(c.id).inserted { order.append(c.id) }
        setPeerTabOrder(order)
    }

    private func setPeerTabOrder(_ order: [UInt64]) {
        guard order != peerTabOrder else { return }
        peerTabOrder = order
        if let history = projection?.history {
            defaults?.set(order.map { NSNumber(value: $0) }, forKey: tabKey(history))
        }
    }

    /// Moves the tabs at `offsets` to before `toOffset`, as SwiftUI's `onMove` asks.
    public func movePeerTab(fromOffsets offsets: IndexSet, toOffset: Int) {
        let valid = offsets.filter { $0 >= 0 && $0 < peerTabOrder.count }
        guard !valid.isEmpty else { return }
        let moving = valid.map { peerTabOrder[$0] }
        var rest = peerTabOrder.enumerated().filter { !valid.contains($0.offset) }.map(\.element)
        let target = toOffset - valid.filter { $0 < toOffset }.count
        rest.insert(contentsOf: moving, at: min(max(target, 0), rest.count))
        setPeerTabOrder(rest)
    }

    /// Moves tab `id` to just before tab `before`, or to the end when `before` is nil.
    public func movePeerTab(id: UInt64, before: UInt64?) {
        guard id != before, peerTabOrder.contains(id) else { return }
        var order = peerTabOrder.filter { $0 != id }
        let at = before.flatMap { b in order.firstIndex(of: b) } ?? order.count
        order.insert(id, at: at)
        setPeerTabOrder(order)
    }
}


extension SiloStore: EngineSessionDelegate {
    func sessionConnecting(reason: ResyncReason?) {
        epoch += 1
        setPhase(projection == nil ? .syncing : .resyncing(nil, reason: reason ?? .reconnected))
        abandonAll()
    }

    func sessionLive(_ connection: EngineConnection, snapshot: SiloProjection, ticket: UInt64) {
        // Reads of any other connection are dropped before this one is shown.
        if phase.connection?.id != connection.id { abandonAll() }
        epoch += 1
        commitWhole(snapshot, whole: true, ticket: ticket, on: connection)
    }

    func sessionFollowed(connection id: UInt64, events: EventBatch, snapshot: SiloProjection) {
        guard case .live(let c) = phase, c.id == id, let p = projection, snapshot.history == p.history,
              snapshot.seq > p.seq
        else { return }
        let fresh = events.records.filter { $0.seq > p.seq }
        noteOperations(fresh)
        highestObservedOpId = max(highestObservedOpId, snapshot.operations.map(\.id).max() ?? 0)
        liveEvents.append(contentsOf: fresh)
        if liveEvents.count > Self.liveEventsCapacity {
            liveEvents.removeFirst(liveEvents.count - Self.liveEventsCapacity)
            liveEventsSkipped = true
        }
        show(snapshot)
        resolvePending(whole: false, ticket: 0)
        refresh(after: fresh)
        projectionChanged()
    }

    /// The state read again on the same connection: its reads go on (`M5`), and how the
    /// operations of the events `follow` delivered ended is kept, though the events are not
    /// shown one by one.
    func sessionResynced(
        connection id: UInt64, snapshot: SiloProjection, whole: Bool, ticket: UInt64, events: [EventRecord]
    ) {
        guard let c = phase.connection, c.id == id, let p = projection, snapshot.history == p.history,
              snapshot.seq >= p.seq
        else { return }
        epoch += 1
        setPhase(.resyncing(c, reason: .followResync))
        noteOperations(events.filter { $0.seq > p.seq })
        commitWhole(snapshot, whole: whole, ticket: ticket, on: c)
    }

    func sessionDisconnected(_ error: SiloError?) {
        markDisconnected(error)
    }
}
