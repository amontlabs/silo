import SiloClient
import Synchronization

/// How long the session waits before it connects again after a failure: `initial`, doubled
/// after each failure up to `maximum`.
public struct ReconnectPolicy: Sendable, Hashable {
    public var initial: Duration
    public var maximum: Duration

    public init(initial: Duration, maximum: Duration) {
        self.initial = initial
        self.maximum = max(initial, maximum)
    }

    public static let standard = ReconnectPolicy(initial: .milliseconds(250), maximum: .seconds(5))
    /// For tests: connects again at once.
    public static let immediate = ReconnectPolicy(initial: .zero, maximum: .zero)

    func next(after delay: Duration) -> Duration {
        min(max(delay * 2, initial), maximum)
    }
}

/// One connection to the engine: two handles, opened together and closed together.
///
/// `session` follows the engine, hands out its state, and carries the person's actions. It never
/// makes a read, so its session stays on the history the app shows: once the engine has a new
/// history, an action on it fails with `outcome_unknown` instead of acting on the new one.
/// `reader` makes every other read; a read on it may move to a new history unnoticed, so each
/// read checks the history it answered for.
public struct EngineConnection: Sendable {
    /// Goes up with each connection, never repeats.
    public let id: UInt64
    let session: any SiloClientProtocol
    let reader: any SiloClientProtocol
    /// Set once an action on `session` failed in a way that may have moved it to another
    /// history, or once the connection is closed: no later action is sent on it. Actions run one
    /// at a time, and the one that fails sets this before the next may start.
    let poison = PoisonFlag()

    public var isPoisoned: Bool { poison.isSet }
}

/// A flag that is set once and read from any thread.
final class PoisonFlag: Sendable {
    private let flag = Atomic<Bool>(false)

    var isSet: Bool { flag.load(ordering: .sequentiallyConsistent) }

    func set() {
        flag.store(true, ordering: .sequentiallyConsistent)
    }
}

/// What the session tells the store. Every call comes on the main actor, in order.
@MainActor
protocol EngineSessionDelegate: AnyObject {
    /// A connection is being made. `reason` is why, when it replaces one that worked.
    func sessionConnecting(reason: ResyncReason?)
    /// A connection is open and its whole state read. `ticket` orders it after every call
    /// that returned before it was read.
    func sessionLive(_ connection: EngineConnection, snapshot: SiloProjection, ticket: UInt64)
    /// `follow` delivered whole inputs, and `snapshot` is the state they lead to.
    func sessionFollowed(connection: UInt64, result: FollowResult, snapshot: SiloProjection)
    /// The state was read again on the same connection, in the same history. `whole` is true
    /// when the engine handed out its whole state again (`SILO_FOLLOW_RESYNC`), which then
    /// holds everything that happened before `ticket`.
    func sessionResynced(connection: UInt64, snapshot: SiloProjection, whole: Bool, ticket: UInt64)
    /// The connection could not be made, or ended with `error`.
    func sessionDisconnected(_ error: SiloError?)
}

/// Keeps one connection to the engine open and follows it, off the main actor.
///
/// It connects, reads the whole state, then calls `follow` in a loop. After each `follow` that
/// delivered events it reads the state again on the same thread before the next `follow`, so
/// the store always receives events together with the state they lead to. When the history
/// changes, when the connection fails, or when the store asks, it closes both handles and
/// connects again.
///
/// `stop()` closes the handles, which wakes a waiting `follow` at once, and returns once the
/// loop has ended. A loop that was stopped never calls the delegate again.
public final class EngineSessionController: Sendable {
    public typealias ClientFactory = @Sendable () throws(SiloError) -> any SiloClientProtocol

    private let clientFactory: ClientFactory
    private let followTimeoutMs: Int32
    private let reconnectBackoff: ReconnectPolicy

