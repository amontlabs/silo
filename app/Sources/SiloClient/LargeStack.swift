import Foundation

/// Runs calls of `libsilo_client` on a thread with a stack of its own.
///
/// The library decodes the engine's answers in place, on the stack: a read takes more than the
/// 512 KB of a secondary thread, the stack Swift's tasks and Dispatch's queues run on. Each call
/// therefore runs on a thread made for it, with a stack as large as a process's main thread
/// has twice over, while the caller waits.
enum LargeStack {
    static let size = 16 << 20

    /// Runs `body` on a thread with a stack of `size` bytes and returns what it returned.
    static func run<R>(_ body: () -> R) -> R {
        withoutActuallyEscaping(body) { body in
            let call = Call(body)
            let thread = Thread { call.run() }
            thread.stackSize = size
            thread.start()
            return call.result()
        }
    }

    /// The call and its result, handed between the caller's thread and the call's. The caller
    /// waits on `done` until the call's thread has set `value`, and reads it only then. The call
    /// lets go of `body` before it signals, since `body` must not outlive `run`'s caller.
    private final class Call<R>: @unchecked Sendable {
        private var body: (() -> R)?
        private var value: R?
        private let done = DispatchSemaphore(value: 0)

        init(_ body: @escaping () -> R) {
            self.body = body
        }

        func run() {
            if let body { value = body() }
            body = nil
            done.signal()
        }

        func result() -> R {
            done.wait()
            guard let value else { preconditionFailure("the call's thread returned no result") }
            return value
        }
    }
}
