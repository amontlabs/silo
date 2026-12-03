import Foundation
import SiloClient

@testable import SiloAppCore

/// The state a `FakeEngine` keeps, with rows it can change.
struct FakeState: Hashable, Sendable {
    var history: String
    var seq: UInt64
    var computers: [Computer] = []
    var secrets: [Secret] = []
    var attachments: [AttachmentRow] = []
    var links: [LinkRow] = []
    var ports: [Port] = []
    var operations: [Operation] = []

    struct Computer: Hashable, Sendable {
        var id: UInt64
        var name: String
        var state: ComputerState
        var networkMode: NetworkMode
        var lastCheckpoint: UInt64? = nil
        var parentComputer: UInt64? = nil
        var parentCheckpoint: UInt64? = nil
        var op: UInt64? = nil
        var hosts: [String] = []
    }

    struct Secret: Hashable, Sendable {
        var id: UInt64
        var name: String
        var hosts: [String]
    }

    struct Port: Hashable, Sendable {
        var id: UInt64
        var computer: UInt64
        var guestPort: UInt16
        var hostPort: UInt16
        var kind: PortKind
        var state: PortState
    }

    struct Operation: Hashable, Sendable {
        var id: UInt64
        var computer: UInt64?
        var kind: OperationKind
    }
}

/// An engine in memory, for the store's tests, with a client library in front of it as
/// `libsilo_client` is: each client's follower holds its own view of the state, which `follow`
/// moves on into a new history and `snapshot` hands out. Every other call and read of a client
/// is pinned to the history it was opened in (`client.zig`): once the engine has another, the
/// client latches, and each fails with `history_changed`, or `outcome_unknown` for one already
/// sent, until the client is closed. Every fault of the protocol model is a method: `crash`,
/// `restart`, `rebuild`, ring eviction, `evictSessions`, calls whose outcome is unknown, calls
/// that answer only after the store showed their end, held follows, actions and reads, followers
/// that lag, and changes made by another client.
final class FakeEngine: @unchecked Sendable {
    struct Checkpoint {
        let id: UInt64
        let parent: UInt64?
        let createdAtNs: Int64
    }

    struct Running {
        let kind: OperationKind
        let computer: UInt64?
        /// Changes the state and returns the events of the operation's end.
        let finish: (FakeEngine, OperationOutcome) -> [(SiloEventKind, [String: Any])]
    }

    let cond = NSCondition()

    // The engine's state. Guarded by `cond`.
    private(set) var generation: UInt64 = 1
    var state: FakeState
    private(set) var up = true
    /// Every whole state of every history, by "history:seq": what the app may show.
    private(set) var states: [String: FakeState] = [:]
    /// Each mutating call carried out for a client: the history the client was opened in, and
    /// the one it was carried out in (`NoCrossHistoryMutation`: always the same).
    private(set) var carriedOut: [(opened: String, engine: String)] = []

    /// The calls carried out in another history than the one their client was opened in.
    var crossHistoryCalls: Int { locked { carriedOut.filter { $0.opened != $0.engine }.count } }
    private var ring: [EventRecord] = []
    var ringCapacity = 4_096
    /// The JSON of each event of this history, by seq, for the record.
    private var eventData: [UInt64: (kind: SiloEventKind, data: [String: Any])] = [:]
    private var clients: [FakeClient] = []
    private var nextId: UInt64 = 1
    private(set) var running: [UInt64: Running] = [:]
    private(set) var checkpoints: [UInt64: [Checkpoint]] = [:]
    /// Extra record lines injected by tests, keyed by computer id.
    var extraRecordLines: [UInt64: [RecordLine]] = [:]
    /// The seqs of the lines each record read handed out, in order, by the read's key.
    var recordAnswers: [String: [[UInt64]]] = [:]
    private var callNumber: UInt64 = 0
    private var clock: Int64 = 1_764_000_000_000_000_000

    // Faults, armed by the tests. Guarded by `cond`.
    /// The next mutating call is carried out, but the caller gets `outcome_unknown`.
    var armOutcomeUnknown = false
    /// The next mutating call that starts an operation finishes it at once, and answers only
    /// once `follow` delivered the end to the caller.
    var armFollowBeatsAccepted = false
    /// Reads of `checkpoints_list`, `record_head`, `engine_status` and exports answer what they
    /// read, but only once `releaseReads()` is called. A client's first `engine_status`, the
    /// session's own check when it connects, is never held.
    var holdReads = false
    /// Reads of a computer's record answer what they read, but only once `releaseReads()` is
    /// called.
    var holdRecordReads = false
    private var readsReleased = 0
    /// `follow` hands out nothing while set: the follower lags while calls go ahead.
    var holdFollow = false
    /// The client's mutating calls wait, once carried out, until `releaseActions()`: their
    /// answer has not come back yet. Closing the client wakes such a call, which then fails
    /// with `outcome_unknown`, as `silo_client_close` does to a call already sent.
    var holdActions = false
    /// Held calls already have their answer, and only the thread that carries it back is late:
    /// closing the client does not change it, and it comes at `releaseActions()`.
    var lateAnswers = false
    private var actionsReleased = 0
    /// How many mutating calls are waiting.
    private(set) var actionsWaiting = 0
    /// How many mutating call attempts entered `mutate`, counted before the handle is checked
    /// (including attempts refused with `handle_closed` or `history_changed`).
    private(set) var clientCalls = 0
    /// The most whole inputs one `follow` hands out: a follower may take several to catch up.
    var inputsPerFollow = Int.max
    /// The last event of this history the store showed, as `Harness` tells it.
    private var shownSeq: UInt64 = 0
    /// Reads of the engine's own record fail.
    var failEngineRecord = false
    /// `checkpoints_list` answers with text the client cannot decode.
    var unreadableCheckpoints = false
    /// The record line of the event of this number does not decode: a read of a computer's
    /// record hands it out as text the client cannot read, between the lines around it.
    var unreadableRecordLineAt: UInt64?
    /// The same, in the engine's own record.
    var unreadableEngineRecordLineAt: UInt64?
    /// Reads of every computer's own record fail.
    var failComputerRecords = false
    /// A record read page by page hands out this many lines a page; nil is one page.
    var recordPageLines: Int?
    /// A record read page by page fails after handing out this many pages.
    var failRecordAfterPages: Int?
    /// How many pages each record read page by page handed out, in order.
    var recordPagesServed: [Int] = []
    /// Operations end as soon as they start.
    var autoFinish = false
    /// A planted fault: the library before pinning, which registered a client again in a
    /// rebuilt engine's new history and carried on there.
    var unpinned = false
    /// The outcome operations end with when `autoFinish` is on.
    var autoOutcome: OperationOutcome = .done
    /// Every read a client made, in order: which client, what it read, and, for a record, from
    /// when (nil: the whole record).
    private(set) var readLog: [ReadCall] = []
    /// While set, each read waits once it read its answer, until the test releases it by its
    /// id (`gatedReads`, `releaseRead`), in any order. Closing its client wakes it.
    var gateReads = false
    private(set) var gatedReads: [GatedRead] = []
    private var releasedReads: Set<UInt64> = []
    private var nextGateId: UInt64 = 1
    /// The next read of each key fails with its error, once, after any gate.
    var failNextRead: [String: SiloError] = [:]
    /// The next `follow` of any client fails with this error, once, leaving the client open.
    var failNextFollow: SiloError?
    /// The next close of a client waits, before the client is closed, until `releaseClose()`.
    var holdNextClose = false
    private var closesReleased = 0
    /// How many closes are held.
    private(set) var closesWaiting = 0
    /// How many closes wait for another close of the same client to finish.
    private(set) var closesQueued = 0
    /// How many clients were opened.
    private(set) var connects = 0
    /// The value each `secrets.add` of a client was handed, in order; nil for one already wiped.
    private(set) var secretValuesReceived: [String?] = []
    /// Every call of a client that reached the engine, in order: a read's key, or "action".
    private(set) var callOrder: [String] = []

