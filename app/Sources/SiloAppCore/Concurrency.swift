import SiloClient

/// Lets at most `limit` calls run at once; the others wait their turn, first come first served.
/// Every call of the engine runs on a thread of its own (`LargeStack.runAsync`), never on the
/// main actor or on a thread of Swift's pool, and this bounds how many such threads there are.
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

    /// Runs `work` once a place is free, on a thread with a large stack.
    func run<T: Sendable>(_ work: @Sendable @escaping () throws(SiloError) -> T) async -> Result<T, SiloError> {
        await acquire()
        let result: Result<T, SiloError>
        do {
            result = .success(try await LargeStack.runAsync(work))
        } catch {
            result = .failure(error)
        }
        release()
        return result
    }
}

/// Runs one call of the engine on a thread with a large stack, without a limit: for the loop
/// that follows the engine, which makes one call at a time.
func offMain<T: Sendable>(_ work: @Sendable @escaping () throws(SiloError) -> T) async -> Result<T, SiloError> {
    do {
        return .success(try await LargeStack.runAsync(work))
    } catch {
        return .failure(error)
    }
}