    private struct State: ~Copyable {
        /// Goes up with each `start` and `stop`: a loop whose run is not the current one ends
        /// and calls nothing.
        var runId: UInt64 = 0
        var loop: Task<Void, Never>?
        /// Loops stopped and not yet ended, by run; `stop` waits for each.
        var retiring: [UInt64: Task<Void, Never>] = [:]
        var active: EngineConnection?
        var nextConnectionId: UInt64 = 0
        /// The connection the store asked to replace.
        var restartRequested: UInt64?
        /// Set by `reconnectNow` and `restartConnection`: the next wait is skipped.
        var wakeRequested = false
        var waiter: (id: UInt64, continuation: CheckedContinuation<Void, Never>)?
        var nextWaiterId: UInt64 = 0
        var timer: Task<Void, Never>?
    }

    private let state = Mutex(State())
    /// Goes up before each `follow` and each first read of a connection.
    private let tickets = Atomic<UInt64>(0)

    public init(
        clientFactory: @escaping ClientFactory, followTimeoutMs: Int32 = 1000,
        reconnectBackoff: ReconnectPolicy = .standard
    ) {
        self.clientFactory = clientFactory
        self.followTimeoutMs = followTimeoutMs
        self.reconnectBackoff = reconnectBackoff
    }

    /// The ticket now. A state read with a greater ticket was read after this was taken.
    public var currentTicket: UInt64 {
        tickets.load(ordering: .sequentiallyConsistent)
    }

    private func nextTicket() -> UInt64 {
        tickets.wrappingAdd(1, ordering: .sequentiallyConsistent).newValue
    }

    public var isRunning: Bool {
        state.withLock { $0.loop != nil }
    }

    /// The id of the connection open now, if any.
    public var activeConnectionId: UInt64? {
        state.withLock { $0.active?.id }
    }

    /// The id of the last connection opened, live or not; 0 before the first.
    public var highestConnectionId: UInt64 {
        state.withLock { $0.nextConnectionId }
    }

    /// Starts the loop. Calling it while it runs does nothing.
    @MainActor
    func start(delegate: EngineSessionDelegate) {
        state.withLock { s in
            guard s.loop == nil else { return }
            s.runId += 1
            let run = s.runId
            let box = DelegateBox(delegate)
            s.loop = Task.detached { [self] in
                await self.run(run, box)
                self.state.withLock { _ = $0.retiring.removeValue(forKey: run) }
            }
        }
    }

    /// Ends the loop and closes the connection. Returns once every loop stopped so far, by this
    /// call or an earlier one, has ended.
    public func stop() async {
        for loop in shutDown() { await loop.value }
    }

    /// Ends the loop and closes the connection at once, without waiting, and returns every loop
    /// still ending. A `start` after it starts a new loop, which the old one never touches.
    @discardableResult
    func shutDown() -> [Task<Void, Never>] {
        let (retiring, active, waiter, timer) = state.withLock { s in
            if let loop = s.loop { s.retiring[s.runId] = loop }
            s.runId += 1
            let taken = (Array(s.retiring.values), s.active, s.waiter?.continuation, s.timer)
            s.loop = nil
            s.active = nil
            s.waiter = nil
            s.timer = nil
            return taken
        }
        for loop in retiring { loop.cancel() }
        timer?.cancel()
        active?.poison.set()
        active?.session.close()
        active?.reader.close()
        waiter?.resume()
        return retiring
    }

    /// Connects again now, without waiting out the rest of a backoff.
    public func reconnectNow() {
        let (waiter, timer) = state.withLock { s in
            s.wakeRequested = true
            let taken = (s.waiter?.continuation, s.timer)
            s.waiter = nil
            s.timer = nil
            return taken
        }
        timer?.cancel()
        waiter?.resume()
    }