    /// One read a client made.
    struct ReadCall: Hashable {
        let session: UInt64
        let key: String
        /// For a record read: the line it goes on after, nil for the whole record.
        let afterSeq: UInt64??
    }

    /// The key of a client's first `engine_status`, the session's own check when it connects.
    static let connectStatus = "connect-status"

    /// One read waiting at the gate.
    struct GatedRead: Hashable {
        let id: UInt64
        let session: UInt64
        let key: String
    }

    init() {
        state = FakeState(history: Wire.historyHex(1), seq: 0)
        states[key(state)] = state
    }

    private func key(_ p: FakeState) -> String { "\(p.history):\(p.seq)" }

    func id() -> UInt64 {
        defer { nextId += 1 }
        return nextId
    }

    func locked<T>(_ body: () throws -> T) rethrows -> T {
        cond.lock()
        defer { cond.unlock() }
        return try body()
    }

    // -----------------------------------------------------------------------------------------
    // Events
    // -----------------------------------------------------------------------------------------

    /// Appends one input's events. Called with `cond` held, after the state was changed.
    func input(_ events: [(SiloEventKind, [String: Any])]) {
        guard !events.isEmpty else { return }
        for (i, (kind, data)) in events.enumerated() {
            state.seq += 1
            let record = Wire.record(state.seq, ends: i == events.count - 1, kind, data)
            ring.append(record)
            eventData[state.seq] = (kind, data)
        }
        if ring.count > ringCapacity { ring.removeFirst(ring.count - ringCapacity) }
        states[key(state)] = state
        cond.broadcast()
    }

    var currentState: FakeState { locked { state } }
    var history: String { locked { state.history } }

    /// Whether the engine had `p`, whole, at its history and event number.
    func hadState(_ p: SiloProjection) -> Bool {
        locked { states["\(p.history):\(p.seq)"].map(Wire.projection) == p }
    }

    var currentProjection: SiloProjection { Wire.projection(currentState) }

    /// The store showed `p`.
    func noteShown(_ p: SiloProjection) {
        locked {
            if p.history == state.history { shownSeq = max(shownSeq, p.seq) }
            cond.broadcast()
        }
    }

    // -----------------------------------------------------------------------------------------
    // Faults of the whole engine
    // -----------------------------------------------------------------------------------------

    /// The engine stops: every connection is closed and connecting fails until `restart`.
    func crash() {
        locked {
            up = false
            for c in clients { c.closed = true }
            clients = []
            cond.broadcast()
        }
    }

    /// The engine comes back with the same history and state.
    func restart() {
        locked {
            up = true
            cond.broadcast()
        }
    }

    /// The engine comes back with a new history: same computers with the same numbers, events
    /// numbered again. Running operations are lost, as a rebuilt engine forgets them. Open
    /// clients stay open, as the library's do: their followers say `resync` when they next
    /// follow, and their calls and reads fail with `history_changed`.
    func rebuild() {
        locked {
            up = true
            generation += 1
            running = [:]
            ring = []
            eventData = [:]
            shownSeq = 0
            var next = state
            next.history = Wire.historyHex(generation)
            next.seq = 1
            next.operations = []
            for i in next.computers.indices { next.computers[i].op = nil }
            state = next
            checkpoints = [:]
            states[key(state)] = state
            cond.broadcast()
        }
    }

    /// The engine closes every session: their next `follow` fails with `session_evicted`.
    func evictSessions() {
        locked {
            var events: [(SiloEventKind, [String: Any])] = []
            for c in clients {
                c.evicted = true
                events.append((.sessionEvicted, ["session": c.session]))
            }
            clients = []
            input(events)
        }
    }

    /// Blocks until `n` mutating calls of clients came to the engine, for at most `seconds`, and
    /// returns once the last of them has returned or is held: a call holds the engine's lock from
    /// when it is counted until then. A test on the main actor that calls it holds the store
    /// still meanwhile. False when they did not come.
    func waitForClientCalls(_ n: Int, seconds: Double = 5) -> Bool {
        locked {
            let deadline = Date().addingTimeInterval(seconds)
            while clientCalls < n {
                if !cond.wait(until: deadline) { return clientCalls >= n }
            }
            return true
        }
    }

    func releaseReads() {
        locked {
            readsReleased += 1
            cond.broadcast()
        }
    }

    func releaseActions() {
        locked {
            actionsReleased += 1
            cond.broadcast()
        }
    }

    func releaseClose() {
        locked {
            closesReleased += 1
            cond.broadcast()
        }
    }

    func releaseFollow() {
        locked {
            holdFollow = false
            cond.broadcast()
        }
    }

    // -----------------------------------------------------------------------------------------
    // Connections
    // -----------------------------------------------------------------------------------------

    func connect() throws(SiloError) -> any SiloClientProtocol {
        cond.lock()
        defer { cond.unlock() }
        guard up else { throw .failed(.engineUnreachable, message: "engine_unreachable") }
        let client = FakeClient(engine: self, session: id(), history: state.history)
        connects += 1
        clients.append(client)
        input([(.sessionRegistered, ["session": client.session])])
        // Opening fills the follower with the whole state.
        client.cursorHistory = state.history
        client.cursorSeq = state.seq
        return client
    }

    var openClients: Int { locked { clients.filter { !$0.closed }.count } }

    /// Closes `client` once. A close while another of the same client runs waits for it, as
    /// `SiloClientHandle.close()` does.
    func close(_ client: FakeClient) {
        locked {
            if client.closing {
                closesQueued += 1
                cond.broadcast()
                while client.closing { cond.wait() }
                closesQueued -= 1
                return
            }
            if client.closed {
                // Closed already, by a close or by eviction: nothing to wait for.
                clients.removeAll { $0 === client }
                return
            }
            client.closing = true
            defer { client.closing = false }
            if holdNextClose {
                holdNextClose = false
                let ticket = closesReleased
                closesWaiting += 1
                cond.broadcast()
                let deadline = Date().addingTimeInterval(5)
                while closesReleased == ticket, cond.wait(until: deadline) {}
                closesWaiting -= 1
            }
            client.closed = true
            clients.removeAll { $0 === client }
            cond.broadcast()
        }
    }

    private func check(_ client: FakeClient) throws(SiloError) {
        if client.closed { throw .failed(.handleClosed, message: "handle_closed") }
        if client.evicted {
            client.closed = true
            throw .failed(.sessionEvicted, message: "session_evicted")
        }
        guard up else { throw .failed(.engineUnreachable, message: "engine_unreachable") }
    }

