import Foundation
import Observation
import SiloClient

/// What the app shows, and the one place it changes.
///
/// It follows the protocol checked in the `## Protocol model` notes of `mac-app`:
/// - `projection` changes only when a whole state read with `snapshot()` lands in the epoch it
///   was asked in, or when `follow()` delivers whole inputs that directly follow it, in its
///   history. An action never changes it (`AppShowsOnlyRealStates`).
/// - `epoch` goes up on every connection, every read of the whole state and every disconnection.
///   A read of the whole state, and any other read, keeps its answer only if the epoch and the
///   history are still the ones it was asked in (`AuxCacheMatchesHistory`).
/// - An action resolves when the engine says how it ended, when the whole state is read again,
///   or at once when nothing is left to wait for (`NoStuckCompletedOp`,
///   `ActionsEventuallyResolve`).
///
/// Every call of the engine runs off the main actor.
@MainActor
@Observable
public final class SiloStore {
    // -----------------------------------------------------------------------------------------
    // The protocol's state
    // -----------------------------------------------------------------------------------------

    public private(set) var connectionState: ConnectionState = .disconnected(lastError: nil)
    public private(set) var epoch: UInt64 = 0
    public private(set) var projection: ClientProjection?
    /// Actions asked for and not resolved, oldest first.
    public private(set) var pendingActions: [PendingAction] = []
    /// How each operation of this history ended, as `follow` said.
    public private(set) var completedOpsInHistory: [UInt64: OperationOutcome] = [:]

    // -----------------------------------------------------------------------------------------
    // Reads of this history
    // -----------------------------------------------------------------------------------------

    public private(set) var engineStatus: LoadState<EngineStatus> = .idle
    public private(set) var checkpointsByComputer: [UInt64: LoadState<[CheckpointRow]>] = [:]
    public private(set) var recordsByComputer: [UInt64: LoadState<RecordLog>] = [:]
    public private(set) var recordVerifyByComputer: [UInt64: LoadState<RecordVerify>] = [:]
    public private(set) var recordHeadByComputer: [UInt64: LoadState<RecordHead>] = [:]
    public private(set) var hostsByComputer: [UInt64: LoadState<HostLists>] = [:]
    public private(set) var sshInfoByComputer: [UInt64: LoadState<SshInfo>] = [:]
    public private(set) var receiptsByComputer: [UInt64: LoadState<[ReceiptSummary]>] = [:]
    public static let detailCacheCapacity = 64
    public private(set) var receiptDetailCache = LRUCache<ReceiptKey, LoadState<ReceiptDetail>>(capacity: detailCacheCapacity)
    public private(set) var diffCache = LRUCache<DiffKey, LoadState<[DiffRow]>>(capacity: detailCacheCapacity)
    /// The name of every computer seen in this history, dropped ones too.
    public private(set) var observedComputerNames: [UInt64: String] = [:]
    /// Newest first.
    public private(set) var historyEntries: [HistoryEntry] = []

    // -----------------------------------------------------------------------------------------
    // What the person sees and chose
    // -----------------------------------------------------------------------------------------

    public private(set) var toasts = ToastQueue()
    public var activeView: ActiveView = .overview
    public var overviewMode: OverviewMode = .timeline
    /// History shows only this computer's entries when set.
    public var historyFilter: UInt64?
    public private(set) var scopeByComputer: [UInt64: ComputerScope] = [:]
    public private(set) var lensByComputer: [UInt64: ComputerLens] = [:]
    /// The order of the computers' tabs. Every computer is a peer and has one.
    public private(set) var peerTabOrder: [UInt64] = []

    // -----------------------------------------------------------------------------------------
    // Inside
    // -----------------------------------------------------------------------------------------

    @ObservationIgnored let session: EngineSessionController
    @ObservationIgnored private var connection: EngineConnection?
    @ObservationIgnored private var lastDisconnectError: SiloError?
    /// What `follow` delivered while the whole state was being read, replayed once it lands.
    @ObservationIgnored private var bufferedFollow: [FollowResult] = []
    static let bufferedFollowCapacity = 256
    /// The events `follow` delivered in this history, for History until the record holds them.
    @ObservationIgnored private var liveEvents: [EventRecord] = []
    /// History's part read from the record, rebuilt only when the record is read again.
    @ObservationIgnored private var recordHistoryItems = HistoryBuilder.recordItems([])
    static let liveEventsCapacity = 2_000
    @ObservationIgnored private var nextActionId: UInt64 = 1
    @ObservationIgnored private var tasks: [UInt64: Task<Void, Never>] = [:]
    @ObservationIgnored private var nextTaskId: UInt64 = 1
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private let peerTabOrderKey: String
    /// Told of every projection the store shows, and of every connection state, in order: for
    /// the tests of the protocol.
    @ObservationIgnored var projectionObserver: ((ClientProjection) -> Void)?
    @ObservationIgnored var connectionObserver: ((ConnectionState) -> Void)?

