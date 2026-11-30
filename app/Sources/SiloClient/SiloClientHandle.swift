internal import CSiloClient
import Foundation
import Synchronization

/// One `SiloClient` handle of `libsilo_client`, closed at most once: by `close()` or when the
/// object goes away.
///
/// The lock guards only whether the handle is open. No call to the library runs under it, so
/// `close()` returns at once even while another thread waits in `silo_engine_follow`: the library
/// wakes that call, which then fails with `handleClosed`.
public final class SiloClientHandle: Sendable {
    private enum State {
        case open(UInt64)
        case closed(UInt64)
    }

    private let state: Mutex<State>

    private init(raw: UInt64) {
        state = Mutex(.open(raw))
    }

    /// A handle with a raw id the library may never have issued, for tests of its refusals.
    static func wrapping(raw: UInt64) -> SiloClientHandle {
        SiloClientHandle(raw: raw)
    }

    /// Connects to the engine whose data directory is `dataDirectory` and opens a session. The
    /// library must be started (`SiloLibrary`).
    public static func open(dataDirectory: String) throws(SiloError) -> SiloClientHandle {
        var raw: UInt64 = 0
        let status = LargeStack.run { withSiloStr(dataDirectory) { silo_client_open($0, &raw) } }
        try checkStatus(status)
        return SiloClientHandle(raw: raw)
    }

    deinit {
        close()
    }

    /// The raw id to pass to the library. A closed handle still passes its id: the library
    /// answers `handleClosed` for it, as it does for a close on another thread mid-call.
    var raw: UInt64 {
        state.withLock { s in
            switch s {
            case .open(let raw), .closed(let raw): raw
            }
        }
    }

    public var isClosed: Bool {
        state.withLock { s in
            if case .closed = s { return true }
            return false
        }
    }

    /// Closes the handle, once. Later calls do nothing.
    public func close() {
        let toClose: UInt64? = state.withLock { s in
            guard case .open(let raw) = s else { return nil }
            s = .closed(raw)
            return raw
        }
        guard let raw = toClose else { return }
        // A library already stopped closed the handle itself; its status is freed and dropped.
        let status = silo_client_close(raw)
        var message = status.message
        freeBuffer(&message)
    }
}

/// Calls `body` with `text` as a borrowed `SiloStr`, valid during the call only.
func withSiloStr<R>(_ text: String, _ body: (SiloStr) throws -> R) rethrows -> R {
    var copy = text
    return try copy.withUTF8 { bytes in
        try bytes.withMemoryRebound(to: CChar.self) { chars in
            try body(SiloStr(ptr: chars.baseAddress, len: chars.count))
        }
    }
}

/// Calls `body` with `texts` as borrowed `SiloStr`s, all valid during the call only.
func withSiloStrs<R>(_ texts: [String], _ body: (UnsafeBufferPointer<SiloStr>) throws -> R) rethrows -> R {
    var bytes: [CChar] = []
    var ranges: [Range<Int>] = []
    for t in texts {
        let start = bytes.count
        bytes.append(contentsOf: t.utf8.map { CChar(bitPattern: $0) })
        ranges.append(start..<bytes.count)
    }
    return try bytes.withUnsafeBufferPointer { all in
        let strs = ranges.map { r in
            SiloStr(ptr: r.isEmpty ? all.baseAddress : all.baseAddress.map { $0 + r.lowerBound }, len: r.count)
        }
        return try strs.withUnsafeBufferPointer { try body($0) }
    }
}