    /// A call or read of `client`, other than `follow` and `snapshot`, is carried out only in
    /// the history the client was opened in. Once the engine has another, the client latches:
    /// this and every later one fails with `history_changed`. Called with `cond` held.
    private func checkPinned(_ client: FakeClient) throws(SiloError) {
        try check(client)
        if unpinned {
            client.sessionHistory = state.history
            return
        }
        if client.historyChanged || client.sessionHistory != state.history {
            client.historyChanged = true
            throw .failed(.historyChanged, message: "history_changed")
        }
    }

    /// A call already sent finds, once it waited, that the engine was rebuilt under it: its
    /// answer is lost with the old engine, and the client latches. Called with `cond` held.
    private func lostToRebuild(_ client: FakeClient) -> Bool {
        guard client.sessionHistory != state.history else { return false }
        if unpinned {
            client.sessionHistory = state.history
        } else {
            client.historyChanged = true
        }
        return true
    }

    /// The follower's view: never ahead of what `follow` reached.
    func snapshot(_ client: FakeClient) throws(SiloError) -> SiloProjection {
        cond.lock()
        defer { cond.unlock() }
        try check(client)
        guard let view = states["\(client.cursorHistory):\(client.cursorSeq)"] else {
            throw .failed(.protocolViolation, message: "no view")
        }
        return Wire.projection(view)
    }

    func follow(_ client: FakeClient, timeoutMs: Int32) throws(SiloError) -> FollowResult {
        cond.lock()
        defer { cond.unlock() }
        let deadline = Date().addingTimeInterval(Double(max(timeoutMs, 0)) / 1000)
        while true {
            try check(client)
            if let failure = failNextFollow {
                failNextFollow = nil
                throw failure
            }
            if holdFollow {
                if !cond.wait(until: deadline) {
                    return .none(at: FollowPosition(history: Wire.historyId(client.cursorHistory), seq: client.cursorSeq))
                }
                continue
            }
            let oldest = ring.first?.seq ?? (state.seq + 1)
            if client.cursorHistory != state.history || (client.cursorSeq + 1 < oldest && client.cursorSeq < state.seq) {
                client.cursorHistory = state.history
                client.cursorSeq = state.seq
                return .resync(at: FollowPosition(history: Wire.historyId(state.history), seq: state.seq))
            }
            if state.seq > client.cursorSeq {
                var events: [EventRecord] = []
                var inputs = 0
                for record in ring where record.seq > client.cursorSeq {
                    events.append(record)
                    if record.endsInput {
                        inputs += 1
                        if inputs >= inputsPerFollow { break }
                    }
                }
                let last = events.last?.seq ?? state.seq
                client.cursorSeq = last
                cond.broadcast()
                let at = FollowPosition(history: Wire.historyId(state.history), seq: last)
                guard let batch = EventBatch(events) else { return .none(at: at) }
                return .events(at: at, batch)
            }
            if !cond.wait(until: deadline) {
                return .none(at: FollowPosition(history: Wire.historyId(client.cursorHistory), seq: client.cursorSeq))
            }
        }
    }

    // -----------------------------------------------------------------------------------------
    // Calls
    // -----------------------------------------------------------------------------------------

    private func refuse(_ client: FakeClient?, _ code: SiloErrorCode) -> SiloError {
        callNumber += 1
        if let client {
            input([(.callRefused, ["session": client.session, "number": callNumber, "code": code.engineName ?? ""])])
        }
        return .failed(code, message: code.engineName ?? "")
    }

    /// Carries out a mutating call for `client` (nil: another client, such as `silo`).
    func mutate(
        _ client: FakeClient?, _ body: (FakeEngine) throws(SiloError) -> SiloAcceptedResult
    ) throws(SiloError) -> SiloAcceptedResult {
        cond.lock()
        defer { cond.unlock() }
        if let client {
            clientCalls += 1
            callOrder.append("action")
            cond.broadcast()
            // Never carried out in a history the client was not opened in.
            try checkPinned(client)
        } else if !up {
            throw .failed(.engineUnreachable, message: "")
        }
        let lost = client != nil && armOutcomeUnknown
        if client != nil { armOutcomeUnknown = false }
        let race = client != nil && armFollowBeatsAccepted
        if client != nil { armFollowBeatsAccepted = false }
        let accepted: SiloAcceptedResult
        do {
            accepted = try body(self)
        } catch {
            throw refuse(client, error.code ?? .invalidInput)
        }
        callNumber += 1
        if let client { carriedOut.append((client.openedHistory, state.history)) }
        if let op = accepted.op, autoFinish || race {
            finishLocked(op, outcome: autoOutcome)
        }
        if race, let client, accepted.op != nil {
            // Answer only once the store shows the operation's end, which `follow` delivered.
            let end = state.seq
            let history = state.history
            let deadline = Date().addingTimeInterval(5)
            while shownSeq < end, state.history == history, !client.closed, cond.wait(until: deadline) {}
            // Closed before its answer came, as `silo_client_close` cancels a call already sent.
            if client.closed { throw .failed(.outcomeUnknown, message: "outcome_unknown") }
            if lostToRebuild(client) { throw .failed(.outcomeUnknown, message: "outcome_unknown") }
        }
        if let client, holdActions {
            let ticket = actionsReleased
            actionsWaiting += 1
            cond.broadcast()
            let deadline = Date().addingTimeInterval(5)
            while holdActions, actionsReleased == ticket, lateAnswers || !client.closed, cond.wait(until: deadline) {}
            actionsWaiting -= 1
            // Closed before its answer came, as `silo_client_close` cancels a call already sent.
            if client.closed && !lateAnswers { throw .failed(.outcomeUnknown, message: "outcome_unknown") }
            // The engine was rebuilt while the call waited for its answer.
            if lostToRebuild(client) { throw .failed(.outcomeUnknown, message: "outcome_unknown") }
            // Armed while the call waited.
            if armOutcomeUnknown {
                armOutcomeUnknown = false
                throw .failed(.outcomeUnknown, message: "outcome_unknown")
            }
        }
        if lost { throw .failed(.outcomeUnknown, message: "outcome_unknown") }
        return accepted
    }

    /// Ends operation `op`, as its driver would.
    func finish(_ op: UInt64, outcome: OperationOutcome = .done) {
        locked { finishLocked(op, outcome: outcome) }
    }

    func finishAll(outcome: OperationOutcome = .done) {
        locked {
            for op in running.keys.sorted() { finishLocked(op, outcome: outcome) }
        }
    }

    var runningOps: [UInt64] { locked { running.keys.sorted() } }

    private func finishLocked(_ op: UInt64, outcome: OperationOutcome) {
        guard let r = running.removeValue(forKey: op) else { return }
        var events = r.finish(self, outcome)
        state.operations.removeAll { $0.id == op }
        if let c = r.computer, let i = state.computers.firstIndex(where: { $0.id == c }), state.computers[i].op == op {
            state.computers[i].op = nil
        }
        let outcomeJSON: [String: Any] = switch outcome {
        case .done: ["kind": "done"]
        case .failed(let code): ["kind": "failed", "data": code.engineName ?? ""]
        }
        events.append((.operationFinished, ["op": op, "outcome": outcomeJSON, "computer": Wire.null(r.computer)]))
        input(events)
    }