    private func show(_ p: ClientProjection) {
        projection = p
        projectionObserver?(p)
    }

    private func setConnection(_ s: ConnectionState) {
        connectionState = s
        connectionObserver?(s)
    }

    public init(
        clientFactory: @escaping EngineSessionController.ClientFactory,
        followTimeoutMs: Int32 = 1000,
        reconnectBackoff: ReconnectPolicy = .standard,
        defaults: UserDefaults? = nil,
        peerTabOrderKey: String = "silo.peerTabOrder"
    ) {
        session = EngineSessionController(
            clientFactory: clientFactory, followTimeoutMs: followTimeoutMs, reconnectBackoff: reconnectBackoff)
        self.defaults = defaults
        self.peerTabOrderKey = peerTabOrderKey
        if let saved = defaults?.array(forKey: peerTabOrderKey) as? [NSNumber] {
            peerTabOrder = saved.map(\.uint64Value)
        }
    }

    /// Connects to the engine and follows it until `stop()`.
    public func start() {
        session.start(delegate: self)
    }

    /// Closes the connection and waits for every call the store started to return.
    public func stop() async {
        await session.stop()
        markDisconnected(nil)
        while let (_, task) = tasks.first {
            await task.value
        }
    }

    /// Connects again now instead of waiting out the rest of a backoff.
    public func reconnectNow() {
        session.reconnectNow()
    }

    // -----------------------------------------------------------------------------------------
    // Connection and the whole state
    // -----------------------------------------------------------------------------------------

    /// Starts a task the store waits for in `stop()`.
    private func track(_ body: @escaping @MainActor () async -> Void) {
        let id = nextTaskId
        nextTaskId += 1
        tasks[id] = Task { @MainActor [weak self] in
            await body()
            self?.tasks[id] = nil
        }
    }

    private func markDisconnected(_ error: SiloError?) {
        epoch += 1
        connection = nil
        lastDisconnectError = error
        setConnection(.disconnected(lastError: error))
        bufferedFollow = []
        for i in pendingActions.indices {
            if case .waitingOp = pendingActions[i].phase {
                pendingActions[i].phase = .unknownOutcome
                pendingActions[i].phaseEpoch = epoch
            }
        }
        resetLoading()
    }

    /// Reads the whole state again, in a new epoch. Its answer is kept only in that epoch.
    func beginSync(_ reason: ResyncReason?) {
        guard let c = connection else { return }
        epoch += 1
        let e = epoch
        if let reason {
            setConnection(.resyncing(reason: reason))
        } else {
            setConnection(projection == nil ? .syncing : .resyncing(reason: .reconnected))
        }
        bufferedFollow = []
        resetLoading()
        let client = c.client
        track { [weak self] in
            let result = await OffMain.run { () throws(SiloError) -> SiloProjection in try client.snapshot() }
            self?.snapshotReturned(result, epoch: e, connection: c.id)
        }
    }

    private func snapshotReturned(_ result: Result<SiloProjection, SiloError>, epoch e: UInt64, connection id: UInt64) {
        guard e == epoch, connection?.id == id else { return }
        switch result {
        case .success(let snapshot):
            commitSnapshot(ClientProjection(snapshot), epoch: e)
        case .failure(let error):
            // The connection is broken or the answer unreadable: start again from a new one.
            // An evicted session or a connection that dropped connects again at once.
            session.restartConnection(immediately: Self.endsConnection(error))
        }
    }

    private func commitSnapshot(_ snapshot: ClientProjection, epoch e: UInt64) {
        if projection?.history != snapshot.history { wipeHistory() }
        show(snapshot)
        setConnection(.live)
        let stillRunning = Set(snapshot.operations.map(\.id))
        for action in pendingActions {
            switch action.phase {
            case .sending:
                break
            case .unknownOutcome:
                if action.phaseEpoch < e { removePending(action.id) }
            case .waitingOp(let op):
                if !stillRunning.contains(op) { resolveFinished(action.id, outcome: completedOpsInHistory[op]) }
            }
        }
        let buffered = bufferedFollow
        bufferedFollow = []
        for result in buffered where result.historyHex == snapshot.history {
            applyFollow(result)
            guard connectionState.isLive else { break }
        }
        projectionChanged()
    }

