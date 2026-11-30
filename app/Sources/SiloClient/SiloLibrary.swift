internal import CSiloClient
import Foundation
import Synchronization

/// The process-wide start and stop of `libsilo_client`: `silo_client_init` before any call,
/// `silo_client_deinit` at the end.
///
/// The app starts it once with `ensureInitialized()`, which does nothing when it is started
/// already. Tests start and stop it with `initialize()` and `shutdown()`.
///
/// Every call into the library runs inside `withActiveCall`, from before the call until every
/// buffer it returned is copied and freed. `shutdown()` closes every handle still open, which
/// wakes the calls waiting on them, waits until no call is active, and only then stops the
/// library: no buffer is freed by the library while this module still reads it, and no buffer
/// of a library started again is freed by a call of the one before.
public enum SiloLibrary {
    enum State {
        case uninitialized
        case initialized
        case shuttingDown
    }

    /// The library's state, the calls under way and the handles open. `cond` guards the rest.
    final class Gate: @unchecked Sendable {
        let cond = NSCondition()
        var state = State.uninitialized
        var activeCalls = 0
        var handles: [ObjectIdentifier: (raw: UInt64, handle: WeakHandle)] = [:]
    }

    struct WeakHandle {
        weak var handle: SiloClientHandle?
    }

    static let gate = Gate()

    /// Frees of a buffer the library refused. Each is a bug of this module: tests check it
    /// stays 0.
    static let refusedFrees = Atomic<Int>(0)

    /// Called in every call after the library returned and before its buffers are read, for a
    /// test that holds a call there.
    static let afterCallHook = Mutex<(@Sendable () -> Void)?>(nil)

    static func afterCall() {
        let hook = afterCallHook.withLock { $0 }
        hook?()
    }

    /// Starts the library if it is not started.
    public static func ensureInitialized() throws(SiloError) {
        try start(failIfStarted: false)
    }

    /// Starts the library. Starting it twice is `alreadyInitialized`.
    public static func initialize() throws(SiloError) {
        try start(failIfStarted: true)
    }

    private static func start(failIfStarted: Bool) throws(SiloError) {
        let g = gate
        g.cond.lock()
        defer { g.cond.unlock() }
        while g.state == .shuttingDown { g.cond.wait() }
        if g.state == .initialized {
            guard failIfStarted else { return }
            throw .failed(.alreadyInitialized, message: "already_initialized")
        }
        try checkStatus(silo_client_init())
        g.state = .initialized
        g.cond.broadcast()
    }

    /// Stops the library. Every handle still open is closed first, which wakes the calls that
    /// wait on it; the library is stopped once every call has returned and freed its buffers.
    /// Fails with `notInitialized` when it was not started, and with `leftOpen` when the library
    /// still found a handle or a buffer, which is a bug of this module.
    public static func shutdown() throws(SiloError) {
        let g = gate
        g.cond.lock()
        defer { g.cond.unlock() }
        while g.state == .shuttingDown { g.cond.wait() }
        guard g.state == .initialized else { throw .failed(.notInitialized, message: "not_initialized") }
        g.state = .shuttingDown
        while true {
            // A handle still open is closed by this stop, as its own `close()` would: through
            // `.closing`, so a `close()` on another thread waits until the library closed it.
            // A handle another thread is closing, or one going away, is left to that thread,
            // which removes its entry and wakes this one.
            var claimed: (id: ObjectIdentifier, raw: UInt64, handle: SiloClientHandle)?
            for (id, entry) in g.handles {
                if let handle = entry.handle.handle, handle.claimClose() {
                    claimed = (id, entry.raw, handle)
                    break
                }
            }
            if let c = claimed {
                g.cond.unlock()
                closeInLibrary(c.raw)
                g.cond.lock()
                g.handles.removeValue(forKey: c.id)
                g.cond.broadcast()
                g.cond.unlock()
                c.handle.finishClose()
                g.cond.lock()
                continue
            }
            if !g.handles.isEmpty || g.activeCalls > 0 {
                g.cond.wait()
                continue
            }
            break
        }
        // No call is active and none can start: the library frees nothing anyone still reads.
        let status = silo_client_deinit()
        g.state = .uninitialized
        g.cond.broadcast()
        try checkStatus(status)
    }