    /// Starts an operation: its row, and the computer it holds.
    private func start(
        _ kind: OperationKind, computer: UInt64?, holds: Bool, first: [(SiloEventKind, [String: Any])] = [],
        after: [(SiloEventKind, [String: Any])] = [],
        finish: @escaping (FakeEngine, OperationOutcome) -> [(SiloEventKind, [String: Any])]
    ) -> UInt64 {
        let op = id()
        state.operations.append(.init(id: op, computer: computer, kind: kind))
        if holds, let computer, let i = index(computer) { state.computers[i].op = op }
        running[op] = Running(kind: kind, computer: computer, finish: finish)
        let started: (SiloEventKind, [String: Any]) = (.operationStarted, [
            "op": op, "computer": Wire.null(computer), "kind": kind.rawValue, "holds_computer": holds,
        ])
        input(first + [started] + after)
        return op
    }

    func index(_ computer: UInt64) -> Int? {
        state.computers.firstIndex { $0.id == computer }
    }

    private func computer(_ c: UInt64) throws(SiloError) -> FakeState.Computer {
        guard let i = index(c) else { throw .failed(.unknownComputer, message: "") }
        return state.computers[i]
    }

    private func idle(_ c: UInt64) throws(SiloError) -> FakeState.Computer {
        let row = try computer(c)
        if row.op != nil { throw .failed(.operationUnderWay, message: "") }
        return row
    }

    private func setState(_ c: UInt64, _ s: ComputerState) -> (SiloEventKind, [String: Any]) {
        if let i = index(c) { state.computers[i].state = s }
        return (.computerState, ["computer": c, "state": s.rawValue])
    }

    private func tick() -> Int64 {
        clock += 1_000_000_000
        return clock
    }

    private func takeCheckpoint(_ c: UInt64) -> (SiloEventKind, [String: Any])? {
        guard let i = index(c) else { return nil }
        let cp = (generation << 32) | id()
        let parent = state.computers[i].lastCheckpoint ?? state.computers[i].parentCheckpoint
        state.computers[i].lastCheckpoint = cp
        checkpoints[c, default: []].append(Checkpoint(id: cp, parent: parent, createdAtNs: tick()))
        return (.computerCheckpoint, ["computer": c, "checkpoint": cp, "parent": Wire.null(parent), "taken": true, "label": NSNull()])
    }

    // The calls. Each changes the state, then hands out the events of that change.

    func setup(name: String, mode: NetworkMode) throws(SiloError) -> SiloAcceptedResult {
        guard !name.isEmpty else { throw .failed(.invalidInput, message: "") }
        let c = id()
        state.computers.append(.init(id: c, name: name, state: .settingUp, networkMode: mode))
        let added: (SiloEventKind, [String: Any]) = (.computerAdded, [
            "computer": c, "name": name, "state": "setting_up", "network_mode": mode.rawValue,
            "parent_computer": NSNull(), "parent_checkpoint": NSNull(), "op": NSNull(),
        ])
        let op = start(.setup, computer: c, holds: true, first: [added]) { e, outcome in
            if case .failed = outcome {
                return e.dropRows(c)
            }
            return [e.setState(c, .stopped)]
        }
        return SiloAcceptedResult(op: op, computer: c)
    }

    /// Removes a computer and the rows that belong to it, as a drop does.
    func dropRows(_ c: UInt64) -> [(SiloEventKind, [String: Any])] {
        state.computers.removeAll { $0.id == c }
        state.attachments.removeAll { $0.computer == c }
        state.links.removeAll { $0.computer == c }
        state.ports.removeAll { $0.computer == c }
        return [(.computerDropped, ["computer": c])]
    }

    func lifecycle(_ c: UInt64, _ kind: OperationKind) throws(SiloError) -> SiloAcceptedResult {
        let row = try idle(c)
        let (from, during, to): (ComputerState, ComputerState, ComputerState) = switch kind {
        case .start: (.stopped, .starting, .running)
        case .stop: (.running, .stopping, .stopped)
        case .pause: (.running, .pausing, .paused)
        case .resume: (.paused, .resuming, .running)
        default: (.stopped, .dropping, .stopped)
        }
        guard row.state == from else { throw .failed(.invalidState, message: "") }
        if kind == .drop {
            let op = start(.drop, computer: c, holds: true, after: [setState(c, .dropping)]) { e, outcome in
                if case .failed = outcome { return [e.setState(c, .stopped)] }
                return e.dropRows(c)
            }
            return SiloAcceptedResult(op: op, computer: c)
        }
        let op = start(kind, computer: c, holds: true, after: [setState(c, during)]) { e, outcome in
            if case .failed = outcome { return [e.setState(c, from)] }
            return [e.setState(c, to)]
        }
        return SiloAcceptedResult(op: op, computer: c)
    }

    func setMode(_ c: UInt64, _ mode: NetworkMode) throws(SiloError) -> SiloAcceptedResult {
        let row = try idle(c)
        if row.networkMode == mode { return SiloAcceptedResult() }
        let op = start(.setMode, computer: c, holds: false) { e, outcome in
            guard outcome == .done, let i = e.index(c) else { return [] }
            e.state.computers[i].networkMode = mode
            return [(.networkMode, ["computer": c, "mode": mode.rawValue])]
        }
        return SiloAcceptedResult(op: op, computer: c)
    }

    func allowHost(_ c: UInt64, _ host: String) throws(SiloError) -> SiloAcceptedResult {
        let row = try computer(c)
        guard host.contains(".") else { throw .failed(.invalidHost, message: "") }
        if row.hosts.contains(host) { return SiloAcceptedResult() }
        if running.values.contains(where: { $0.kind == .allowHost && $0.computer == c }) {
            throw .failed(.operationUnderWay, message: "")
        }
        let op = start(.allowHost, computer: c, holds: false) { e, outcome in
            guard outcome == .done, let i = e.index(c), !e.state.computers[i].hosts.contains(host) else { return [] }
            e.state.computers[i].hosts.append(host)
            return [(.hostAllowed, ["computer": c, "host": host])]
        }
        return SiloAcceptedResult(op: op, computer: c)
    }

    func revokeHost(_ c: UInt64, _ host: String) throws(SiloError) -> SiloAcceptedResult {
        let row = try computer(c)
        guard row.hosts.contains(host) else { return SiloAcceptedResult() }
        if running.values.contains(where: { ($0.kind == .revokeHost || $0.kind == .allowHost) && $0.computer == c }) {
            throw .failed(.operationUnderWay, message: "")
        }
        let op = start(.revokeHost, computer: c, holds: false) { e, outcome in
            guard outcome == .done, let i = e.index(c), let h = e.state.computers[i].hosts.firstIndex(of: host) else { return [] }
            e.state.computers[i].hosts.remove(at: h)
            return [(.hostRevoked, ["computer": c, "host": host])]
        }
        return SiloAcceptedResult(op: op, computer: c)
    }

