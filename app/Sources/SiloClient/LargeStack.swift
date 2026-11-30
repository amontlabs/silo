import Darwin
import Foundation

/// Runs calls of `libsilo_client` on a thread with a stack of its own.
///
/// The library decodes the engine's answers in place, on the stack: a read takes more than the
/// 512 KB of a secondary thread, the stack Swift's tasks and Dispatch's queues run on. Each call
/// therefore runs on a thread made for it, with a stack of `size` bytes. Code already on such a
/// thread runs in place.
public enum LargeStack {
    static let size = 16 << 20

    static let noThread = SiloError.failed(.outOfMemory, message: "could not create worker thread")

    /// Whether the current thread's stack is large enough for the library.
    static var onLargeStack: Bool {
        pthread_get_stacksize_np(pthread_self()) >= size
    }

    /// Runs `body` on a thread with a large stack while the caller waits, and returns what it
    /// returned. Fails with `outOfMemory` when no thread can be made; `body` then never ran.
    static func run<R>(_ body: () -> R) throws(SiloError) -> R {
        if onLargeStack { return body() }
        let ran: Result<R, SiloError> = withoutActuallyEscaping(body) { body in
            let box = Box<R>()
            let job = Job { box.value = body() }
            guard let thread = spawn(job, detached: false) else { return .failure(noThread) }
            pthread_join(thread, nil)
            guard let value = box.value else { preconditionFailure("the call's thread returned no result") }
            return .success(value)
        }
        return try ran.get()
    }

    /// Runs `work` on a thread with a large stack without holding up the caller's thread, for
    /// callers in Swift's concurrency, whose threads must never wait on a call of the engine.
    public static func runAsync<T: Sendable>(_ work: @Sendable @escaping () throws(SiloError) -> T) async throws(SiloError) -> T {
        let result: Result<T, SiloError> = await withCheckedContinuation { continuation in
            let job = Job {
                continuation.resume(returning: Result { () throws(SiloError) -> T in try work() })
            }
            if spawn(job, detached: true) == nil {
                continuation.resume(returning: .failure(noThread))
            }
        }
        return try result.get()
    }

    private final class Box<R> {
        var value: R?
    }

    /// What a thread runs. The thread lets go of `work` as soon as it ran.
    private final class Job {
        var work: (() -> Void)?

        init(_ work: @escaping () -> Void) {
            self.work = work
        }
    }

    /// Starts a thread with a large stack that runs `job`, or returns nil when none can be made.
    private static func spawn(_ job: Job, detached: Bool) -> pthread_t? {
        var attr = pthread_attr_t()
        guard pthread_attr_init(&attr) == 0 else { return nil }
        defer { pthread_attr_destroy(&attr) }
        guard pthread_attr_setstacksize(&attr, size) == 0 else { return nil }
        if detached {
            guard pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED) == 0 else { return nil }
        }
        let context = Unmanaged.passRetained(job).toOpaque()
        var thread: pthread_t?
        let created = pthread_create(&thread, &attr, { context in
            let job = Unmanaged<Job>.fromOpaque(context).takeRetainedValue()
            let work = job.work
            job.work = nil
            work?()
            return nil
        }, context)
        guard created == 0, let thread else {
            Unmanaged<Job>.fromOpaque(context).release()
            return nil
        }
        return thread
    }
}