    public static var isInitialized: Bool {
        gate.cond.lock()
        defer { gate.cond.unlock() }
        return gate.state == .initialized
    }

    /// Runs `body`, a call into the library and the reading and freeing of what it returned,
    /// as an active call: `shutdown()` waits for it. Refused with `notInitialized` when the
    /// library is not started or is stopping.
    static func withActiveCall<R>(_ body: () throws(SiloError) -> R) throws(SiloError) -> R {
        let g = gate
        g.cond.lock()
        guard g.state == .initialized else {
            g.cond.unlock()
            throw .failed(.notInitialized, message: "not_initialized")
        }
        g.activeCalls += 1
        g.cond.unlock()
        defer {
            g.cond.lock()
            g.activeCalls -= 1
            g.cond.broadcast()
            g.cond.unlock()
        }
        return try body()
    }

    /// Records an open handle, so that `shutdown()` closes it. Called inside the active call
    /// that opened it; a handle made while the library is stopped has nothing to close.
    static func register(_ handle: SiloClientHandle, raw: UInt64) {
        gate.cond.lock()
        defer { gate.cond.unlock() }
        guard gate.state != .uninitialized else { return }
        gate.handles[ObjectIdentifier(handle)] = (raw, WeakHandle(handle: handle))
    }

    /// Closes the handle `id` in the library, for the thread that moved it to `.closing`. Its
    /// entry is removed only once the library closed it, so `shutdown()` waits for it. A close
    /// counts as an active call even while the library stops, so the library is never stopped
    /// under it. A handle the library never held, or one of a library since stopped, has
    /// nothing to close.
    static func close(_ id: ObjectIdentifier) {
        let g = gate
        g.cond.lock()
        guard let entry = g.handles[id] else {
            g.cond.unlock()
            return
        }
        guard g.state != .uninitialized else {
            g.handles.removeValue(forKey: id)
            g.cond.unlock()
            return
        }
        g.activeCalls += 1
        g.cond.unlock()
        closeInLibrary(entry.raw)
        g.cond.lock()
        g.handles.removeValue(forKey: id)
        g.activeCalls -= 1
        g.cond.broadcast()
        g.cond.unlock()
    }

    /// Called before every `silo_client_close`, for a test that holds a close there.
    static let beforeCloseHook = Mutex<(@Sendable () -> Void)?>(nil)

    private static func closeInLibrary(_ raw: UInt64) {
        let hook = beforeCloseHook.withLock { $0 }
        hook?()
        let status = silo_client_close(raw)
        var message = status.message
        freeBuffer(&message)
    }
}

// ---------------------------------------------------------------------------------------------
// Owned buffers and statuses
// ---------------------------------------------------------------------------------------------

var emptyBuf: SiloBuf { SiloBuf(ptr: nil, len: 0) }

/// Frees a buffer the library filled, once, and sets it to `{NULL, 0}`. A refused free returns
/// a status whose message is itself a buffer: that one is freed too.
func freeBuffer(_ buf: inout SiloBuf) {
    guard buf.ptr != nil else { return }
    var status = silo_buf_free(&buf)
    if status.code != Int32(SILO_OK.rawValue) {
        SiloLibrary.refusedFrees.add(1, ordering: .relaxed)
        // The library could not take the buffer back; it is not handed to it again.
        buf = emptyBuf
        if status.message.ptr != nil {
            let again = silo_buf_free(&status.message)
            if again.code != Int32(SILO_OK.rawValue) { SiloLibrary.refusedFrees.add(1, ordering: .relaxed) }
        }
    }
}