    func addSecret(_ name: String, _ hosts: [String], _ value: SecretBytes) throws(SiloError) -> SiloAcceptedResult {
        defer { value.wipe() }
        secretValuesReceived.append(value.isWiped ? nil : value.withUnsafeBytes { String(decoding: $0, as: UTF8.self) })
        guard !hosts.isEmpty else { throw .failed(.emptyHosts, message: "") }
        guard !state.secrets.contains(where: { $0.name == name }) else { throw .failed(.duplicateSecretName, message: "") }
        let s = id()
        state.secrets.append(.init(id: s, name: name, hosts: hosts))
        input([(.secretAdded, ["secret": s, "name": name])] + hosts.map { (.secretHost, ["secret": s, "host": $0]) })
        let details = Wire.decode(SecretAcceptedDetails.self, [
            "v": 1, "op": NSNull(), "computer": NSNull(), "secret": s, "secret_name": name, "allowed_hosts": hosts,
            "placeholder": "silo-secret-\(s)",
        ] as [String: Any])
        return SiloAcceptedResult(secret: s, secretDetails: details)
    }

    func attach(_ s: UInt64, _ c: UInt64, _ env: String) throws(SiloError) -> SiloAcceptedResult {
        _ = try idle(c)
        guard state.secrets.contains(where: { $0.id == s }) else { throw .failed(.unknownSecret, message: "") }
        if state.attachments.contains(where: { $0.secret == s && $0.computer == c }) { return SiloAcceptedResult() }
        if running.values.contains(where: { $0.kind == .attachSecret || $0.kind == .detachSecret || $0.kind == .deleteSecret }) {
            throw .failed(.operationUnderWay, message: "")
        }
        let op = start(.attachSecret, computer: c, holds: false) { e, outcome in
            guard outcome == .done, e.index(c) != nil, e.state.secrets.contains(where: { $0.id == s }) else { return [] }
            let row = Wire.decode(AttachmentRow.self, ["secret": s, "computer": c, "env_var": env] as [String: Any])
            e.state.attachments.append(row)
            return [(.secretAttached, ["secret": s, "computer": c, "env_var": env])]
        }
        // As the engine's `secrets.attach`: the placeholder, without the secret's name.
        let details = Wire.decode(SecretAcceptedDetails.self, [
            "v": 1, "op": op, "computer": c, "secret": s, "secret_name": NSNull(), "allowed_hosts": NSNull(),
            "placeholder": "silo-secret-\(s)",
        ] as [String: Any])
        return SiloAcceptedResult(op: op, computer: c, secret: s, secretDetails: details)
    }

    func detach(_ s: UInt64, _ c: UInt64) throws(SiloError) -> SiloAcceptedResult {
        guard state.attachments.contains(where: { $0.secret == s && $0.computer == c }) else {
            throw .failed(.unknownSecret, message: "")
        }
        if running.values.contains(where: { $0.kind == .attachSecret || $0.kind == .detachSecret || $0.kind == .deleteSecret }) {
            throw .failed(.operationUnderWay, message: "")
        }
        let op = start(.detachSecret, computer: c, holds: false) { e, outcome in
            guard outcome == .done, let i = e.state.attachments.firstIndex(where: { $0.secret == s && $0.computer == c }) else { return [] }
            e.state.attachments.remove(at: i)
            return [(.secretDetached, ["secret": s, "computer": c])]
        }
        return SiloAcceptedResult(op: op, computer: c, secret: s)
    }

    func deleteSecret(_ s: UInt64) throws(SiloError) -> SiloAcceptedResult {
        guard state.secrets.contains(where: { $0.id == s }) else { throw .failed(.unknownSecret, message: "") }
        if running.values.contains(where: { $0.kind == .attachSecret || $0.kind == .detachSecret || $0.kind == .deleteSecret }) {
            throw .failed(.operationUnderWay, message: "")
        }
        let op = start(.deleteSecret, computer: nil, holds: false) { e, outcome in
            guard outcome == .done, e.state.secrets.contains(where: { $0.id == s }) else { return [] }
            e.state.secrets.removeAll { $0.id == s }
            e.state.attachments.removeAll { $0.secret == s }
            return [(.secretDeleted, ["secret": s])]
        }
        return SiloAcceptedResult(op: op, secret: s)
    }

    func createCheckpoint(_ c: UInt64) throws(SiloError) -> SiloAcceptedResult {
        _ = try idle(c)
        let op = start(.createCheckpoint, computer: c, holds: true) { e, outcome in
            guard outcome == .done, let event = e.takeCheckpoint(c) else { return [] }
            return [event]
        }
        return SiloAcceptedResult(op: op, computer: c)
    }

    func restore(_ c: UInt64, _ cp: UInt64) throws(SiloError) -> SiloAcceptedResult {
        let row = try idle(c)
        guard row.state == .stopped else { throw .failed(.computerRunning, message: "") }
        guard checkpoints[c]?.contains(where: { $0.id == cp }) ?? false else { throw .failed(.unknownCheckpoint, message: "") }
        let op = start(.restoreCheckpoint, computer: c, holds: true, after: [setState(c, .restoring)]) { e, outcome in
            guard outcome == .done, let i = e.index(c) else { return [e.setState(c, .stopped)] }
            var events: [(SiloEventKind, [String: Any])] = []
            if let saved = e.takeCheckpoint(c) { events.append(saved) }
            let parent = e.state.computers[i].lastCheckpoint
            e.state.computers[i].lastCheckpoint = cp
            events.append((.computerCheckpoint, ["computer": c, "checkpoint": cp, "parent": Wire.null(parent), "taken": false, "label": NSNull()]))
            events.append(e.setState(c, .stopped))
            return events
        }
        return SiloAcceptedResult(op: op, computer: c, checkpoint: cp)
    }

    func fork(_ c: UInt64, _ cp: UInt64, _ name: String) throws(SiloError) -> SiloAcceptedResult {
        let source = try computer(c)
        guard checkpoints[c]?.contains(where: { $0.id == cp }) ?? false else { throw .failed(.unknownCheckpoint, message: "") }
        let f = id()
        state.computers.append(.init(
            id: f, name: name, state: .settingUp, networkMode: source.networkMode, parentComputer: c, parentCheckpoint: cp))
        let added: (SiloEventKind, [String: Any]) = (.computerAdded, [
            "computer": f, "name": name, "state": "setting_up", "network_mode": source.networkMode.rawValue,
            "parent_computer": c, "parent_checkpoint": cp, "op": NSNull(),
        ])
        let op = start(.fork, computer: f, holds: true, first: [added]) { e, outcome in
            if case .failed = outcome { return e.dropRows(f) }
            return [e.setState(f, .stopped)]
        }
        return SiloAcceptedResult(op: op, computer: f, checkpoint: cp)
    }

