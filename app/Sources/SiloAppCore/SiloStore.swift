import Foundation
import Observation
import SiloClient

/// What the app shows, and the one place it changes.
///
/// It follows the protocol checked in the `## Protocol model` notes of `mac-app`. The state shown
/// is always one `libsilo_client` handed out with `snapshot()`, which follows the engine and
/// applies its events itself (`mac-app-language`: the app holds no logic):
/// - `projection` changes only when a connection's first state lands, when `follow` delivered
///   events together with the state they lead to, or when the state was read again. An action
///   never changes it (`AppShowsOnlyRealStates`); within a history its event number never goes
///   back (`NeverAheadOfEngine`).
/// - `epoch` goes up on every connection, every state read again and every disconnection. Any
///   other read keeps its answer only if the epoch, the history and the connection are still
///   the ones it was asked in (`AuxCacheMatchesHistory`). The connection's one handle is pinned
///   by the library to the history it opened on, the one shown: no action or read of it is
///   carried out or answered in another (`NoCrossHistoryMutation`, `NoCrossHistoryReadCommit`).
///   One that fails with `historyChanged` replaces the connection at once.
/// - An action resolves when the engine says how it ended, when a later state shows it ended,
///   or once a new connection is live after its outcome became unknown (`NoStuckCompletedOp`,
///   `ActionsEventuallyResolve`).
///
/// Every call of the engine runs off the main actor, on a worker thread of its own queue: actions
/// one at a time, other reads at most four at a time.
@MainActor
@Observable
public final class SiloStore {
    // -----------------------------------------------------------------------------------------
    // The protocol's state
    // -----------------------------------------------------------------------------------------

    public private(set) var connectionState: ConnectionState = .disconnected(lastError: nil)
    public private(set) var epoch: UInt64 = 0 {
        didSet { tracer?.record(category: .store, name: "store.epoch", fields: ["epoch": String(epoch)]) }
    }
    public private(set) var projection: SiloProjection?
    /// Actions asked for and not resolved, oldest first.
    public private(set) var pendingActions: [PendingAction] = []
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
    public var activeView: ActiveView = .overview {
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
    @ObservationIgnored private var connection: EngineConnection?
    /// The connection whose first state is shown, or a later one of the same run.
    @ObservationIgnored private var liveConnectionId: UInt64 = 0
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
    /// Per record (a computer's id, or `engineScope`): the number of the last read asked for,
    /// and of the last one kept.
    @ObservationIgnored private var recordReadsAsked: [UInt64: UInt64] = [:]
    @ObservationIgnored private var recordReadsKept: [UInt64: UInt64] = [:]
    /// The last number given in `recordVersionByComputer`. It only goes up.
    @ObservationIgnored private var lastRecordVersion: UInt64 = 0
    /// The key of the engine's own record in `recordReadsAsked` and `recordReadsKept`: the
    /// engine numbers computers from 1.
    private static let engineScope: UInt64 = 0
    @ObservationIgnored private var nextActionId: UInt64 = 1
    @ObservationIgnored private var tasks: [UInt64: Task<Void, Never>] = [:]
    @ObservationIgnored private var nextTaskId: UInt64 = 1
    /// Goes up with each `start` and `stop`, so a `stop` that finishes after a new `start` leaves
    /// the new run alone.
    @ObservationIgnored private var lifecycle: UInt64 = 0
    @ObservationIgnored private let actionLimiter = AsyncLimiter(limit: 1)
    @ObservationIgnored private let readLimiter = AsyncLimiter(limit: 4)
    @ObservationIgnored private var autoInFlight: Set<AutoLoad> = []
    @ObservationIgnored private var autoAgain: Set<AutoLoad> = []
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
    }

    /// Connects again now instead of waiting out the rest of a backoff.
    public func reconnectNow() {
        session.reconnectNow()
    }

    private var isLive: Bool { connectionState.isLive }

    private func show(_ p: SiloProjection) {
        projection = p
        projectionObserver?(p)
        tracer?.record(category: .store, name: "store.projection", fields: [
            "history": String(p.history.prefix(8)), "seq": String(p.seq), "computers": String(p.computers.count),
            "secrets": String(p.secrets.count), "pending": String(self.pendingActions.count),
        ])
    }