    /// What depends on the projection: names, tabs, navigation, History.
    private func projectionChanged() {
        guard let p = projection else { return }
        for c in p.computers { observedComputerNames[c.id] = c.name }
        syncPeerTabs()
        let present = Set(p.computers.map(\.id))
        if case .computer(let id) = activeView, !present.contains(id) { activeView = .overview }
        rebuildHistory()
    }

    /// A new history: nothing read in the old one holds in it.
    private func wipeHistory() {
        checkpointsByComputer = [:]
        recordsByComputer = [:]
        recordVerifyByComputer = [:]
        recordHeadByComputer = [:]
        hostsByComputer = [:]
        sshInfoByComputer = [:]
        receiptsByComputer = [:]
        receiptDetailCache.removeAll()
        diffCache.removeAll()
        completedOpsInHistory = [:]
        observedComputerNames = [:]
        historyEntries = []
        pendingActions = []
        liveEvents = []
        recordHistoryItems = HistoryBuilder.recordItems([])
        engineStatus = .idle
        scopeByComputer = [:]
        lensByComputer = [:]
        historyFilter = nil
    }

    /// A read whose answer will be dropped no longer shows as loading.
    private func resetLoading() {
        func idle<V>(_ s: LoadState<V>) -> LoadState<V> { s.isLoading ? .idle : s }
        engineStatus = idle(engineStatus)
        checkpointsByComputer = checkpointsByComputer.mapValues(idle)
        recordsByComputer = recordsByComputer.mapValues(idle)
        recordVerifyByComputer = recordVerifyByComputer.mapValues(idle)
        recordHeadByComputer = recordHeadByComputer.mapValues(idle)
        hostsByComputer = hostsByComputer.mapValues(idle)
        sshInfoByComputer = sshInfoByComputer.mapValues(idle)
        receiptsByComputer = receiptsByComputer.mapValues(idle)
        receiptDetailCache.mapValues(idle)
        diffCache.mapValues(idle)
    }

    // -----------------------------------------------------------------------------------------
    // Follow
    // -----------------------------------------------------------------------------------------

    private func applyFollow(_ r: FollowResult) {
        guard let p = projection else { return }
        if r.historyHex != p.history {
            beginSync(.historyMismatch)
            return
        }
        switch r.kind {
        case .resync:
            beginSync(.followResync)
        case .none:
            if r.seq > p.seq { beginSync(.gap) }
        case .events:
            // Events the whole state already holds are skipped. The state is read between
            // inputs, so what is left starts an input.
            let fresh = r.events.filter { $0.seq > p.seq }
            guard !fresh.isEmpty else {
                if r.seq > p.seq { beginSync(.gap) }
                return
            }
            let next: ClientProjection
            do {
                next = try SiloProjectionReducer.apply(fresh, to: p)
            } catch {
                beginSync(.gap)
                return
            }
            guard next.seq == r.seq else {
                beginSync(.gap)
                return
            }
            show(next)
            liveEvents.append(contentsOf: fresh)
            if liveEvents.count > Self.liveEventsCapacity {
                liveEvents.removeFirst(liveEvents.count - Self.liveEventsCapacity)
            }
            for record in fresh {
                if case .operationFinished(let op, let outcome) = record.event {
                    completedOpsInHistory[op] = outcome
                    if let action = pendingActions.first(where: { $0.phase == .waitingOp(op) }) {
                        resolveFinished(action.id, outcome: outcome)
                    }
                }
            }
            projectionChanged()
        }
    }

    // -----------------------------------------------------------------------------------------
    // Actions
    // -----------------------------------------------------------------------------------------

    /// Sends `action` to the engine and returns once the engine answered the call, with the
    /// pending action's id (nil when it was not sent). The shown state does not change here:
    /// the action is pending until the engine's events or a whole state read show its end.
    @discardableResult
    public func perform(_ action: UserAction) async -> UInt64? {
        guard connectionState.isLive, let c = connection, let p = projection else {
            action.discard()
            toasts.push(.warning, UserText.notConnectedForAction)
            return nil
        }
        let id = nextActionId
        nextActionId += 1
        let requestEpoch = epoch
        let history = p.history
        pendingActions.append(PendingAction(id: id, summary: action.summary, phase: .sending, phaseEpoch: epoch))
        let client = c.client
        let result = await OffMain.run { () throws(SiloError) -> SiloAcceptedResult in try action.call(on: client) }
        callReturned(id, result, requestEpoch: requestEpoch, history: history)
        return id
    }