    func openPort(_ c: UInt64, _ guest: UInt16, _ kind: PortKind) throws(SiloError) -> SiloAcceptedResult {
        _ = try computer(c)
        guard !state.ports.contains(where: { $0.computer == c && $0.guestPort == guest }) else {
            throw .failed(.portBusy, message: "")
        }
        let p = id()
        let host = UInt16(40_000 + p % 1000)
        state.ports.append(.init(id: p, computer: c, guestPort: guest, hostPort: host, kind: kind, state: .opening))
        let opening: (SiloEventKind, [String: Any]) = (.portOpening, [
            "id": p, "computer": c, "guest_port": guest, "host_port": host, "kind": kind.rawValue, "state": "opening",
        ])
        let op = start(.openPort, computer: c, holds: false, after: [opening]) { e, outcome in
            guard let i = e.state.ports.firstIndex(where: { $0.id == p }) else { return [] }
            if case .failed = outcome {
                e.state.ports.remove(at: i)
                return [(.portClosed, ["port": p, "computer": c])]
            }
            e.state.ports[i].state = .open
            return [(.portState, ["port": p, "state": "open", "computer": c])]
        }
        return SiloAcceptedResult(op: op, computer: c, port: p, hostPort: host)
    }

    func closePort(_ p: UInt64) throws(SiloError) -> SiloAcceptedResult {
        guard let i = state.ports.firstIndex(where: { $0.id == p }), state.ports[i].state == .open else {
            throw .failed(.unknownPort, message: "")
        }
        state.ports[i].state = .closing
        let c = state.ports[i].computer
        let op = start(.closePort, computer: c, holds: false, after: [(.portState, ["port": p, "state": "closing", "computer": c])]) { e, _ in
            guard let j = e.state.ports.firstIndex(where: { $0.id == p }) else { return [] }
            e.state.ports.remove(at: j)
            return [(.portClosed, ["port": p, "computer": c])]
        }
        return SiloAcceptedResult(op: op, port: p)
    }

    /// A program in computer `c` asks to open a browser sign-in link.
    func requestLink(_ c: UInt64) -> UInt64? {
        locked {
            guard index(c) != nil else { return nil }
            let l = id()
            let row: [String: Any] = [
                "id": l, "computer": c, "url": "https://example.com/sign-in", "callback_port": 8_400, "requested_awake_ns": 1,
            ]
            state.links.append(Wire.decode(LinkRow.self, row))
            input([(.linkRequested, row)])
            return l
        }
    }

    func resolveLink(_ l: UInt64, _ outcome: LinkOutcome) throws(SiloError) -> SiloAcceptedResult {
        guard let i = state.links.firstIndex(where: { $0.id == l }) else { throw .failed(.unknownLink, message: "") }
        let c = state.links[i].computer
        state.links.remove(at: i)
        input([(.linkResolved, ["link": l, "outcome": outcome.rawValue, "computer": c])])
        return SiloAcceptedResult(link: l)
    }

    // -----------------------------------------------------------------------------------------
    // Reads
    // -----------------------------------------------------------------------------------------

    /// Waits while reads are held. Called with `cond` held. A read whose client is closed while
    /// it waits fails with `engine_unreachable` (or `outcome_unknown` when the engine may have
    /// written a file for it), matching `client.zig` when `silo_client_close` wakes it. One whose
    /// engine was rebuilt while it waited lost its answer with the old engine: the library sends
    /// it again, finds the new history and latches, so it fails with `history_changed`, or with
    /// `outcome_unknown` when the engine may have written a file for it.
    private func slowRead(_ client: FakeClient, writesFile: Bool, held: KeyPath<FakeEngine, Bool>) throws(SiloError) {
        let ticket = readsReleased
        let deadline = Date().addingTimeInterval(5)
        readsWaiting += 1
        cond.broadcast()
        while self[keyPath: held] && readsReleased == ticket && !client.closed {
            if !cond.wait(until: deadline) { break }
        }
        readsWaiting -= 1
        if client.closed {
            throw writesFile
                ? .failed(.outcomeUnknown, message: "outcome_unknown")
                : .failed(.engineUnreachable, message: "engine_unreachable")
        }
        if lostToRebuild(client) {
            throw writesFile
                ? .failed(.outcomeUnknown, message: "outcome_unknown")
                : .failed(.historyChanged, message: "history_changed")
        }
    }

    /// How many reads are held.
    private(set) var readsWaiting = 0

    /// Waits at the gate until the test releases this read. Called with `cond` held.
    private func gated(_ client: FakeClient, _ key: String) throws(SiloError) {
        let gate = GatedRead(id: nextGateId, session: client.session, key: key)
        nextGateId += 1
        gatedReads.append(gate)
        cond.broadcast()
        let deadline = Date().addingTimeInterval(10)
        // With `lateAnswers`, the answer is read and only its way back is late: closing the
        // client does not end the wait.
        while !releasedReads.contains(gate.id) && !(client.closed && !lateAnswers) {
            if !cond.wait(until: deadline) { break }
        }
        gatedReads.removeAll { $0.id == gate.id }
        releasedReads.remove(gate.id)
        cond.broadcast()
        if client.closed && !lateAnswers { throw .failed(.engineUnreachable, message: "engine_unreachable") }
        if lostToRebuild(client) { throw .failed(.historyChanged, message: "history_changed") }
    }

    /// Lets the gated read `id` answer.
    func releaseRead(_ id: UInt64) {
        locked {
            releasedReads.insert(id)
            cond.broadcast()
        }
    }

    /// Blocks until a read of `key` waits at the gate, for at most `seconds`, and returns it.
    func waitForGatedRead(_ key: String, seconds: Double = 5) -> GatedRead? {
        locked {
            let deadline = Date().addingTimeInterval(seconds)
            while true {
                if let g = gatedReads.first(where: { $0.key == key }) { return g }
                if !cond.wait(until: deadline) { return gatedReads.first { $0.key == key } }
            }
        }
    }

    /// How many reads of `key` client `session` made, or every client when nil.
    func reads(of key: String, session: UInt64? = nil) -> [ReadCall] {
        locked { readLog.filter { $0.key == key && (session == nil || $0.session == session) } }
    }

    func read<T>(
        _ client: FakeClient, key: String, afterSeq: UInt64?? = nil, slow: Bool = false, writesFile: Bool = false,
        heldBy: KeyPath<FakeEngine, Bool>? = nil, _ body: (FakeEngine) throws(SiloError) -> T
    ) throws(SiloError) -> T {
        cond.lock()
        defer { cond.unlock() }
        // Never answered from a history the client was not opened in.
        try checkPinned(client)
        readLog.append(ReadCall(session: client.session, key: key, afterSeq: afterSeq))
        callOrder.append(key)
        cond.broadcast()
        let failure = failNextRead.removeValue(forKey: key)
        let answer = Result { () throws(SiloError) -> T in try body(self) }
        // The session's own check when it connects is never held.
        if gateReads && key != Self.connectStatus { try gated(client, key) }
        if let failure { throw failure }
        let value = try answer.get()
        // A slow read answers late with what it read when it was asked.
        if slow { try slowRead(client, writesFile: writesFile, held: \.holdReads) }
        // One held by its own switch answers late, as a slow read, only while that switch is on.
        else if let heldBy, self[keyPath: heldBy] { try slowRead(client, writesFile: writesFile, held: heldBy) }
        return value
    }

    /// The client's `engine_status`: held as a slow read, except the client's first, which is
    /// the session's own check when it connects.
    func status(_ client: FakeClient) throws(SiloError) -> EngineStatus {
        let first = locked {
            defer { client.checkedStatus = true }
            return !client.checkedStatus
        }
        return try read(client, key: first ? Self.connectStatus : "status", slow: !first) { $0.engineStatusRow() }
    }

