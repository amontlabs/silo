import Dispatch
import SiloClient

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

/// Lets at most `limit` calls run at once; the others wait their turn, first come first served.
/// This bounds how many worker threads the calls of the engine hold at once.
actor AsyncLimiter {
    let limit: Int
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) {
        self.limit = max(limit, 1)
    }

    private func acquire() async {
        if running < limit {
            running += 1
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty {
            running -= 1
        } else {
            waiters.removeFirst().resume()
        }
    }

    /// Runs `work` off the caller's thread once a place is free.
    func run<T: Sendable>(_ work: @Sendable @escaping () throws(SiloError) -> T) async -> Result<T, SiloError> {
        await acquire()
        let result = await onClientIO(work)
        release()
        return result
    }
}

/// Runs one call of the engine off the caller's thread, without a limit: for the loop that
/// follows the engine, which makes one call at a time.
func offMain<T: Sendable>(_ work: @Sendable @escaping () throws(SiloError) -> T) async -> Result<T, SiloError> {
    await onClientIO(work)
}