    private func callReturned(
        _ id: UInt64, _ result: Result<SiloAcceptedResult, SiloError>, requestEpoch: UInt64, history: String
    ) {
        // Gone: the history changed while the call was on its way, and nothing of the old one
        // is shown.
        guard let index = pendingActions.firstIndex(where: { $0.id == id }) else { return }
        switch result {
        case .success(let accepted):
            if let details = accepted.secretDetails, let placeholder = details.placeholder, let name = details.secretName {
                toasts.push(
                    .success, UserText.secretAdded(name: name),
                    detail: ToastItem.CopyableDetail(title: "Placeholder", text: placeholder))
            }
            guard let op = accepted.op, !accepted.isUnchanged else {
                removePending(id)
                return
            }
            if let outcome = completedOpsInHistory[op] {
                // `follow` delivered the end before the call returned.
                resolveFinished(id, outcome: outcome)
            } else if epoch != requestEpoch || !connectionState.isLive || projection?.history != history {
                // A whole state read since then shows where it stands.
                removePending(id)
            } else {
                pendingActions[index].phase = .waitingOp(op)
                pendingActions[index].phaseEpoch = epoch
            }
        case .failure(let error) where Self.outcomeIsUnknown(error):
            pendingActions[index].phase = .unknownOutcome
            pendingActions[index].phaseEpoch = epoch
            toasts.push(.warning, UserText.outcomeUnknown(error))
            if Self.endsConnection(error) {
                session.restartConnection(immediately: true)
            } else if connectionState.isLive {
                beginSync(.outcomeUnknown)
            }
        case .failure(let error):
            // Refused: the engine changed nothing.
            removePending(id)
            toasts.push(.error, error.userMessage)
        }
    }

    private func resolveFinished(_ id: UInt64, outcome: OperationOutcome?) {
        removePending(id)
        if case .failed(let code) = outcome {
            toasts.push(.error, UserText.operationFailed(code))
        }
    }

    private func removePending(_ id: UInt64) {
        pendingActions.removeAll { $0.id == id }
    }

    /// The call may or may not have reached the engine.
    static func outcomeIsUnknown(_ error: SiloError) -> Bool {
        switch error {
        case .decodingFailed, .unsupportedVersion: true
        case .failed(let code, _):
            switch code {
            case .outcomeUnknown, .engineUnreachable, .sessionEvicted, .handleClosed, .invalidHandle,
                 .protocolViolation:
                true
            default: false
            }
        }
    }

    /// The connection cannot be used again.
    static func endsConnection(_ error: SiloError) -> Bool {
        switch error.code {
        case .engineUnreachable, .sessionEvicted, .handleClosed, .invalidHandle: true
        default: false
        }
    }

    public func dismissToast(_ id: UInt64) {
        toasts.dismiss(id)
    }

    // -----------------------------------------------------------------------------------------
    // Reads
    // -----------------------------------------------------------------------------------------

    /// Runs one read off the main actor. `begin` runs only if the read starts, `commit` only if
    /// its answer still belongs to the shown state. Returns whether it was kept.
    @discardableResult
    func auxRead<T: Sendable>(
        _ body: @escaping @Sendable (any SiloClientProtocol) throws(SiloError) -> T,
        begin: () -> Void,
        commit: (Result<T, SiloError>) -> Void
    ) async -> Bool {
        guard connectionState.isLive, let c = connection, let history = projection?.history else { return false }
        let requestEpoch = epoch
        begin()
        let client = c.client
        let result = await OffMain.run { () throws(SiloError) -> T in try body(client) }
        guard epoch == requestEpoch, projection?.history == history, connectionState.isLive else { return false }
        commit(result)
        return true
    }

    @discardableResult
    public func loadEngineStatus() async -> Bool {
        await auxRead({ client throws(SiloError) in try client.engineStatus() },
                      begin: { engineStatus = .loading }, commit: { engineStatus = LoadState($0) })
    }

