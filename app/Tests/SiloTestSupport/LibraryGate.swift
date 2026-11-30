import Testing

/// One suite at a time for `libsilo_client`, across every test target of the package.
///
/// SwiftPM runs every test target in one process, and Swift Testing runs suites side by side.
/// The library is started and stopped once per process (`SiloLibrary.initialize()` and
/// `shutdown()`): a suite that stops it while another suite's connection reconnects, or checks
/// it is stopped while another starts it again, fails for a reason of neither. Every suite that
/// starts or stops the library takes this trait on its outermost `@Suite`, and runs whole while
/// it holds the gate.
///
/// The trait is not recursive: it is taken once, around the suite it is on, and the suites
/// nested in it run inside. A nested suite must not take it again: the gate is not reentrant.
public struct LibraryGate: SuiteTrait, TestScoping {
    public var isRecursive: Bool { false }

    public func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        await Self.lock.acquire()
        do {
            try await function()
        } catch {
            await Self.lock.release()
            throw error
        }
        await Self.lock.release()
    }

    static let lock = AsyncLock()
}

extension Trait where Self == LibraryGate {
    /// Runs the suite while no other suite that starts or stops `libsilo_client` runs.
    public static var libraryGate: LibraryGate { LibraryGate() }
}

/// A lock a task waits for without holding up a thread. Waiters get it in the order they came.
actor AsyncLock {
    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        guard held else {
            held = true
            return
        }
        // `release` hands the lock over to the first waiter: it stays held.
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        precondition(held, "the library gate was released while not held")
        if waiters.isEmpty {
            held = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}
