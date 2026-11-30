import Darwin
import Foundation

/// A secret's value, held in memory of its own that is wiped when it is handed to the engine,
/// when `wipe()` is called and when it is freed.
///
/// It is never a `String`, never copied by the type itself, and never printed: its description
/// and its mirror show no byte of it. The bytes live in one allocation that never moves, so no
/// copy of them is left behind unwiped, as a growing `Array` or `Data` would leave.
public final class SecretBytes: @unchecked Sendable {
    // `lock` guards `storage`'s bytes and `wiped`. `storage` itself never changes. The lock is
    // recursive, so `isWiped` and `count` can be read inside `withUnsafeBytes`.
    private let lock = NSRecursiveLock()
    private let storage: UnsafeMutableRawBufferPointer
    /// True until bytes are written: zeros never filled in, or wiped, are never a secret.
    private var wiped = true

    /// `count` zero bytes, to fill with `withMutableBytes`. Until then they count as wiped, and
    /// are refused if handed on.
    public init(count: Int) {
        storage = UnsafeMutableRawBufferPointer.allocate(byteCount: max(count, 0), alignment: 1)
        storage.initializeMemory(as: UInt8.self, repeating: 0)
    }

    /// A copy of `bytes`. The caller wipes its own copy.
    public convenience init(copying bytes: some Collection<UInt8>) {
        self.init(count: bytes.count)
        _ = storage.initializeMemory(as: UInt8.self, from: bytes)
        wiped = false
    }

    deinit {
        Self.zero(storage)
        storage.deallocate()
    }

    /// The number of bytes, which stays the same after a wipe.
    public var count: Int { storage.count }

    /// Whether the bytes were wiped, or never written, since they were last written.
    public var isWiped: Bool {
        lock.withLock { wiped }
    }

    /// Reads the bytes. The pointer is valid only inside `body`.
    public func withUnsafeBytes<R, E: Error>(_ body: (UnsafeRawBufferPointer) throws(E) -> R) throws(E) -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(UnsafeRawBufferPointer(storage))
    }

    /// Writes the bytes in place. The pointer is valid only inside `body`.
    public func withMutableBytes<R, E: Error>(_ body: (UnsafeMutableRawBufferPointer) throws(E) -> R) throws(E) -> R {
        lock.lock()
        defer { lock.unlock() }
        wiped = false
        return try body(storage)
    }

    /// Hands the bytes to `body`, then wipes them, all under the lock, so no other thread writes
    /// them between the call and the wipe. Bytes already wiped are refused with
    /// `invalidArgument` and `body` never runs: zeros are never handed on as a secret.
    func consumeAndWipe<R>(_ body: (UnsafeMutableRawBufferPointer) throws(SiloError) -> R) throws(SiloError) -> R {
        lock.lock()
        defer {
            Self.zero(storage)
            wiped = true
            lock.unlock()
        }
        guard !wiped else { throw .failed(.invalidArgument, message: "secret was already wiped") }
        return try body(storage)
    }

    /// Sets every byte to zero, in a way the compiler cannot leave out.
    public func wipe() {
        lock.lock()
        defer { lock.unlock() }
        Self.zero(storage)
        wiped = true
    }

    private static func zero(_ buffer: UnsafeMutableRawBufferPointer) {
        guard let base = buffer.baseAddress, buffer.count > 0 else { return }
        _ = memset_s(base, buffer.count, 0, buffer.count)
    }
}

extension SecretBytes: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "SecretBytes(\(count) bytes, hidden)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .class) }
}