    func engineStatusRow() -> EngineStatus {
        Wire.decode(EngineStatus.self, [
            "v": 3, "version": 3, "history": state.history, "event_seq": state.seq, "recorder_acked_seq": state.seq,
            "recorder_state": "running", "computers_count": state.computers.count,
        ] as [String: Any])
    }

    func checkpointRows(_ c: UInt64) -> [CheckpointRow] {
        (checkpoints[c] ?? []).map {
            Wire.decode(CheckpointRow.self, [
                "id": $0.id, "created_at_ns": $0.createdAtNs, "trigger": "asked", "label": NSNull(),
                "parent": Wire.null($0.parent),
            ] as [String: Any])
        }
    }

    /// The record head's hash names the history, so a test can tell which history it is of.
    func recordHeadRow() -> RecordHead {
        Wire.decode(RecordHead.self, ["seq": state.seq, "hash": state.history + state.history, "time_ns": clock] as [String: Any])
    }

    /// The record of computer `c`: one line for each event of this history that names it. The
    /// engine's own record, for a nil `c`, holds every event.
    func recordLines(_ c: UInt64?) -> [RecordLine] {
        eventData.keys.sorted().compactMap { seq -> RecordLine? in
            guard let (kind, data) = eventData[seq] else { return nil }
            if let c, (data["computer"] as? UInt64) != c { return nil }
            var fields: [String: Any] = [:]
            for (k, v) in data {
                switch k {
                case "computer": fields["computer_id"] = v
                case "kind": fields[kind == .portOpening ? "port_kind" : "operation_kind"] = v
                default: fields[k] = v
                }
            }
            return Wire.recordLine(
                seq: seq, history: state.history, eventSeq: seq, computer: c,
                timeNs: 1_764_000_000_000_000_000 + Int64(seq) * 1_000_000, kind: kind.rawValue, fields: fields)
        } + (c.flatMap { extraRecordLines[$0] } ?? [])
    }
}

/// One connection to a `FakeEngine`.
final class FakeClient: SiloClientProtocol, @unchecked Sendable {
    let engine: FakeEngine
    let session: UInt64
    // Guarded by `engine.cond`.
    var closed = false
    /// A close of the client is running.
    var closing = false
    var evicted = false
    /// The history the client was opened in: its calls and reads are carried out only in it.
    let openedHistory: String
    /// The history its calls are carried out in: `openedHistory`, unless the engine is
    /// `unpinned`.
    var sessionHistory: String
    /// The engine was found in another history: every call and read fails with
    /// `history_changed` until the client is closed.
    var historyChanged = false
    /// Whether the client answered its first `engine_status`.
    var checkedStatus = false
    /// Where the follower's view is.
    var cursorHistory = ""
    var cursorSeq: UInt64 = 0

    init(engine: FakeEngine, session: UInt64, history: String) {
        self.engine = engine
        self.session = session
        openedHistory = history
        sessionHistory = history
    }

    private func notHere<T>() throws(SiloError) -> T {
        throw .failed(.notSupportedInMvp, message: "not_supported_in_mvp")
    }

    func engineStatus() throws(SiloError) -> EngineStatus { try engine.status(self) }
    func snapshot() throws(SiloError) -> SiloProjection { try engine.snapshot(self) }
    func follow(timeoutMs: Int32) throws(SiloError) -> FollowResult { try engine.follow(self, timeoutMs: timeoutMs) }

    func computersSetup(name: String, networkMode: NetworkMode) throws(SiloError) -> SiloAcceptedResult {
        try engine.mutate(self) { e throws(SiloError) in try e.setup(name: name, mode: networkMode) }
    }
    func computersList() throws(SiloError) -> [ComputerSummary] { try notHere() }
    func computersGet(computer: UInt64) throws(SiloError) -> ComputerSummary { try notHere() }
    func computersStart(computer: UInt64) throws(SiloError) -> SiloAcceptedResult {
        try engine.mutate(self) { e throws(SiloError) in try e.lifecycle(computer, .start) }
    }
    func computersStop(computer: UInt64) throws(SiloError) -> SiloAcceptedResult {
        try engine.mutate(self) { e throws(SiloError) in try e.lifecycle(computer, .stop) }
    }
    func computersPause(computer: UInt64) throws(SiloError) -> SiloAcceptedResult {
        try engine.mutate(self) { e throws(SiloError) in try e.lifecycle(computer, .pause) }
    }
    func computersResume(computer: UInt64) throws(SiloError) -> SiloAcceptedResult {
        try engine.mutate(self) { e throws(SiloError) in try e.lifecycle(computer, .resume) }
    }
    func computersDrop(computer: UInt64) throws(SiloError) -> SiloAcceptedResult {
        try engine.mutate(self) { e throws(SiloError) in try e.lifecycle(computer, .drop) }
    }
    func computersSshInfo(computer: UInt64) throws(SiloError) -> SshInfo {
        try engine.read(self, key: "ssh:\(computer)") { _ throws(SiloError) in throw .failed(.notSupportedInMvp, message: "not_supported_in_mvp") }
    }

    func networkSetMode(computer: UInt64, mode: NetworkMode) throws(SiloError) -> SiloAcceptedResult {
        try engine.mutate(self) { e throws(SiloError) in try e.setMode(computer, mode) }
    }
    func networkAllowHost(computer: UInt64, host: String) throws(SiloError) -> SiloAcceptedResult {
        try engine.mutate(self) { e throws(SiloError) in try e.allowHost(computer, host) }
    }
    func networkRevokeHost(computer: UInt64, host: String) throws(SiloError) -> SiloAcceptedResult {
        try engine.mutate(self) { e throws(SiloError) in try e.revokeHost(computer, host) }
    }
    func networkListHosts(computer: UInt64) throws(SiloError) -> HostLists {
        try engine.read(self, key: "hosts:\(computer)") { e throws(SiloError) in
            guard let i = e.index(computer) else { throw .failed(.unknownComputer, message: "") }
            return Wire.decode(HostLists.self, ["allowed": e.state.computers[i].hosts, "seen": [String](), "denied": [String]()] as [String: Any])
        }
    }

    func secretsAdd(name: String, allowedHosts: [String], value: SecretBytes) throws(SiloError) -> SiloAcceptedResult {
        defer { value.wipe() }
        return try engine.mutate(self) { e throws(SiloError) in try e.addSecret(name, allowedHosts, value) }
    }
    func secretsList() throws(SiloError) -> [SecretSummary] { try notHere() }
    func secretsAttach(secret: UInt64, computer: UInt64, envVar: String) throws(SiloError) -> SiloAcceptedResult {
        try engine.mutate(self) { e throws(SiloError) in try e.attach(secret, computer, envVar) }
    }
    func secretsDetach(secret: UInt64, computer: UInt64) throws(SiloError) -> SiloAcceptedResult {
        try engine.mutate(self) { e throws(SiloError) in try e.detach(secret, computer) }
    }
    func secretsDelete(secret: UInt64) throws(SiloError) -> SiloAcceptedResult {
        try engine.mutate(self) { e throws(SiloError) in try e.deleteSecret(secret) }
    }

