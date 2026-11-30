import Dispatch
import SiloClient
import Synchronization

/// Runs a blocking call of the client on a Dispatch thread, never on the caller's: the main
/// actor and Swift's cooperative threads are never held while the engine answers.
enum OffMain {
    static func run<T: Sendable>(_ body: @escaping @Sendable () throws(SiloError) -> T) async -> Result<T, SiloError> {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Result { () throws(SiloError) -> T in try body() })
            }
        }
    }
}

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

/// One connection to the engine. `id` tells a connection apart from the ones before it, so
/// what an old connection delivers late is never taken for the current one's.
public struct EngineConnection: Sendable {
    public let id: UInt64
    public let client: any SiloClientProtocol
}

/// What the session tells the store. Every call comes on the main actor.
@MainActor
public protocol EngineSessionDelegate: AnyObject {
    /// A new connection is open; the store reads the whole state through it.
    func sessionConnected(_ connection: EngineConnection)
    /// One `follow` of `connection` answered.
    func sessionFollowed(_ result: FollowResult, connection: UInt64)
    /// The connection could not be made, or ended with `error`. The session connects again.
    func sessionDisconnected(_ error: SiloError?)
}

/// Keeps one connection to the engine open and follows it, off the main actor: it connects,
/// calls `follow` in a loop on that connection, and when the connection fails it closes it and
/// connects again after `reconnectBackoff`.
///
/// `stop()` closes the connection, which wakes a `follow` that is waiting at once, and returns
/// once the loop has ended: no task and no connection is left behind.
public final class EngineSessionController: Sendable {
    public typealias ClientFactory = @Sendable () throws(SiloError) -> any SiloClientProtocol

    private let clientFactory: ClientFactory
    private let followTimeoutMs: Int32
    private let reconnectBackoff: ReconnectPolicy

    private struct State: ~Copyable {
        var loop: Task<Void, Never>?
        var stopped = false
        var active: (any SiloClientProtocol)?
        var activeId: UInt64?
        var nextConnectionId: UInt64 = 0
        /// Set by `reconnectNow`: the next wait before connecting is skipped.
        var wakeRequested = false
        var waiter: (id: UInt64, continuation: CheckedContinuation<Void, Never>)?
        var nextWaiterId: UInt64 = 0
        /// The sleep that ends the current wait; cancelled when the wait ends another way.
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

    /// The client of the connection open now, if any.
    public var activeClient: (any SiloClientProtocol)? {
        state.withLock { $0.active }
    }

    public var isRunning: Bool {
        state.withLock { $0.loop != nil && !$0.stopped }
    }

    /// Starts the loop. Calling it while it runs does nothing.
    @MainActor
    public func start(delegate: EngineSessionDelegate) {
        state.withLock { s in
            guard s.loop == nil else { return }
            s.stopped = false
            let delegateBox = DelegateBox(delegate)
            s.loop = Task.detached { [self] in await self.run(delegateBox) }
        }
    }

    /// Ends the loop and closes the connection. Returns once the loop has ended.
    public func stop() async {
        let (loop, client, waiter) = state.withLock { s in
            s.stopped = true
            let taken = (s.loop, s.active, s.waiter?.continuation)
            s.loop = nil
            s.active = nil
            s.activeId = nil
            s.waiter = nil
            s.timer?.cancel()
            s.timer = nil
            return taken
        }
        loop?.cancel()
        client?.close()
        waiter?.resume()
        await loop?.value
    }

    /// Connects again now, without waiting out the rest of a backoff.
    public func reconnectNow() {
        let waiter = state.withLock { s in
            s.wakeRequested = true
            let w = s.waiter?.continuation
            s.waiter = nil
            s.timer?.cancel()
            s.timer = nil
            return w
        }
        waiter?.resume()
    }

    /// Closes the open connection and connects again, at once or after the backoff: for a
    /// call that found the connection broken while `follow` was still waiting on it.
    public func restartConnection(immediately: Bool = true) {
        let client = state.withLock { s in
            if immediately { s.wakeRequested = true }
            return s.active
        }
        client?.close()
    }

    // -----------------------------------------------------------------------------------------
    // The loop
    // -----------------------------------------------------------------------------------------

    /// Holds the delegate weakly, so a store that is gone ends nothing but receives nothing.
    private final class DelegateBox: Sendable {
        @MainActor weak var delegate: EngineSessionDelegate?
        @MainActor init(_ d: EngineSessionDelegate) { delegate = d }
    }

    private var isStopped: Bool {
        state.withLock { $0.stopped }
    }

    private func run(_ box: DelegateBox) async {
        var delay = reconnectBackoff.initial
        while !Task.isCancelled && !isStopped {
            let factory = clientFactory
            let opened = await OffMain.run { () throws(SiloError) -> any SiloClientProtocol in try factory() }
            let client: any SiloClientProtocol
            switch opened {
            case .failure(let error):
                await MainActor.run { box.delegate?.sessionDisconnected(error) }
                await wait(delay)
                delay = reconnectBackoff.next(after: delay)
                continue
            case .success(let c):
                client = c
            }
            let connectionId: UInt64? = state.withLock { s in
                guard !s.stopped else { return nil }
                s.active = client
                s.nextConnectionId += 1
                s.activeId = s.nextConnectionId
                s.wakeRequested = false
                return s.nextConnectionId
            }
            guard let connectionId else {
                client.close()
                break
            }
            delay = reconnectBackoff.initial
            let connection = EngineConnection(id: connectionId, client: client)
            await MainActor.run { box.delegate?.sessionConnected(connection) }

            let ended = await follow(connection, box)
            state.withLock { s in
                if s.activeId == connectionId {
                    s.active = nil
                    s.activeId = nil
                }
            }
            client.close()
            if Task.isCancelled || isStopped { break }
            await MainActor.run { box.delegate?.sessionDisconnected(ended) }
            // An evicted session connects again at once: the engine is there.
            if ended.code != .sessionEvicted {
                await wait(delay)
                delay = reconnectBackoff.next(after: delay)
            }
        }
    }

    /// Follows until a call fails, and returns its failure. Every failure of `follow` ends the
    /// connection: the next one starts from the whole state.
    private func follow(_ connection: EngineConnection, _ box: DelegateBox) async -> SiloError {
        let client = connection.client
        let timeout = followTimeoutMs
        while true {
            if Task.isCancelled || isStopped { return .failed(.handleClosed, message: "stopped") }
            let result = await OffMain.run { () throws(SiloError) -> FollowResult in try client.follow(timeoutMs: timeout) }
            switch result {
            case .success(let r):
                if Task.isCancelled || isStopped { return .failed(.handleClosed, message: "stopped") }
                await MainActor.run { box.delegate?.sessionFollowed(r, connection: connection.id) }
            case .failure(let error):
                return error
            }
        }
    }

    /// Waits `delay`, or less if `reconnectNow` or `stop` is called.
    private func wait(_ delay: Duration) async {
        let skip = state.withLock { s in
            let skip = s.wakeRequested || s.stopped || delay <= .zero
            s.wakeRequested = false
            return skip
        }
        if skip || Task.isCancelled { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let id: UInt64? = state.withLock { s in
                if s.wakeRequested || s.stopped {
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
