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

/// One connection to the engine: one handle of `libsilo_client`.
///
/// The handle follows the engine, hands out its state, carries the person's actions and makes
/// every other read. Its calls and reads are pinned by the library to the history it opened on:
/// once the engine has a new history, none of them is carried out or answered in it. A call
/// already sent then fails with `outcomeUnknown`, every other with `historyChanged`, and the
/// connection is replaced. `follow` and `snapshot` are not pinned: they move to the new history,
/// which is how the session sees it.
public struct EngineConnection: Sendable {
    /// Goes up with each connection, never repeats.
    public let id: UInt64
    let client: any SiloClientProtocol
    /// The store's calls of this handle, one at a time, actions first. The session's own
    /// `snapshot` and `follow` are not in it.
    let calls = CallQueue()
}

/// What the session tells the store. Every call comes on the main actor, in order.
@MainActor
protocol EngineSessionDelegate: AnyObject {
    /// A connection is being made. `reason` is why, when it replaces one that worked.
    func sessionConnecting(reason: ResyncReason?)
    /// A connection is open and its whole state read.
    func sessionLive(_ connection: EngineConnection, snapshot: SiloProjection)
    /// `follow` delivered whole inputs, and `snapshot` is the state they lead to.
    func sessionFollowed(connection: UInt64, events: EventBatch, snapshot: SiloProjection)
    /// The state was read again on the same connection, in the same history: after `follow`
    /// answered `SILO_FOLLOW_RESYNC`, or delivered events the state read does not match one for
    /// one. Even after a `SILO_FOLLOW_RESYNC` the state is not one read again from the engine:
    /// `follow` also says it when it applied events and had no memory to hand them out, and the
    /// state then read is the follower's own, which may stop short of what happened before the
    /// follow. `events` are those `follow` delivered: none after a `SILO_FOLLOW_RESYNC`. They
    /// still say how operations ended.
    func sessionResynced(connection: UInt64, snapshot: SiloProjection, events: [EventRecord])
    /// The connection could not be made, or ended with `error`.
    func sessionDisconnected(_ error: SiloError?)
}