    /// Closes connection `id` and connects again at once, if it is still the open one: a call
    /// that failed on a connection already replaced never closes its replacement.
    @discardableResult
    public func restartConnection(ifCurrent id: UInt64) -> Bool {
        let active: EngineConnection? = state.withLock { s in
            guard let a = s.active, a.id == id else { return nil }
            s.restartRequested = id
            s.wakeRequested = true
            return a
        }
        active?.poison.set()
        active?.session.close()
        active?.reader.close()
        return active != nil
    }

    // -----------------------------------------------------------------------------------------
    // The loop
    // -----------------------------------------------------------------------------------------

    /// Holds the delegate weakly: a store that is gone receives nothing and keeps nothing alive.
    private final class DelegateBox: Sendable {
        @MainActor weak var delegate: EngineSessionDelegate?
        @MainActor init(_ d: EngineSessionDelegate) { delegate = d }
    }

    private func isCurrent(_ run: UInt64) -> Bool {
        state.withLock { $0.runId == run } && !Task.isCancelled
    }

    /// Calls the delegate on the main actor, only if `run` is still the current run.
    private func deliver(_ run: UInt64, _ box: DelegateBox, _ call: @MainActor (EngineSessionDelegate) -> Void) async {
        await MainActor.run {
            guard self.isCurrent(run), let d = box.delegate else { return }
            call(d)
        }
    }

    private enum Ending {
        case failed(SiloError)
        case historyChanged
        case restartRequested
        case stopped
    }

    private func run(_ run: UInt64, _ box: DelegateBox) async {
        var delay = reconnectBackoff.initial
        var reason: ResyncReason?
        // A connection that worked and is replaced at once shows as being replaced now; any
        // other shows as connecting only once the engine answered, so an engine that cannot be
        // reached stays shown as disconnected while the loop tries again.
        var replacing = false
        while isCurrent(run) {
            let why = reason
            if replacing {
                await deliver(run, box) { $0.sessionConnecting(reason: why) }
            }
            let factory = clientFactory
            let opened = await offMain { () throws(SiloError) -> EngineConnectionPair in
                let session = try factory()
                let reader: any SiloClientProtocol
                do throws(SiloError) {
                    reader = try factory()
                } catch {
                    session.close()
                    throw error
                }
                return EngineConnectionPair(session: session, reader: reader)
            }
            guard case .success(let pair) = opened else {
                if case .failure(let error) = opened {
                    await deliver(run, box) { $0.sessionDisconnected(error) }
                }
                replacing = false
                await wait(run, delay)
                delay = reconnectBackoff.next(after: delay)
                continue
            }
            let connection: EngineConnection? = state.withLock { s -> EngineConnection? in
                guard s.runId == run else { return nil }
                s.nextConnectionId += 1
                let c = EngineConnection(id: s.nextConnectionId, session: pair.session, reader: pair.reader)
                s.active = c
                return c
            }
            guard let connection else {
                pair.session.close()
                pair.reader.close()
                break
            }
            if !replacing {
                await deliver(run, box) { $0.sessionConnecting(reason: why) }
            }

            let ending = await serve(connection, run, box, onLive: {
                delay = reconnectBackoff.initial
            })

            state.withLock { s in
                if s.active?.id == connection.id { s.active = nil }
                if s.restartRequested == connection.id { s.restartRequested = nil }
            }
            connection.poison.set()
            connection.session.close()
            connection.reader.close()
            guard isCurrent(run) else { break }
            switch ending {
            case .stopped:
                return
            case .historyChanged:
                reason = .historyMismatch
                replacing = true
            case .restartRequested:
                reason = .outcomeUnknown
                replacing = true
            case .failed(let error):
                reason = error.code == .sessionEvicted ? .sessionEvicted : .reconnected
                replacing = false
                await deliver(run, box) { $0.sessionDisconnected(error) }
                // An evicted session connects again at once: the engine is there.
                if error.code != .sessionEvicted {
                    await wait(run, delay)
                    delay = reconnectBackoff.next(after: delay)
                }
            }
        }
    }

