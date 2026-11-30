internal import CSiloClient
import Foundation

/// One `SiloClient` handle of `libsilo_client`, closed at most once: by `close()`, by
/// `SiloLibrary.shutdown()`, or when the object goes away.
///
/// The lock guards only the handle's own state. No call to the library runs under it, so
/// `close()` returns at once even while another thread waits in `silo_engine_follow`: the library
/// wakes that call, which then fails with `handleClosed`. A second `close()` waits for the first
/// to finish, so once any `close()` has returned the library refuses every call on the handle.
public final class SiloClientHandle: @unchecked Sendable {
    private enum State {
        case open(UInt64)
        case closing
        case closed
    }

    // `cond` guards every stored property below it.
    private let cond = NSCondition()
    private var state: State
    /// Events were applied by the library and not handed to the caller whole: the next
    /// `follow` says `resync`, until a `snapshot` succeeds. `resyncGeneration` moves on at every
    /// mark, so a snapshot clears only a mark made before it began.
    private var owesResync = false
    private var resyncMarks: UInt64 = 0
    /// Where the last `follow` found the state, for a `resync` that does not reach the library.
    private var lastHistory = HistoryId(hi: 0, lo: 0)
    private var lastSeq: UInt64 = 0

    private init(raw: UInt64) {
        state = .open(raw)
    }

    /// A handle with a raw id the library may never have issued, for tests of its refusals.
    static func wrapping(raw: UInt64) -> SiloClientHandle {
        let handle = SiloClientHandle(raw: raw)
        SiloLibrary.register(handle, raw: raw)
        return handle
    }

    /// Connects to the engine whose data directory is `dataDirectory` and opens a session. The
    /// library must be started (`SiloLibrary`).
    public static func open(dataDirectory: String) throws(SiloError) -> SiloClientHandle {
        try SiloLibrary.withActiveCall { () throws(SiloError) -> SiloClientHandle in
            var raw: UInt64 = 0
            let status = try LargeStack.run { withSiloStr(dataDirectory) { silo_client_open($0, &raw) } }
            SiloLibrary.afterCall()
            try checkStatus(status)
            let handle = SiloClientHandle(raw: raw)
            SiloLibrary.register(handle, raw: raw)
            return handle
        }
    }

    deinit {
        close()
    }

    /// The raw id to pass to the library, or `handleClosed` once the handle is closing.
    func openRaw() throws(SiloError) -> UInt64 {
        cond.lock()
        defer { cond.unlock() }
        guard case .open(let raw) = state else { throw .failed(.handleClosed, message: "handle_closed") }
        return raw
    }

    public var isClosed: Bool {
        cond.lock()
        defer { cond.unlock() }
        if case .open = state { return false }
        return true
    }

    /// Closes the handle, once. A call while another close runs waits for it.
    public func close() {
        cond.lock()
        switch state {
        case .closed:
            cond.unlock()
            return
        case .closing:
            while case .closing = state { cond.wait() }
            cond.unlock()
            return
        case .open:
            state = .closing
            cond.unlock()
        }
        SiloLibrary.close(ObjectIdentifier(self))
        cond.lock()
        state = .closed
        cond.broadcast()
        cond.unlock()
    }

    /// Moves an open handle to `.closing` for `SiloLibrary.shutdown()`, which then closes it
    /// in the library and calls `finishClose()`. False when another thread is closing it, or
    /// it is closed.
    func claimClose() -> Bool {
        cond.lock()
        defer { cond.unlock() }
        guard case .open = state else { return false }
        state = .closing
        return true
    }

    func finishClose() {
        cond.lock()
        defer { cond.unlock() }
        state = .closed
        cond.broadcast()
    }

    // -----------------------------------------------------------------------------------------
    // What `follow` owes the caller
    // -----------------------------------------------------------------------------------------

    /// Whether the next `follow` must say `resync`, and where the state last was.
    var pendingResync: (history: HistoryId, seq: UInt64)? {
        cond.lock()
        defer { cond.unlock() }
        return owesResync ? (lastHistory, lastSeq) : nil
    }

    func noteFollow(history: HistoryId, seq: UInt64) {
        cond.lock()
        defer { cond.unlock() }
        lastHistory = history
        lastSeq = seq
    }

    /// The caller does not hold the library's state: the next `follow` says `resync`.
    func markOwesResync() {
        cond.lock()
        defer { cond.unlock() }
        owesResync = true
        resyncMarks &+= 1
    }

    /// The marks made so far, read before a snapshot asks the library for the state.
    func resyncGeneration() -> UInt64 {
        cond.lock()
        defer { cond.unlock() }
        return resyncMarks
    }

    /// A snapshot begun at `generation` was handed out whole: the mark goes, unless another
    /// was made since.
    func clearResyncIfUnchanged(since generation: UInt64) {
        cond.lock()
        defer { cond.unlock() }
        if resyncMarks == generation { owesResync = false }
    }
}

/// Calls `body` with `text` as a borrowed `SiloStr`, valid during the call only. Its pointer is
/// never NULL, even for empty text: `{NULL, 0}` means "none" to some calls.
func withSiloStr<R>(_ text: String, _ body: (SiloStr) throws -> R) rethrows -> R {
    try text.utf8CString.withUnsafeBufferPointer { chars in
        // The last byte is the 0 the C string ends with, which the text does not count.
        try body(SiloStr(ptr: chars.baseAddress, len: chars.count - 1))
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
    // One byte more, so the pointer of every text, even an empty one, points into the buffer.
    bytes.append(0)
    return try bytes.withUnsafeBufferPointer { all in
        let strs = ranges.map { r in
            SiloStr(ptr: all.baseAddress.map { $0 + r.lowerBound }, len: r.count)
        }
        return try strs.withUnsafeBufferPointer { try body($0) }
    }
}