/// Copies the bytes of a buffer the library filled, then frees it. `{NULL, 0}` is no bytes.
func consumeBuffer(_ buf: inout SiloBuf) -> Data {
    defer { freeBuffer(&buf) }
    guard let ptr = buf.ptr, buf.len > 0 else { return Data() }
    return Data(bytes: ptr, count: buf.len)
}

/// Throws the failure a status names, after freeing its message, which it always frees, even on
/// success.
func checkStatus(_ status: SiloStatus) throws(SiloError) {
    var message = status.message
    let text = consumeBuffer(&message)
    guard status.code != Int32(SILO_OK.rawValue) else { return }
    throw SiloError.failed(
        SiloErrorCode(rawCode: status.code),
        message: String(decoding: text, as: UTF8.self))
}

/// The header's own numbers for every named code, read from the C module, so a test holds the
/// Swift table against them.
func headerErrorCodes() -> [(name: String, raw: Int32)] {
    let codes: [(String, CSiloClient.SiloErrorCode)] = [
        ("engine_unreachable", SILO_ENGINE_UNREACHABLE),
        ("version_unsupported", SILO_VERSION_UNSUPPORTED),
        ("unauthenticated", SILO_UNAUTHENTICATED),
        ("invalid_input", SILO_INVALID_INPUT),
        ("session_evicted", SILO_SESSION_EVICTED),
        ("number_too_low", SILO_NUMBER_TOO_LOW),
        ("content_differs", SILO_CONTENT_DIFFERS),
        ("source_full", SILO_SOURCE_FULL),
        ("table_full", SILO_TABLE_FULL),
        ("record_behind", SILO_RECORD_BEHIND),
        ("outcome_unknown", SILO_OUTCOME_UNKNOWN),
        ("not_allowed", SILO_NOT_ALLOWED),
        ("already_set_up", SILO_ALREADY_SET_UP),
        ("disk_too_small", SILO_DISK_TOO_SMALL),
        ("unknown_computer", SILO_UNKNOWN_COMPUTER),
        ("invalid_state", SILO_INVALID_STATE),
        ("operation_under_way", SILO_OPERATION_UNDER_WAY),
        ("cannot_drop_main", SILO_CANNOT_DROP_MAIN),
        ("computer_running", SILO_COMPUTER_RUNNING),
        ("invalid_host", SILO_INVALID_HOST),
        ("duplicate_secret_name", SILO_DUPLICATE_SECRET_NAME),
        ("empty_hosts", SILO_EMPTY_HOSTS),
        ("unknown_secret", SILO_UNKNOWN_SECRET),
        ("unknown_checkpoint", SILO_UNKNOWN_CHECKPOINT),
        ("unknown_link", SILO_UNKNOWN_LINK),
        ("port_busy", SILO_PORT_BUSY),
        ("expired", SILO_EXPIRED),
        ("unknown_port", SILO_UNKNOWN_PORT),
        ("not_supported_in_mvp", SILO_NOT_SUPPORTED_IN_MVP),
        ("unknown_receipt", SILO_UNKNOWN_RECEIPT),
        ("write_failed", SILO_WRITE_FAILED),
        ("state_damaged", SILO_STATE_DAMAGED),
        ("log_damaged", SILO_LOG_DAMAGED),
        ("driver_failed", SILO_DRIVER_FAILED),
        ("invalid_handle", SILO_INVALID_HANDLE),
        ("handle_closed", SILO_HANDLE_CLOSED),
        ("invalid_argument", SILO_INVALID_ARGUMENT),
        ("out_of_memory", SILO_OUT_OF_MEMORY),
        ("not_initialized", SILO_NOT_INITIALIZED),
        ("already_initialized", SILO_ALREADY_INITIALIZED),
        ("left_open", SILO_LEFT_OPEN),
        ("protocol_violation", SILO_PROTOCOL_VIOLATION),
        ("invalid_buffer", SILO_INVALID_BUFFER),
        ("socket_path_too_long", SILO_SOCKET_PATH_TOO_LONG),
    ]
    return codes.map { ($0.0, Int32($0.1.rawValue)) }
}