    private struct EngineConnectionPair: Sendable {
        let session: any SiloClientProtocol
        let reader: any SiloClientProtocol
    }

    private func ending(_ error: SiloError, _ connection: EngineConnection) -> Ending {
        let asked = state.withLock { $0.restartRequested == connection.id }
        return asked ? .restartRequested : .failed(error)
    }

    /// Reads the whole state, then follows, until the connection ends.
    private func serve(
        _ connection: EngineConnection, _ run: UInt64, _ box: DelegateBox, onLive: () -> Void
    ) async -> Ending {
        let session = connection.session
        let firstTicket = nextTicket()
        let first = await offMain { () throws(SiloError) -> (SiloProjection, EngineStatus) in
            (try session.snapshot(), try session.engineStatus())
        }
        guard case .success(let (snapshot, status)) = first else {
            if case .failure(let error) = first { return ending(error, connection) }
            return .stopped
        }
        guard isCurrent(run) else { return .stopped }
        // The state and the engine must be of one history; if not, the engine changed history
        // while connecting: connect again.
        guard status.history == snapshot.history else { return .historyChanged }
        let history = snapshot.history
        onLive()
        state.withLock { $0.wakeRequested = false }
        await deliver(run, box) { $0.sessionLive(connection, snapshot: snapshot, ticket: firstTicket) }

        let timeout = followTimeoutMs
        while true {
            guard isCurrent(run) else { return .stopped }
            let ticket = nextTicket()
            let followed = await offMain { () throws(SiloError) -> FollowResult in try session.follow(timeoutMs: timeout) }
            guard isCurrent(run) else { return .stopped }
            let result: FollowResult
            switch followed {
            case .failure(let error): return ending(error, connection)
            case .success(let r): result = r
            }
            if result.historyHex != history { return .historyChanged }
            switch result.kind {
            case .none:
                continue
            case .events, .resync:
                let read = await offMain { () throws(SiloError) -> SiloProjection in try session.snapshot() }
                guard isCurrent(run) else { return .stopped }
                let state: SiloProjection
                switch read {
                case .failure(let error): return ending(error, connection)
                case .success(let s): state = s
                }
                if state.history != history { return .historyChanged }
                if result.kind == .events && state.seq == result.seq {
                    await deliver(run, box) {
                        $0.sessionFollowed(connection: connection.id, result: result, snapshot: state)
                    }
                } else {
                    let whole = result.kind == .resync
                    await deliver(run, box) {
                        $0.sessionResynced(connection: connection.id, snapshot: state, whole: whole, ticket: ticket)
                    }
                }
            }
        }
    }

    /// Waits `delay`, or less if `reconnectNow`, `restartConnection` or `stop` is called.
    private func wait(_ run: UInt64, _ delay: Duration) async {
        let skip = state.withLock { s in
            let skip = s.wakeRequested || delay <= .zero || s.runId != run
            s.wakeRequested = false
            return skip
        }
        if skip || Task.isCancelled { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let id: UInt64? = state.withLock { s in
                if s.wakeRequested || s.runId != run {
                    s.wakeRequested = false
                    return nil
                }
                s.nextWaiterId += 1
                s.waiter = (s.nextWaiterId, continuation)
                return s.nextWaiterId
            }
            guard let id else {
                continuation.resume()
                return
            }
            let timer = Task.detached { [self] in
                try? await Task.sleep(for: delay)
                self.wake(id)
            }
            state.withLock { s in
                if s.waiter?.id == id { s.timer = timer } else { timer.cancel() }
            }
        }
        state.withLock { $0.wakeRequested = false }
    }

    /// Ends the wait `id`, if it is still the one waiting.
    private func wake(_ id: UInt64) {
        let waiter = state.withLock { s -> CheckedContinuation<Void, Never>? in
            guard let w = s.waiter, w.id == id else { return nil }
            s.waiter = nil
            s.timer = nil
            return w.continuation
        }
        waiter?.resume()
    }
}