    @discardableResult
    public func loadCheckpoints(computer c: UInt64) async -> Bool {
        await auxRead({ client throws(SiloError) in try client.checkpointsList(computer: c) },
                      begin: { checkpointsByComputer[c] = .loading },
                      commit: { checkpointsByComputer[c] = LoadState($0) })
    }

    /// Reads a computer's record: the lines after the last one held, or all of it when `full`
    /// or when none is held.
    @discardableResult
    public func loadRecords(computer c: UInt64, full: Bool = false) async -> Bool {
        let held = full ? nil : recordsByComputer[c]?.value
        let query = RecordQuery(computer: c, sinceNs: held?.lastTimeNs)
        let kept = await auxRead(
            { client throws(SiloError) in try client.recordQuery(query) },
            begin: { if held == nil { recordsByComputer[c] = .loading } },
            commit: { result in
                switch result {
                case .success(let lines):
                    var log = held == nil ? RecordLog() : (recordsByComputer[c]?.value ?? RecordLog())
                    log.merge(lines)
                    recordsByComputer[c] = .loaded(log)
                case .failure(let error):
                    recordsByComputer[c] = LoadState(.failure(error))
                }
            })
        if kept {
            recordHistoryItems = HistoryBuilder.recordItems(recordsByComputer.values.flatMap { $0.value?.lines ?? [] })
            rebuildHistory()
        }
        return kept
    }

    @discardableResult
    public func loadRecordHead(computer c: UInt64) async -> Bool {
        await auxRead({ client throws(SiloError) in try client.recordHead(computer: c) },
                      begin: { recordHeadByComputer[c] = .loading },
                      commit: { recordHeadByComputer[c] = LoadState($0) })
    }

    @discardableResult
    public func verifyRecord(computer c: UInt64) async -> Bool {
        await auxRead({ client throws(SiloError) in try client.recordVerify(computer: c) },
                      begin: { recordVerifyByComputer[c] = .loading },
                      commit: { recordVerifyByComputer[c] = LoadState($0) })
    }

    @discardableResult
    public func loadHosts(computer c: UInt64) async -> Bool {
        await auxRead({ client throws(SiloError) in try client.networkListHosts(computer: c) },
                      begin: { hostsByComputer[c] = .loading },
                      commit: { hostsByComputer[c] = LoadState($0) })
    }

    @discardableResult
    public func loadSshInfo(computer c: UInt64) async -> Bool {
        await auxRead({ client throws(SiloError) in try client.computersSshInfo(computer: c) },
                      begin: { sshInfoByComputer[c] = .loading },
                      commit: { sshInfoByComputer[c] = LoadState($0) })
    }

    @discardableResult
    public func loadReceipts(computer c: UInt64, sinceNs: Int64? = nil, untilNs: Int64? = nil) async -> Bool {
        await auxRead({ client throws(SiloError) in try client.receiptsList(computer: c, sinceNs: sinceNs, untilNs: untilNs) },
                      begin: { receiptsByComputer[c] = .loading },
                      commit: { receiptsByComputer[c] = LoadState($0) })
    }

    @discardableResult
    public func loadReceipt(_ key: ReceiptKey) async -> Bool {
        await auxRead(
            { client throws(SiloError) in
                switch key {
                case .receipt(let id): try client.receiptsGet(receipt: id)
                case .between(let c, let from, let to): try client.receiptsGetBetween(computer: c, from: from, to: to)
                }
            },
            begin: { receiptDetailCache.set(key, .loading) },
            commit: { receiptDetailCache.set(key, LoadState($0)) })
    }

    @discardableResult
    public func loadDiff(_ key: DiffKey) async -> Bool {
        await auxRead({ client throws(SiloError) in try client.checkpointsDiff(computer: key.computer, from: key.from, to: key.to) },
                      begin: { diffCache.set(key, .loading) },
                      commit: { diffCache.set(key, LoadState($0)) })
    }

    /// A receipt as the app shows it, once read.
    public func receiptPresentation(_ key: ReceiptKey) -> ReceiptPresentation? {
        receiptDetailCache.peek(key)?.value.map(ReceiptPresentation.init(detail:))
    }

