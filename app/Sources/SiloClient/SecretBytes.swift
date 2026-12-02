import Darwin
import Foundation

/// A secret's value, held in memory of its own that is wiped when it is handed to the engine,
/// when `wipe()` is called and when it is freed.
///
/// It is never a `String`, never copied by the type itself, and never printed: its description
/// and its mirror show no byte of it. The bytes live in one allocation that never moves, so no
/// copy of them is left behind unwiped, as a growing `Array` or `Data` would leave.
///
/// A value is used once. It starts unfilled, is filled by one write that returns, and is spent
/// for good once it is handed to the engine or wiped, or when a write throws. Only a filled value
/// of at least one byte is ever handed on.
public final class SecretBytes: @unchecked Sendable {
    private enum Phase {
        /// Zeros, never written: no secret yet.
        case unfilled
        /// Written by a write that returned: the secret.
        case filled
        /// Handed on, wiped or broken by a write that threw: zeros, and never a secret again.
        case spent
    }

    // `lock` guards `storage`'s bytes and `phase`. `storage` itself never changes. The lock is
    // recursive, so `isWiped` and `count` can be read inside `withUnsafeBytes` and
    // `withMutableBytes`.
    private let lock = NSRecursiveLock()
    private let storage: UnsafeMutableRawBufferPointer
    private var phase = Phase.unfilled

    /// `count` zero bytes, to fill with `withMutableBytes`. Until then they are no secret, and
    /// are refused if handed on.
    public init(count: Int) {
        storage = UnsafeMutableRawBufferPointer.allocate(byteCount: max(count, 0), alignment: 1)
        storage.initializeMemory(as: UInt8.self, repeating: 0)
    }

    /// A copy of `bytes`, filled when there is at least one. The caller wipes its own copy.
    public convenience init(copying bytes: some Collection<UInt8>) {
        self.init(count: bytes.count)
        _ = storage.initializeMemory(as: UInt8.self, from: bytes)
        if storage.count > 0 { phase = .filled }
    }

    deinit {
        Self.zero(storage)
        storage.deallocate()
    }

    /// The number of bytes, which stays the same after a wipe.
    public var count: Int { storage.count }

    /// Whether the bytes are no secret: never filled, or spent.
    public var isWiped: Bool {
        lock.withLock { phase != .filled }
    }

    /// Reads the bytes. The pointer is valid only inside `body`.
    public func withUnsafeBytes<R, E: Error>(_ body: (UnsafeRawBufferPointer) throws(E) -> R) throws(E) -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(UnsafeRawBufferPointer(storage))
    }

    /// Writes the bytes in place. The pointer is valid only inside `body`.
    ///
    /// The value is filled only once `body` returns, and only if it holds at least one byte. If
    /// `body` throws, or spends the value itself, the bytes are wiped and the value is spent. A
    /// spent value is never written again: `body` gets no bytes, and the value stays spent.
    public func withMutableBytes<R, E: Error>(_ body: (UnsafeMutableRawBufferPointer) throws(E) -> R) throws(E) -> R {
        lock.lock()
        defer { lock.unlock() }
        guard phase != .spent else {
            return try body(UnsafeMutableRawBufferPointer(start: nil, count: 0))
        }
        do throws(E) {
            let result = try body(storage)
            // `body` may have spent the value itself, through `wipe()` or `consumeAndWipe`: it
            // stays spent, and anything written after that is wiped.
            if phase == .spent {
                Self.zero(storage)
            } else if storage.count > 0 {
                phase = .filled
            }
            return result
        } catch {
            Self.zero(storage)
            phase = .spent
            throw error
        }
    }

    /// Hands the bytes to `body`, then wipes them, all under the lock, so no other thread writes
    /// them between the call and the wipe. The value is spent after, whatever `body` does. A
    /// value not filled is refused with `invalidArgument` and `body` never runs: zeros are never
    /// handed on as a secret.
    func consumeAndWipe<R>(_ body: (UnsafeMutableRawBufferPointer) throws(SiloError) -> R) throws(SiloError) -> R {
        lock.lock()
        defer {
            Self.zero(storage)
            phase = .spent
            lock.unlock()
        }
        switch phase {
        case .unfilled: throw .failed(.invalidArgument, message: "secret was never filled")
        case .spent: throw .failed(.invalidArgument, message: "secret was already wiped")
        case .filled: return try body(storage)
        }
    }

    /// Sets every byte to zero, in a way the compiler cannot leave out. The value is spent.
    public func wipe() {
        lock.lock()
        defer { lock.unlock() }
        Self.zero(storage)
        phase = .spent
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
