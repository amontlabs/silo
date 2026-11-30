internal import CSiloClient
import Foundation
import Synchronization

/// The process-wide start and stop of `libsilo_client`: `silo_client_init` before any call,
/// `silo_client_deinit` at the end.
///
/// The app starts it once with `ensureInitialized()`, which does nothing when it is started
/// already. Tests start and stop it with `initialize()` and `shutdown()`, and `shutdown()` fails
/// when the library found a handle or a buffer still open.
public enum SiloLibrary {
    private static let started = Mutex<Bool>(false)

    /// Frees of a buffer the library refused. Each is a bug of this module: tests check it
    /// stays 0.
    static let refusedFrees = Atomic<Int>(0)

    /// Starts the library if it is not started.
    public static func ensureInitialized() throws(SiloError) {
        try started.withLock { (isStarted: inout Bool) throws(SiloError) in
            guard !isStarted else { return }
            try checkStatus(silo_client_init())
            isStarted = true
        }
    }

    /// Starts the library. Starting it twice is `alreadyInitialized`.
    public static func initialize() throws(SiloError) {
        try started.withLock { (isStarted: inout Bool) throws(SiloError) in
            try checkStatus(silo_client_init())
            isStarted = true
        }
    }

    /// Stops the library: every handle still open is closed and every buffer freed. Fails with
    /// `leftOpen` when there were some, and with `notInitialized` when it was not started.
    public static func shutdown() throws(SiloError) {
        try started.withLock { (isStarted: inout Bool) throws(SiloError) in
            let status = silo_client_deinit()
            // Stopped, whatever the status says: a stopped library is started again by init.
            if status.code == Int32(SILO_OK.rawValue) || status.code == Int32(SILO_LEFT_OPEN.rawValue) {
                isStarted = false
            }
            try checkStatus(status)
        }
    }

    public static var isInitialized: Bool {
        started.withLock { $0 }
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