    /// Exports a receipt. With `destPath`, the engine writes it there: the folder's links are
    /// resolved first, since the engine writes through no symbolic link (`/tmp` is one on macOS).
    public func exportReceipt(
        _ receipt: UInt64, format: ExportFormat, includeRecord: Bool = true, includeDiffs: Bool = true,
        destPath: String? = nil
    ) async -> Result<ExportOutput, SiloError> {
        guard let c = connection else { return .failure(.failed(.engineUnreachable, message: "not connected")) }
        let client = c.client
        let path = destPath.map(Self.resolvingParentLinks)
        let result = await OffMain.run { () throws(SiloError) -> ExportOutput in
            try client.receiptsExport(
                receipt: receipt, format: format, includeRecord: includeRecord, includeDiffs: includeDiffs, destPath: path)
        }
        switch result {
        case .success(.written): toasts.push(.success, UserText.exportWritten)
        case .success(.inlineText): break
        case .failure(let error): toasts.push(.error, error.userMessage)
        }
        return result
    }

    /// `path` with its folder's symbolic links resolved; the last part is kept as given.
    /// `realpath` is used, not `URL.resolvingSymlinksInPath`, which takes `/private` back off
    /// `/private/tmp` and so leaves the link `/tmp` in place. A folder that does not exist is
    /// kept as given, and the engine refuses it.
    nonisolated static func resolvingParentLinks(_ path: String) -> String {
        let url = URL(fileURLWithPath: path)
        let folder = url.deletingLastPathComponent().path
        guard let resolved = realpath(folder, nil) else { return url.path }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
            .appendingPathComponent(url.lastPathComponent).path
    }

    // -----------------------------------------------------------------------------------------
    // History
    // -----------------------------------------------------------------------------------------

    private func rebuildHistory() {
        historyEntries = HistoryBuilder.build(
            recordItems: recordHistoryItems, liveEvents: liveEvents, projection: projection, names: observedComputerNames)
    }

    /// History as shown: every entry, or one computer's when `historyFilter` is set.
    public var visibleHistory: [HistoryEntry] {
        guard let filter = historyFilter else { return historyEntries }
        return historyEntries.filter { $0.computer == filter }
    }

    // -----------------------------------------------------------------------------------------
    // Navigation
    // -----------------------------------------------------------------------------------------

    public func openComputer(_ id: UInt64) {
        guard projection?.computer(id) != nil else { return }
        scopeByComputer[id] = .live
        activeView = .computer(id)
    }

    /// Opens a computer scoped to a receipt.
    public func openReceipt(computer id: UInt64, span: ReceiptSpan) {
        guard projection?.computer(id) != nil else { return }
        scopeByComputer[id] = .receipt(span)
        activeView = .computer(id)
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

    /// The computer a fork was made from: the one whose checkpoints, as read, hold the fork's
    /// parent checkpoint. nil when that is not read or not known.
    public func parentComputerId(for row: ComputerRow) -> UInt64? {
        parentComputerId(for: ClientProjection.Computer(row))
    }

    public func parentComputerId(for computer: ClientProjection.Computer) -> UInt64? {
        guard let parent = computer.parentCheckpoint else { return nil }
        for (id, state) in checkpointsByComputer where id != computer.id {
            if state.value?.contains(where: { $0.id == parent }) ?? false { return id }
        }
        return nil
    }

    // -----------------------------------------------------------------------------------------
    // Tabs
    // -----------------------------------------------------------------------------------------

    private func syncPeerTabs() {
        guard let p = projection else { return }
        let ids = p.computers.map(\.id)
        let present = Set(ids)
        var order = peerTabOrder.filter { present.contains($0) }
        var seen = Set(order)
        for id in ids where seen.insert(id).inserted { order.append(id) }
        setPeerTabOrder(order)
    }

    private func setPeerTabOrder(_ order: [UInt64]) {
        guard order != peerTabOrder else { return }
        peerTabOrder = order
        defaults?.set(order.map { NSNumber(value: $0) }, forKey: peerTabOrderKey)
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
    public func sessionConnected(_ connection: EngineConnection) {
        self.connection = connection
        epoch += 1
        let reason: ResyncReason? = projection == nil
            ? nil : (lastDisconnectError?.code == .sessionEvicted ? .sessionEvicted : .reconnected)
        beginSync(reason)
    }

    public func sessionFollowed(_ result: FollowResult, connection id: UInt64) {
        guard connection?.id == id else { return }
        switch connectionState {
        case .live:
            applyFollow(result)
        case .syncing, .resyncing:
            if bufferedFollow.count < Self.bufferedFollowCapacity { bufferedFollow.append(result) }
        case .disconnected:
            break
        }
    }

    public func sessionDisconnected(_ error: SiloError?) {
        markDisconnected(error)
    }
}
