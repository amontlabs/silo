import Dispatch
import SiloClient
import Synchronization

/// The queue every call of the engine runs on. A call blocks its thread until the engine
/// answers, so it never runs on the main actor or on a thread of Swift's cooperative pool, which
/// must never wait: it runs on a worker thread of this queue, in whose 512 KiB stack the library
/// fits.
private let clientIO = DispatchQueue(label: "dev.silo.client-io", qos: .userInitiated, attributes: .concurrent)

/// Runs `work` on `clientIO` and resumes the caller with what it returned.
private func onClientIO<T: Sendable>(_ work: @Sendable @escaping () throws(SiloError) -> T) async -> Result<T, SiloError> {
    await withCheckedContinuation { continuation in
        clientIO.async {
            continuation.resume(returning: Result { () throws(SiloError) -> T in try work() })
        }
    }
}

/// The calls of one connection, one at a time, in a fixed order: every action asked before any
/// read still waiting, and within each kind first come first served.
///
/// The library carries out one call of a handle at a time (`call_mutex` in `c.zig`), so calls
/// sent to it at once would only wait on its lock, each holding a thread, in an order the lock
/// does not keep. Here they wait in this queue instead, and one thread at a time carries them
/// out: an action the person asked for never waits behind reads asked before it, only behind
/// the call already being carried out.
public final class CallQueue: Sendable {
    /// Which kind a call is: an action goes before every read waiting.
    public enum Kind: Sendable {
        case action
        case read
    }

    private typealias Job = @Sendable () -> Void

    private struct Waiting: ~Copyable {
        /// A thread is carrying out the calls.
        var busy = false
        var actions: [Job] = []
        var reads: [Job] = []
        /// The next action and read in `actions` and `reads`; those before were taken.
        var nextAction = 0
        var nextRead = 0

        mutating func take() -> Job? {
            if nextAction < actions.count {
                defer { nextAction += 1; trim() }
                return actions[nextAction]
            }
            if nextRead < reads.count {
                defer { nextRead += 1; trim() }
                return reads[nextRead]
            }
            busy = false
            return nil
        }

        /// Drops the jobs taken once the queue is empty, so it never grows with the calls made.
        private mutating func trim() {
            if nextAction == actions.count {
                actions.removeAll(keepingCapacity: true)
                nextAction = 0
            }
            if nextRead == reads.count {
                reads.removeAll(keepingCapacity: true)
                nextRead = 0
            }
        }
    }

    private let waiting = Mutex(Waiting())

    public init() {}

    /// How many calls wait for their turn, not counting the one being carried out.
    var waitingCount: Int {
        waiting.withLock { ($0.actions.count - $0.nextAction) + ($0.reads.count - $0.nextRead) }
    }

    /// Carries out `work` off the caller's thread once every call before it in the queue's
    /// order is done, and returns what it returned. The call joins the queue before this
    /// suspends, so calls asked one after the other on one actor keep their order.
    public func submit<T: Sendable>(
        _ kind: Kind, isolation: isolated (any Actor)? = #isolation,
        _ work: @Sendable @escaping () throws(SiloError) -> T
    ) async -> Result<T, SiloError> {
        await withCheckedContinuation(isolation: isolation) { continuation in
            append(kind) {
                continuation.resume(returning: Result { () throws(SiloError) -> T in try work() })
            }
        }
    }

    /// Puts `work` in the queue now, without suspending, and returns the call it joined as:
    /// its answer can be waited for later. Calls put in one after the other, from one thread
    /// or one actor, are carried out in that order within their kind.
    public func enqueue<T: Sendable>(
        _ kind: Kind, _ work: @Sendable @escaping () throws(SiloError) -> T
    ) -> QueuedCall<T> {
        let call = QueuedCall<T>()
        append(kind) { call.answer(Result { () throws(SiloError) -> T in try work() }) }
        return call
    }

    private func append(_ kind: Kind, _ job: @escaping Job) {
        let first = waiting.withLock { w -> Bool in
            switch kind {
            case .action: w.actions.append(job)
            case .read: w.reads.append(job)
            }
            guard !w.busy else { return false }
            w.busy = true
            return true
        }
        if first { clientIO.async { self.drain() } }
    }

    /// Carries out the calls in order until none is left.
    private func drain() {
        while let job = waiting.withLock({ $0.take() }) {
            job()
        }
    }
}

/// A call put in a `CallQueue`: its answer once the call is carried out. Every call in the queue
/// is carried out, a call of a closed handle too, which the library answers at once: so every
/// wait on `value` returns.
public final class QueuedCall<T: Sendable>: Sendable {
    private enum State {
        case waiting([CheckedContinuation<Result<T, SiloError>, Never>])
        case answered(Result<T, SiloError>)
    }

    private let state = Mutex(State.waiting([]))

    init() {}

    /// The call's answer, once it was carried out.
    public var value: Result<T, SiloError> {
        get async {
            await withCheckedContinuation { continuation in
                let answered = state.withLock { s -> Result<T, SiloError>? in
                    switch s {
                    case .answered(let result):
                        return result
                    case .waiting(var waiters):
                        waiters.append(continuation)
                        s = .waiting(waiters)
                        return nil
                    }
                }
                if let answered { continuation.resume(returning: answered) }
            }
        }
    }

    fileprivate func answer(_ result: Result<T, SiloError>) {
        let waiters = state.withLock { s -> [CheckedContinuation<Result<T, SiloError>, Never>] in
            guard case .waiting(let waiters) = s else { return [] }
            s = .answered(result)
            return waiters
        }
        for waiter in waiters { waiter.resume(returning: result) }
    }
}

/// Runs one call of the engine off the caller's thread, outside any connection's queue: for the
/// session, which opens a connection and follows it one call at a time.
func offMain<T: Sendable>(_ work: @Sendable @escaping () throws(SiloError) -> T) async -> Result<T, SiloError> {
    await onClientIO(work)
}