    private func setConnection(_ s: ConnectionState) {
        connectionState = s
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
        connection = nil
        setConnection(.disconnected(lastError: error))
        resetLoading()
    }

    /// A state that replaces the one shown: a connection's first, or one read again.
    private func commitWhole(_ snapshot: SiloProjection, whole: Bool, ticket: UInt64) {
        if projection?.history != snapshot.history {
            wipeHistory(for: snapshot.history)
        } else if let p = projection, snapshot.seq > p.seq {
            // The events between the two states were not delivered one by one.
            liveEventsSkipped = true
        }
        highestObservedOpId = max(highestObservedOpId, snapshot.operations.map(\.id).max() ?? 0)
        show(snapshot)
        setConnection(.live)
        resolvePending(whole: whole, ticket: ticket)
        projectionChanged()
        for c in snapshot.computers {
            autoLoad(.checkpoints(c.id))
            autoLoad(.records(c.id))
        }
        autoLoad(.engineRecord)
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
                    removePending(action.id)
                }
            case .unknownOutcome(let lost):
                if isLive, liveConnectionId > lost { removePending(action.id) }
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

    /// Drops what was read of computers that are gone. Their History stays, and so do the
    /// records of gone computers a present one was forked from, at any depth: a receipt that
    /// starts on one of them is cut from its record.
    private func pruneComputers(keeping present: Set<UInt64>) {
        func keep<V>(_ d: inout [UInt64: V], _ kept: Set<UInt64> = present) {
            if d.keys.contains(where: { !kept.contains($0) }) { d = d.filter { kept.contains($0.key) } }
        }
        keep(&checkpointsByComputer)
        let recordsKept = present.union(ancestorsOfPresent(present))
        keep(&recordsByComputer, recordsKept)
        keep(&recordVersionByComputer, recordsKept)
        keep(&recordVerifyByComputer)
        keep(&recordHeadByComputer)
        keep(&hostsByComputer)
        keep(&sshInfoByComputer)
        keep(&scopeByComputer)
        keep(&lensByComputer)
        if receiptsByQuery.keys.contains(where: { !present.contains($0.computer) }) {
            receiptsByQuery = receiptsByQuery.filter { present.contains($0.key.computer) }
        }
        if diffCache.keys.contains(where: { !present.contains($0.computer) }) {
            diffCache.removeAll { !present.contains($0.computer) }
        }
        let goneReceipts = receiptDetailCache.keys.contains {
            if case .between(let c, _, _) = $0 { return !present.contains(c) }
            return false
        }
        if goneReceipts {
            receiptDetailCache.removeAll {
                if case .between(let c, _, _) = $0 { return !present.contains(c) }
                return false
            }
        }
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

    /// A new history: nothing read in the old one holds in it.
    private func wipeHistory(for history: String) {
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
        pendingActions = []
        liveEvents = []
        liveEventsSkipped = false
        historyLacksEvents = false
        recordItemsByComputer = [:]
        engineRecordItems = []
        recordReadsKept = [:]
        engineStatus = .idle
        scopeByComputer = [:]
        lensByComputer = [:]
        historyFilter = nil
        historyComputers = []
        activeView = .overview
        peerTabOrder = savedPeerTabOrder(history)
    }

    /// A read whose answer will be dropped no longer shows as loading. Values read stay.
    private func resetLoading() {
        func idle<V>(_ s: LoadState<V>) -> LoadState<V> {
            var s = s
            s.abandon()
            return s
        }
        engineStatus = idle(engineStatus)
        checkpointsByComputer = checkpointsByComputer.mapValues(idle)
        recordsByComputer = recordsByComputer.mapValues(idle)
        engineRecord = idle(engineRecord)
        recordVerifyByComputer = recordVerifyByComputer.mapValues(idle)
        recordHeadByComputer = recordHeadByComputer.mapValues(idle)
        hostsByComputer = hostsByComputer.mapValues(idle)
        sshInfoByComputer = sshInfoByComputer.mapValues(idle)
        receiptsByQuery = receiptsByQuery.mapValues(idle)
        receiptDetailCache.mapValues(idle)
        diffCache.mapValues(idle)
    }

    // -----------------------------------------------------------------------------------------
    // Actions
    // -----------------------------------------------------------------------------------------

    /// Sends `action` to the engine and returns once the engine answered the call, with the
    /// pending action's id (nil when it was not sent). The shown state does not change here:
    /// the action is pending until the engine's state shows its end.
    @discardableResult
    public func perform(_ action: UserAction) async -> UInt64? {
        // A secret's value is wiped whatever happens: sent, refused, or never sent because no
        // thread could be made or the connection was closed.
        defer { action.discard() }
        guard isLive, let c = connection, let p = projection else {
            traceAction("store.action.unsent", nil, action.summary, ["reason": "notConnected"])
            toasts.push(.warning, UserText.notConnectedForAction)
            return nil
        }
        let id = nextActionId
        nextActionId += 1
        pendingActions.append(PendingAction(id: id, summary: action.summary, phase: .sending))
        traceAction("store.action.start", id, action.summary)
        let history = p.history
        let client = c.client
        let controller = session
        let limiter = actionLimiter
        let answer = await tracked {
            await limiter.run { () throws(SiloError) -> CallAnswer in
                // Actions run one at a time on the connection's handle. Once the engine has
                // another history than the one the handle opened on, the library carries out no
                // call of it there: each fails with `historyChanged`, or `outcomeUnknown` when it
                // was already sent.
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
        return await perform(revert.action)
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
            removePending(id)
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
                removePending(id)
                return
            }
            let running = projection?.operations.contains { $0.id == op } ?? false
            if let outcome = completedOpsInHistory[op] {
                // `follow` delivered the end before the call returned.
                resolveFinished(id, outcome: outcome)
            } else if !running && highestObservedOpId >= op {
                removePending(id)
            } else {
                // Running, or not yet in the state shown: the state may be one step behind the
                // engine's answer.
                pendingActions[index].phase = .waitingOp(op, acceptTicket: ticket)
            }
        case .failure(let error) where error.code == .historyChanged:
            // The library refused the call before sending it: the engine has a new history, and
            // nothing was changed. The connection is of the old one: it is replaced at once.
            removePending(id)
            toasts.push(.warning, UserText.otherHistory)
            replaceConnection(connection, reason: .historyMismatch)
        case .failure(let error) where Self.outcomeIsUnknown(error):
            // Only the state of a connection opened after this answer can say what happened: one
            // already open, even a replacement, may have read its state before the call landed.
            let lostAfter = max(connection, session.highestConnectionId)
            pendingActions[index].phase = .unknownOutcome(connection: lostAfter)
            toasts.push(.warning, UserText.outcomeUnknown(error))
            if let active = session.activeConnectionId, active <= lostAfter {
                replaceConnection(active, reason: .outcomeUnknown)
            }
            resolvePending(whole: false, ticket: 0)
        case .failure(let error) where error.code == .handleClosed:
            // The call waited behind the close of its connection, which the app closed to connect
            // again: the library never sent it, and nothing was changed. The connection that
            // replaced the closed one stays.
            removePending(id)
            toasts.push(.warning, UserText.connectionReplacedForAction)
        case .failure(let error):
            // Refused: the engine changed nothing.
            removePending(id)
            toasts.push(.error, error.userMessage)
        }
    }

    /// Has the session replace connection `id` at once, if it is still the open one. When it is
    /// the one shown, nothing more is taken from it.
    private func replaceConnection(_ id: UInt64, reason: ResyncReason) {
        guard session.restartConnection(ifCurrent: id, reason: reason), id == connection?.id else { return }
        epoch += 1
        connection = nil
        setConnection(.resyncing(reason: reason))
        resetLoading()
    }

    private func resolveFinished(_ id: UInt64, outcome: OperationOutcome?) {
        removePending(id)
        if case .failed(let code) = outcome {
            toasts.push(.error, UserText.operationFailed(code))
        }
    }

    private func removePending(_ id: UInt64) {
        if tracer?.isEnabled == true, let action = pendingActions.first(where: { $0.id == id }) {
            traceAction("store.action.resolved", id, action.summary)
        }
        pendingActions.removeAll { $0.id == id }
    }

    /// The call may or may not have reached the engine. `handleClosed` and `historyChanged` are
    /// not: the library returns them only for a call it never sent.
    nonisolated static func outcomeIsUnknown(_ error: SiloError) -> Bool {
        switch error {
        case .decodingFailed, .unsupportedVersion: true
        case .failed(let code, _):
            switch code {
            case .outcomeUnknown, .engineUnreachable, .sessionEvicted, .invalidHandle, .protocolViolation:
                true
            default: false
            }
        }
    }

    /// A read failed because of its connection, not because of what it asked: what it read
    /// stays as it was.
    nonisolated static func connectionFailed(_ error: SiloError) -> Bool {
        outcomeIsUnknown(error) || error.code == .handleClosed || error.code == .historyChanged
    }

    public func dismissToast(_ id: UInt64) {
        toasts.dismiss(id)
    }

    // -----------------------------------------------------------------------------------------
    // Reads
    // -----------------------------------------------------------------------------------------

    /// Runs one read on the connection's handle, at most four at a time. The handle is pinned
    /// to the history shown, so an answer it hands out is of that history, and once the engine
    /// has another the read fails with `historyChanged`, which replaces the connection at once.
    /// `begin` runs if the read starts; `commit` only if its answer is of the shown history,
    /// epoch and connection; `abandon` otherwise. Returns whether it was kept.
    private func auxRead<T: Sendable>(
        _ body: @escaping @Sendable (any SiloClientProtocol) throws(SiloError) -> T,
        begin: () -> Void,
        commit: (Result<T, SiloError>) -> Void,
        abandon: () -> Void
    ) async -> Bool {
        guard isLive, let c = connection, let history = projection?.history else { return false }
        let requestEpoch = epoch
        begin()
        let client = c.client
        let answer = await readLimiter.run { () throws(SiloError) -> T in try body(client) }
        let fresh = epoch == requestEpoch && projection?.history == history && isLive && connection?.id == c.id
        switch answer {
        case .success(let v) where fresh:
            commit(.success(v))
            return true
        case .failure(let e) where e.code == .historyChanged:
            abandon()
            replaceConnection(c.id, reason: .historyMismatch)
            return false
        case .failure(let e) where fresh && !Self.connectionFailed(e):
            commit(.failure(e))
            return true
        default:
            abandon()
            return false
        }
    }

    /// Whether the store keeps what is read of computer `c`: only while it is present, as
    /// `pruneComputers` keeps it. A read asked or answered once `c` is dropped writes nothing,
    /// so it does not bring back what the drop removed.
    private func keepsReads(of c: UInt64) -> Bool {
        projection?.computer(c) != nil
    }

    /// Whether the store keeps the record of computer `c`: while it is present, or a present
    /// computer was forked from it, as `pruneComputers` keeps records.
    private func keepsRecord(of c: UInt64) -> Bool {
        if keepsReads(of: c) { return true }
        guard let p = projection else { return false }
        return ancestorsOfPresent(Set(p.computers.map(\.id))).contains(c)
    }

    /// Changes what is read of computer `c` in `states`, while the store keeps it.
    private func updateRead<V>(
        _ states: ReferenceWritableKeyPath<SiloStore, [UInt64: LoadState<V>]>, _ c: UInt64,
        _ change: (inout LoadState<V>) -> Void
    ) {
        guard keepsReads(of: c) else { return }
        change(&self[keyPath: states][c, default: .idle])
    }

    @discardableResult
    public func loadEngineStatus() async -> Bool {
        await tracked {
            await self.auxRead({ client throws(SiloError) in try client.engineStatus() },
                               begin: { self.engineStatus.begin() }, commit: { self.engineStatus.finish($0) },
                               abandon: { self.engineStatus.abandon() })
        }
    }

    @discardableResult
    public func loadCheckpoints(computer c: UInt64) async -> Bool {
        await tracked {
            await self.auxRead({ client throws(SiloError) in try client.checkpointsList(computer: c) },
                               begin: { self.updateRead(\.checkpointsByComputer, c) { $0.begin() } },
                               commit: { r in self.updateRead(\.checkpointsByComputer, c) { $0.finish(r) } },
                               abandon: { self.checkpointsByComputer[c]?.abandon() })
        }
    }

    /// Reads a computer's record: the lines after the last one held, or all of it when `full`
    /// or when none is held. Lines are merged and decoded off the main actor, and a read never
    /// replaces one asked for after it.
    @discardableResult
    public func loadRecords(computer c: UInt64, full: Bool = false) async -> Bool {
        await tracked { await self.recordsNow(c, full: full) }
    }

    /// Reads the engine's own record as `loadRecords` reads a computer's.
    @discardableResult
    public func loadEngineRecord(full: Bool = false) async -> Bool {
        await tracked { await self.recordsNow(nil, full: full) }
    }

    /// The state of the record of `computer`, or of the engine's own when nil.
    private func recordState(_ computer: UInt64?) -> LoadState<RecordLog>? {
        guard let computer else { return engineRecord }
        return recordsByComputer[computer]
    }

    /// Changes the state of the record of `computer`, or of the engine's own when nil, while the
    /// store keeps it. History's items are kept either way: History stays for gone computers.
    private func updateRecordState(_ computer: UInt64?, _ body: (inout LoadState<RecordLog>) -> Void) {
        guard let computer else { return body(&engineRecord) }
        guard keepsRecord(of: computer) else { return }
        body(&recordsByComputer[computer, default: .idle])
    }

    /// The version of the record of `computer` (see `recordVersionByComputer`): 0 before a read
    /// has landed, or after the record is dropped or wiped.
    public func recordVersion(of computer: UInt64) -> UInt64 {
        recordVersionByComputer[computer] ?? 0
    }

    /// Gives the record of `computer` the next version, while the store keeps it.
    private func recordLinesChanged(_ computer: UInt64) {
        guard keepsRecord(of: computer) else { return }
        lastRecordVersion += 1
        recordVersionByComputer[computer] = lastRecordVersion
    }

    private func recordsNow(_ computer: UInt64?, full: Bool) async -> Bool {
        let key = computer ?? Self.engineScope
        let held = full ? nil : recordState(computer)?.value
        // What the read starts from. If the record changed before the answer lands, the answer
        // replaces lines other than `held`, so it is a change even when it adds nothing to them.
        let versionAsked = computer.map(recordVersion(of:))
        let number = (recordReadsAsked[key] ?? 0) + 1
        let query = RecordQuery(computer: computer, sinceNs: held?.lastTimeNs)
        let kept = await auxRead(
            { client throws(SiloError) -> RecordRead in
                let lines = try client.recordQuery(query)
                var log = held ?? RecordLog()
                log.merge(lines)
                // Compared byte-for-byte off the main actor; a merge that adds nothing keeps the
                // same storage buffer, which compares in O(1).
                return RecordRead(log: log, items: HistoryBuilder.recordItems(log.lines), changed: !log.sameBytes(as: held))
            },
            begin: {
                recordReadsAsked[key] = number
                updateRecordState(computer) { $0.begin() }
            },
            commit: { result in
                guard number > (recordReadsKept[key] ?? 0) else { return }
                recordReadsKept[key] = number
                switch result {
                case .success(let read):
                    updateRecordState(computer) { $0.finish(.success(read.log)) }
                    if let computer {
                        if read.changed || recordVersion(of: computer) != versionAsked { recordLinesChanged(computer) }
                        recordItemsByComputer[computer] = read.items
                    } else {
                        engineRecordItems = read.items
                    }
                case .failure(let e):
                    let hadLines = recordState(computer)?.value != nil
                    updateRecordState(computer) { $0.finish(.failure(e)) }
                    // An answer that the engine does not support this drops the lines held.
                    if let computer, hadLines, recordState(computer)?.value == nil { recordLinesChanged(computer) }
                }
            },
            abandon: {
                guard recordReadsAsked[key] == number else { return }
                if let computer {
                    recordsByComputer[computer]?.abandon()
                } else {
                    engineRecord.abandon()
                }
            })
        if kept { rebuildHistory() }
        return kept
    }

    private struct RecordRead: Sendable {
        let log: RecordLog
        let items: [HistoryBuilder.Item]
        /// Whether `log` holds other lines than the read started from.
        let changed: Bool
    }

    @discardableResult
    public func loadRecordHead(computer c: UInt64) async -> Bool {
        await tracked {
            await self.auxRead({ client throws(SiloError) in try client.recordHead(computer: c) },
                               begin: { self.updateRead(\.recordHeadByComputer, c) { $0.begin() } },
                               commit: { r in self.updateRead(\.recordHeadByComputer, c) { $0.finish(r) } },
                               abandon: { self.recordHeadByComputer[c]?.abandon() })
        }
    }

    @discardableResult
    public func verifyRecord(computer c: UInt64) async -> Bool {
        await tracked {
            await self.auxRead({ client throws(SiloError) in try client.recordVerify(computer: c) },
                               begin: { self.updateRead(\.recordVerifyByComputer, c) { $0.begin() } },
                               commit: { r in self.updateRead(\.recordVerifyByComputer, c) { $0.finish(r) } },
                               abandon: { self.recordVerifyByComputer[c]?.abandon() })
        }
    }

    @discardableResult
    public func loadHosts(computer c: UInt64) async -> Bool {
        await tracked {
            await self.auxRead({ client throws(SiloError) in try client.networkListHosts(computer: c) },
                               begin: { self.updateRead(\.hostsByComputer, c) { $0.begin() } },
                               commit: { r in self.updateRead(\.hostsByComputer, c) { $0.finish(r) } },
                               abandon: { self.hostsByComputer[c]?.abandon() })
        }
    }

    @discardableResult
    public func loadSshInfo(computer c: UInt64) async -> Bool {
        await tracked {
            await self.auxRead({ client throws(SiloError) in try client.computersSshInfo(computer: c) },
                               begin: { self.updateRead(\.sshInfoByComputer, c) { $0.begin() } },
                               commit: { r in self.updateRead(\.sshInfoByComputer, c) { $0.finish(r) } },
                               abandon: { self.sshInfoByComputer[c]?.abandon() })
        }
    }

    @discardableResult
    public func loadReceipts(_ key: ReceiptQueryKey) async -> Bool {
        await tracked {
            await self.auxRead(
                { client throws(SiloError) in try client.receiptsList(computer: key.computer, sinceNs: key.sinceNs, untilNs: key.untilNs) },
                begin: { if self.keepsReads(of: key.computer) { self.receiptsByQuery[key, default: .idle].begin() } },
                commit: { r in if self.keepsReads(of: key.computer) { self.receiptsByQuery[key, default: .idle].finish(r) } },
                abandon: { self.receiptsByQuery[key]?.abandon() })
        }
    }

    @discardableResult
    public func loadReceipt(_ key: ReceiptKey) async -> Bool {
        await tracked {
            await self.auxRead(
                { client throws(SiloError) in
                    switch key {
                    case .receipt(let id): try client.receiptsGet(receipt: id)
                    case .between(let c, let from, let to): try client.receiptsGetBetween(computer: c, from: from, to: to)
                    }
                },
                begin: { self.updateReceipt(key) { $0.begin() } },
                commit: { r in self.updateReceipt(key) { $0.finish(r) } },
                abandon: { self.updateReceipt(key) { $0.abandon() } })
        }
    }

    @discardableResult
    public func loadDiff(_ key: DiffKey) async -> Bool {
        await tracked {
            await self.auxRead(
                { client throws(SiloError) in try client.checkpointsDiff(computer: key.computer, from: key.from, to: key.to) },
                begin: { self.updateDiff(key) { $0.begin() } },
                commit: { r in self.updateDiff(key) { $0.finish(r) } },
                abandon: { self.updateDiff(key) { $0.abandon() } })
        }
    }

    /// Changes a receipt read: one between two checkpoints of a computer only while the store
    /// keeps what is read of it.
    private func updateReceipt(_ key: ReceiptKey, _ change: (inout LoadState<ReceiptDetail>) -> Void) {
        if case .between(let c, _, _) = key, !keepsReads(of: c) { return }
        receiptDetailCache.update(key, default: .idle, change)
    }

    /// Changes a diff read, while the store keeps what is read of its computer.
    private func updateDiff(_ key: DiffKey,_ change: (inout LoadState<[DiffRow]>) -> Void) {
        guard keepsReads(of: key.computer) else { return }
        diffCache.update(key, default: .idle, change)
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
    /// path is checked and its folder's links resolved off the main actor first.
    public func exportReceipt(
        _ receipt: UInt64, format: ExportFormat, includeRecord: Bool = true, includeDiffs: Bool = true,
        destPath: String? = nil
    ) async -> Result<ExportOutput, ExportFailure> {
        await tracked {
            await self.exportNow(.receipt(receipt), format, includeRecord, includeDiffs, destPath)
        }
    }

    /// Exports the span from checkpoint `from` to checkpoint `to` of `computer`, as
    /// `exportReceipt` exports one receipt. `from` may be a checkpoint of a computer `computer`
    /// was forked from.
    public func exportReceiptBetween(
        computer: UInt64, from: UInt64, to: UInt64, format: ExportFormat, includeRecord: Bool = true,
        includeDiffs: Bool = true, destPath: String? = nil
    ) async -> Result<ExportOutput, ExportFailure> {
        await tracked {
            await self.exportNow(.between(computer: computer, from: from, to: to), format, includeRecord, includeDiffs, destPath)
        }
    }

    private func exportNow(
        _ target: ExportTarget, _ format: ExportFormat, _ includeRecord: Bool, _ includeDiffs: Bool, _ destPath: String?
    ) async -> Result<ExportOutput, ExportFailure> {
        guard isLive, let c = connection, let history = projection?.history else {
            toasts.push(.warning, ExportFailure.notConnected.userMessage)
            return .failure(.notConnected)
        }
        let client = c.client
        let requestEpoch = epoch
        let answer = await readLimiter.run { () throws(SiloError) -> ExportAnswer in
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
        case .success(.done(.inlineText)) where !(epoch == requestEpoch && projection?.history == history && isLive && connection?.id == c.id):
            // The state shown changed while the text was made: it may not be of the receipt shown.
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

    /// A read the store makes on its own when the state changes, so Overview has what it shows.
    enum AutoLoad: Hashable {
        case checkpoints(UInt64)
        case records(UInt64)
        /// The engine's own record.
        case engineRecord
        case hosts(UInt64)
    }

    /// Runs `load`, once at a time per read: asked again while it runs, it runs once more after.
    private func autoLoad(_ load: AutoLoad) {
        guard isLive else { return }
        if autoInFlight.contains(load) {
            autoAgain.insert(load)
            return
        }
        autoInFlight.insert(load)
        spawn { [weak self] in
            guard let self else { return }
            repeat {
                self.autoAgain.remove(load)
                guard self.isLive else { break }
                switch load {
                case .checkpoints(let c): _ = await self.loadCheckpoints(computer: c)
                case .records(let c): _ = await self.loadRecords(computer: c)
                case .engineRecord: _ = await self.loadEngineRecord()
                case .hosts(let c): _ = await self.loadHosts(computer: c)
                }
            } while self.autoAgain.contains(load)
            self.autoInFlight.remove(load)
        }
    }

    /// The reads events make stale.
    private func autoLoad(after events: [EventRecord]) {
        for record in events {
            switch record.event {
            case .computerAdded(let e):
                autoLoad(.checkpoints(e.computer))
                autoLoad(.records(e.computer))
            case .computerCheckpoint(let e):
                autoLoad(.checkpoints(e.computer))
            case .hostAllowed(let c, _), .hostRevoked(let c, _), .networkMode(let c, _):
                if hostsByComputer[c] != nil { autoLoad(.hosts(c)) }
            case .secretAdded, .secretDeleted:
                // Only the engine's own record holds a secret's events.
                autoLoad(.engineRecord)
            case .operationFinished(_, _, let computer):
                if let c = computer, projection?.computer(c) != nil { autoLoad(.records(c)) }
            default:
                break
            }
        }
    }

    // -----------------------------------------------------------------------------------------
    // History
    // -----------------------------------------------------------------------------------------

    private func rebuildHistory() {
        // An event is kept once, from the first line that holds it: a computer's lines first,
        // then the engine's own, which hold the same fields for the events of each computer.
        let items = recordItemsByComputer.keys.sorted().flatMap { recordItemsByComputer[$0] ?? [] } + engineRecordItems
        var complete = Set(recordItemsByComputer.keys)
        // The engine's own record holds every event: read whole, it holds every computer's.
        if let log = engineRecord.value, !log.isTruncated { complete.formUnion(observedComputerNames.keys) }
        historyEntries = HistoryBuilder.build(
            recordItems: items, liveEvents: liveEvents, projection: projection, names: observedComputerNames,
            completeComputers: complete)
        historyLacksEvents = lacksEvents(items)
        var named: [UInt64: String] = [:]
        for event in items.map(\.event) + liveEvents.map(\.event) {
            if case .computerAdded(let e) = event { named[e.computer] = e.name }
        }
        if named != historyComputerNames { historyComputerNames = named }
    }

    /// Whether the shown state holds what no event read explains: a secret whose adding is in
    /// no record line or event read, or a dropped computer whose record was never read and
    /// whose setup is in none. The engine's own record holds both once it is read.
    private func lacksEvents(_ items: [HistoryBuilder.Item]) -> Bool {
        guard let p = projection else { return false }
        var secretsAdded = Set<UInt64>()
        var computersAdded = Set<UInt64>()
        for event in items.map(\.event) + liveEvents.map(\.event) {
            switch event {
            case .secretAdded(let s, _): secretsAdded.insert(s)
            case .computerAdded(let e): computersAdded.insert(e.computer)
            default: break
            }
        }
        if p.secrets.contains(where: { !secretsAdded.contains($0.id) }) { return true }
        let present = Set(p.computers.map(\.id))
        return observedComputerNames.keys.contains {
            !present.contains($0) && recordItemsByComputer[$0] == nil && !computersAdded.contains($0)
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

    public func returnToLive(computer id: UInt64) {
        scopeByComputer[id] = .live
    }

    public func scope(of id: UInt64) -> ComputerScope {
        scopeByComputer[id] ?? .live
    }

    public func selectLens(_ lens: ComputerLens, computer id: UInt64) {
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
        connection = nil
        setConnection(projection == nil ? .syncing : .resyncing(reason: reason ?? .reconnected))
        resetLoading()
    }

    func sessionLive(_ connection: EngineConnection, snapshot: SiloProjection, ticket: UInt64) {
        self.connection = connection
        liveConnectionId = connection.id
        epoch += 1
        commitWhole(snapshot, whole: true, ticket: ticket)
    }

    func sessionFollowed(connection id: UInt64, result: FollowResult, snapshot: SiloProjection) {
        guard connection?.id == id, isLive, let p = projection, snapshot.history == p.history, snapshot.seq > p.seq else {
            return
        }
        let fresh = result.events.filter { $0.seq > p.seq }
        for record in fresh {
            switch record.event {
            case .operationStarted(let e):
                highestObservedOpId = max(highestObservedOpId, e.op)
            case .operationFinished(let op, let outcome, _):
                highestObservedOpId = max(highestObservedOpId, op)
                completedOpsInHistory.record(op, outcome)
            default:
                break
            }
        }
        highestObservedOpId = max(highestObservedOpId, snapshot.operations.map(\.id).max() ?? 0)
        liveEvents.append(contentsOf: fresh)
        if liveEvents.count > Self.liveEventsCapacity {
            liveEvents.removeFirst(liveEvents.count - Self.liveEventsCapacity)
            liveEventsSkipped = true
        }
        show(snapshot)
        resolvePending(whole: false, ticket: 0)
        autoLoad(after: fresh)
        projectionChanged()
    }

    func sessionResynced(connection id: UInt64, snapshot: SiloProjection, whole: Bool, ticket: UInt64) {
        guard connection?.id == id, let p = projection, snapshot.history == p.history, snapshot.seq >= p.seq else {
            return
        }
        epoch += 1
        setConnection(.resyncing(reason: .followResync))
        commitWhole(snapshot, whole: whole, ticket: ticket)
    }

    func sessionDisconnected(_ error: SiloError?) {
        markDisconnected(error)
    }
}