    func checkpointsCreate(computer: UInt64, label: String?) throws(SiloError) -> SiloAcceptedResult {
        try engine.mutate(self) { e throws(SiloError) in try e.createCheckpoint(computer) }
    }
    func checkpointsList(computer: UInt64) throws(SiloError) -> [CheckpointRow] {
        try engine.read(self, key: "checkpoints:\(computer)", slow: true) { e throws(SiloError) in
            if e.unreadableCheckpoints { throw .decodingFailed("Rows<CheckpointRow>: type mismatch at rows.0.trigger") }
            return e.checkpointRows(computer)
        }
    }
    func checkpointsRestore(computer: UInt64, checkpoint: UInt64) throws(SiloError) -> SiloAcceptedResult {
        try engine.mutate(self) { e throws(SiloError) in try e.restore(computer, checkpoint) }
    }
    func checkpointsFork(computer: UInt64, checkpoint: UInt64, name: String) throws(SiloError) -> SiloAcceptedResult {
        try engine.mutate(self) { e throws(SiloError) in try e.fork(computer, checkpoint, name) }
    }
    func checkpointsDiff(computer: UInt64, from: UInt64, to: UInt64) throws(SiloError) -> [DiffRow] {
        try engine.read(self, key: "diff:\(computer)") { _ throws(SiloError) in throw .failed(.notSupportedInMvp, message: "not_supported_in_mvp") }
    }

    func linksListPending() throws(SiloError) -> [LinkRow] { try notHere() }
    func linksApprove(link: UInt64) throws(SiloError) -> SiloAcceptedResult {
        try engine.mutate(self) { e throws(SiloError) in try e.resolveLink(link, .approved) }
    }
    func linksDeny(link: UInt64) throws(SiloError) -> SiloAcceptedResult {
        try engine.mutate(self) { e throws(SiloError) in try e.resolveLink(link, .denied) }
    }

    func portsList(computer: UInt64?) throws(SiloError) -> [PortRow] { try notHere() }
    func portsOpen(computer: UInt64, guestPort: UInt16, kind: PortKind) throws(SiloError) -> SiloAcceptedResult {
        try engine.mutate(self) { e throws(SiloError) in try e.openPort(computer, guestPort, kind) }
    }
    func portsClose(port: UInt64) throws(SiloError) -> SiloAcceptedResult {
        try engine.mutate(self) { e throws(SiloError) in try e.closePort(port) }
    }

    func recordEntries(_ query: RecordQuery) throws(SiloError) -> [RecordEntry] {
        let key = query.computer.map { "records:\($0)" } ?? "engineRecord"
        return try engine.read(
            self, key: key, afterSeq: .some(query.afterSeq),
            heldBy: query.computer == nil ? nil : \.holdRecordReads
        ) { e throws(SiloError) in
            if query.computer == nil, e.failEngineRecord { throw .failed(.logDamaged, message: "log_damaged") }
            if query.computer != nil, e.failComputerRecords { throw .failed(.logDamaged, message: "log_damaged") }
            let lines = e.recordLines(query.computer).filter { line in
                (query.afterSeq.map { line.seq > $0 } ?? true) && (query.sinceNs.map { line.timeNs >= $0 } ?? true)
            }
            e.recordAnswers[key, default: []].append(lines.map(\.seq))
            // The answer goes through the client's own reading of the text the engine hands out.
            let bad = query.computer == nil ? e.unreadableEngineRecordLineAt : e.unreadableRecordLineAt
            let text = lines.map { line in
                line.seq == bad ? #"{"v":1,"seq":\#(line.seq),"time":"not a time"}"# : line.raw
            }.joined(separator: "\n")
            return RecordLine.decodeEntries(Data(text.utf8), after: query.afterSeq)
        }
    }
    func recordEntries(_ query: RecordQuery, onPage: ([RecordEntry]) -> Void) throws(SiloError) {
        let entries = try recordEntries(query)
        let (size, failAfter) = engine.locked { (engine.recordPageLines, engine.failRecordAfterPages) }
        guard let size, size > 0 else {
            onPage(entries)
            engine.locked { engine.recordPagesServed.append(1) }
            return
        }
        var served = 0
        defer { engine.locked { engine.recordPagesServed.append(served) } }
        for start in stride(from: 0, to: entries.count, by: size) {
            if let failAfter, served == failAfter { throw .failed(.logDamaged, message: "log_damaged") }
            onPage(Array(entries[start..<min(start + size, entries.count)]))
            served += 1
        }
    }
    func recordHead(computer: UInt64?) throws(SiloError) -> RecordHead {
        try engine.read(self, key: "head:\(computer ?? 0)", slow: true) { $0.recordHeadRow() }
    }
    func recordVerify(computer: UInt64?) throws(SiloError) -> RecordVerify {
        try engine.read(self, key: "verify:\(computer ?? 0)") { _ in Wire.decode(RecordVerify.self, ["ok": true, "checked_lines": 1, "first_bad_seq": NSNull()] as [String: Any]) }
    }

    func receiptsList(computer: UInt64, sinceNs: Int64?, untilNs: Int64?) throws(SiloError) -> [ReceiptSummary] {
        try engine.read(self, key: "receipts:\(computer)") { _ in [] }
    }
    func receiptsGet(receipt: UInt64) throws(SiloError) -> ReceiptDetail {
        try engine.read(self, key: "receipt:\(receipt)") { e in
            Wire.decode(ReceiptDetail.self, [
                "summary": [
                    "id": receipt, "computer": 1, "from": 1, "to": 2, "started_ns": 1, "ended_ns": 2,
                    "title": "Receipt \(receipt)",
                ] as [String: Any],
                "facts": [
                    ["kind": "file_change", "text": "wrote src/app.ts"],
                    ["kind": "gap", "text": "no line from 10:01 to 10:02"],
                ],
                "omitted_facts": 0,
            ] as [String: Any])
        }
    }
    func receiptsGetBetween(computer: UInt64, from: UInt64, to: UInt64) throws(SiloError) -> ReceiptDetail {
        try receiptsGet(receipt: to)
    }
    func receiptsExport(
        receipt: UInt64, format: ExportFormat, includeRecord: Bool, includeDiffs: Bool, destPath: String?
    ) throws(SiloError) -> ExportOutput {
        try engine.read(self, key: "export:\(receipt)", slow: true, writesFile: destPath != nil) { _ in
            destPath.map { ExportOutput.written(path: $0) } ?? .inlineText("# Receipt \(receipt)\n")
        }
    }
    func receiptsExportBetween(
        computer: UInt64, from: UInt64, to: UInt64, format: ExportFormat, includeRecord: Bool, includeDiffs: Bool,
        destPath: String?
    ) throws(SiloError) -> ExportOutput {
        try engine.read(self, key: "export:\(from)-\(to)", slow: true, writesFile: destPath != nil) { _ in
            destPath.map { ExportOutput.written(path: $0) } ?? .inlineText("# Receipt #\(from) to #\(to) of computer \(computer)\n")
        }
    }

    func close() {
        engine.close(self)
    }
}