/// Keeps one connection to the engine open and follows it, off the main actor.
///
/// It connects, reads the whole state, then calls `follow` in a loop. After each `follow` that
/// delivered events it reads the state again on the same thread before the next `follow`, so
/// the store always receives events together with the state they lead to. When the history
/// changes, when the connection fails, or when the store asks, it closes the handle and
/// connects again.
///
/// `stop()` closes the handle, which wakes a waiting `follow` at once, and returns once the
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
        /// The connection the store asked to replace, and why.
        var restartRequested: (id: UInt64, reason: ResyncReason)?
        /// Set by `reconnectNow` and `restartConnection`: the next wait is skipped.
        var wakeRequested = false
        var waiter: (id: UInt64, continuation: CheckedContinuation<Void, Never>)?
        var nextWaiterId: UInt64 = 0
        var timer: Task<Void, Never>?
    }

    private let state = Mutex(State())

    public init(
        clientFactory: @escaping ClientFactory, followTimeoutMs: Int32 = 1000,
        reconnectBackoff: ReconnectPolicy = .standard
    ) {
        self.clientFactory = clientFactory
        self.followTimeoutMs = followTimeoutMs
        self.reconnectBackoff = reconnectBackoff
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

    /// Starts the loop. Calling it while it runs does nothing. The new loop opens its first
    /// connection only once every loop stopped before it has ended, and so closed its handle: a
    /// `stop()` off the main actor may still be closing the old handle when this runs.
    @MainActor
    func start(delegate: EngineSessionDelegate) {
        state.withLock { s in
            guard s.loop == nil else { return }
            s.runId += 1
            let run = s.runId
            let box = DelegateBox(delegate)
            let prior = Array(s.retiring.values)
            s.loop = Task.detached { [self] in
                for old in prior { await old.value }
                await self.run(run, box)
                self.state.withLock { _ = $0.retiring.removeValue(forKey: run) }
            }
        }
    }

    /// Ends the loop and closes the connection. Returns once every loop stopped so far, by this
    /// call or an earlier one, has ended. The run ends on the main actor, where the delegate is
    /// called: a call already checked as of the current run is never made after it. The handle
    /// is closed off the main actor.
    public func stop() async {
        let taken = await MainActor.run { self.takeForShutDown() }
        cancel(taken)
        taken.active?.client.close()
        taken.waiter?.resume()
        for loop in taken.retiring { await loop.value }
    }

    /// Ends the loop and closes the connection at once, without waiting, and returns every loop
    /// still ending. A `start` after it starts a new loop, which the old one never touches.
    @discardableResult
    func shutDown() -> [Task<Void, Never>] {
        let taken = takeForShutDown()
        cancel(taken)
        taken.active?.client.close()
        taken.waiter?.resume()
        return taken.retiring
    }

    private struct Shutdown: Sendable {
        let retiring: [Task<Void, Never>]
        let active: EngineConnection?
        let waiter: CheckedContinuation<Void, Never>?
        let timer: Task<Void, Never>?
    }

    /// Ends the run: nothing of it is current any more, and nothing asked of it carries over.
    private func takeForShutDown() -> Shutdown {
        state.withLock { s in
            if let loop = s.loop { s.retiring[s.runId] = loop }
            s.runId += 1
            let taken = Shutdown(
                retiring: Array(s.retiring.values), active: s.active, waiter: s.waiter?.continuation, timer: s.timer)
            s.loop = nil
            s.active = nil
            s.waiter = nil
            s.timer = nil
            // Nothing asked of the run that ended carries over to the next.
            s.wakeRequested = false
            s.restartRequested = nil
            return taken
        }
    }

    /// Cancels the loops and the timer of the run that ended.
    private func cancel(_ taken: Shutdown) {
        for loop in taken.retiring { loop.cancel() }
        taken.timer?.cancel()
    }

    /// Connects again now, without waiting out the rest of a backoff. While a connection is
    /// open it does nothing: a wake kept until then would skip the backoff after a later
    /// failure.
    public func reconnectNow() {
        let (waiter, timer) = state.withLock { s -> (CheckedContinuation<Void, Never>?, Task<Void, Never>?) in
            guard s.active == nil, s.loop != nil else { return (nil, nil) }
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
    /// that failed on a connection already replaced never closes its replacement. `reason` is
    /// what the new connection shows as the reason it replaced this one; asked twice, a new
    /// history stays the reason, as it is the one the person needs to know.
    @discardableResult
    public func restartConnection(ifCurrent id: UInt64, reason: ResyncReason = .outcomeUnknown) -> Bool {
        let active: EngineConnection? = state.withLock { s in
            guard let a = s.active, a.id == id else { return nil }
            let newHistory = s.restartRequested?.id == id && s.restartRequested?.reason == .historyMismatch
            s.restartRequested = (id, newHistory ? .historyMismatch : reason)
            s.wakeRequested = true
            return a
        }
        active?.client.close()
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

    /// How `serve` ended a connection.
    private enum Ending {
        case failed(SiloError)
        case historyChanged
        case stopped
    }

    /// What the loop does once a connection ended.
    private enum Next {
        /// Connect again at once, showing `reason` as why the connection was replaced.
        case replace(ResyncReason)
        /// The connection failed: tell the store, then connect again, after a backoff unless
        /// the session was evicted.
        case reconnect(after: SiloError)
        case stop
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
            let opened = await offMain { () throws(SiloError) -> any SiloClientProtocol in try factory() }
            guard case .success(let client) = opened else {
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
                let c = EngineConnection(id: s.nextConnectionId, client: client)
                s.active = c
                return c
            }
            guard let connection else {
                client.close()
                break
            }
            if !replacing {
                await deliver(run, box) { $0.sessionConnecting(reason: why) }
            }

            let served = await serve(connection, run, box, onLive: {
                delay = reconnectBackoff.initial
            })

            // The handle is closed before any newer connection opens: one opened by this loop
            // comes after this line, and a new run opens its first only once this loop ended.
            // A close `shutDown` made of the same handle is still running when this one is
            // called waits for it. The store's actions rest on it: an acceptance read on this
            // handle came before its close, so the next connection's state holds it.
            connection.client.close()
            // Resolve any restart reason under the same lock that retires `active`, so a
            // concurrent `restartConnection` upgrading the reason to `.historyMismatch` cannot
            // be lost between `serve` returning and the connection retiring.
            let requestedReason: ResyncReason? = state.withLock { s in
                if s.active?.id == connection.id { s.active = nil }
                if let r = s.restartRequested, r.id == connection.id {
                    s.restartRequested = nil
                    return r.reason
                }
                return nil
            }
            guard isCurrent(run) else { break }
            let next: Next = switch served {
            case .stopped: .stop
            case .historyChanged: .replace(.historyMismatch)
            // A connection the store asked to replace fails once it is closed: it is replaced.
            case .failed(let error): requestedReason.map(Next.replace) ?? .reconnect(after: error)
            }
            switch next {
            case .stop:
                return
            case .replace(let why):
                reason = why
                replacing = true
            case .reconnect(let error):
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

    /// How a connection that failed with `error` ends: once the handle's history is gone from
    /// the engine, by connecting again at once; any store-requested restart reason is resolved
    /// atomically under the retirement lock in `run`.
    private func ending(_ error: SiloError) -> Ending {
        error.code == .historyChanged ? .historyChanged : .failed(error)
    }

    /// Reads the whole state, then follows, until the connection ends.
    private func serve(
        _ connection: EngineConnection, _ run: UInt64, _ box: DelegateBox, onLive: () -> Void
    ) async -> Ending {
        let client = connection.client
        let first = await offMain { () throws(SiloError) -> (SiloProjection, EngineStatus) in
            (try client.snapshot(), try client.engineStatus())
        }
        guard case .success(let (snapshot, status)) = first else {
            if case .failure(let error) = first { return ending(error) }
            return .stopped
        }
        guard isCurrent(run) else { return .stopped }
        // The state and the engine must be of one history; if not, the engine changed history
        // while connecting: connect again. The snapshot follows the engine, while the status
        // read is pinned to the handle's history, and fails with `historyChanged` once the
        // engine left it.
        guard status.history == snapshot.history else { return .historyChanged }
        let history = snapshot.history
        onLive()
        state.withLock { $0.wakeRequested = false }
        await deliver(run, box) { $0.sessionLive(connection, snapshot: snapshot) }

        let timeout = followTimeoutMs
        while true {
            guard isCurrent(run) else { return .stopped }
            let followed = await offMain { () throws(SiloError) -> FollowResult in try client.follow(timeoutMs: timeout) }
            guard isCurrent(run) else { return .stopped }
            let result: FollowResult
            switch followed {
            case .failure(let error): return ending(error)
            case .success(let r): result = r
            }
            // A resync before any follow reached the library says no history: the state read
            // next says which it is.
            if let at = result.position, at.historyHex != history { return .historyChanged }
            let delivered: EventBatch?
            switch result {
            case .none:
                continue
            case .events(_, let batch): delivered = batch
            case .resync: delivered = nil
            }
            let read = await offMain { () throws(SiloError) -> SiloProjection in try client.snapshot() }
            guard isCurrent(run) else { return .stopped }
            let state: SiloProjection
            switch read {
            case .failure(let error): return ending(error)
            case .success(let s): state = s
            }
            if state.history != history { return .historyChanged }
            if let delivered, state.seq == result.position?.seq {
                await deliver(run, box) {
                    $0.sessionFollowed(connection: connection.id, events: delivered, snapshot: state)
                }
            } else {
                let events = delivered?.records ?? []
                await deliver(run, box) {
                    $0.sessionResynced(connection: connection.id, snapshot: state, events: events)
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
