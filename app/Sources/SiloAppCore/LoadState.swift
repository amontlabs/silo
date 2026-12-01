import SiloClient
import Synchronization

/// Where one read of the engine stands. A value once read is kept while it is read again and
/// when a later read fails, so a refresh never blanks what is shown. A read the engine cannot do
/// yet shows as unsupported, never as empty data.
public struct LoadState<Value: Sendable & Equatable>: Equatable, Sendable {
    /// The last value read, if any.
    public var value: Value?
    public var isLoading: Bool
    /// Why the last read failed, if it did.
    public var error: SiloError?
    /// Set when the engine answered `not_supported_in_mvp`: the text says so to the person.
    public var unsupportedReason: String?

    public init(value: Value? = nil, isLoading: Bool = false, error: SiloError? = nil, unsupportedReason: String? = nil) {
        self.value = value
        self.isLoading = isLoading
        self.error = error
        self.unsupportedReason = unsupportedReason
    }

    public static var idle: LoadState { LoadState() }

    /// A read started.
    mutating func begin() {
        isLoading = true
    }

    /// A read was dropped: its answer is not kept.
    mutating func abandon() {
        isLoading = false
    }

    /// A read answered.
    mutating func finish(_ result: Result<Value, SiloError>) {
        isLoading = false
        switch result {
        case .success(let v):
            value = v
            error = nil
            unsupportedReason = nil
        case .failure(let e) where e.code == .notSupportedInMvp:
            value = nil
            error = nil
            unsupportedReason = e.userMessage
        case .failure(let e):
            error = e
        }
    }
}

/// A cache that keeps the `capacity` most recently used entries. Reading an entry counts as a
/// use. The order of use is kept apart from the values, so a read from a view marks it used
/// without changing anything a view observes.
///
/// It is a value: a change to one copy is copied first (copy on write), so it never reaches
/// another copy. A read of a copy that shares the order with another before either changed
/// marks the entry used in both; only the order of use is shared, never a value.
public struct LRUCache<Key: Hashable & Sendable, Value: Sendable & Equatable>: Equatable, Sendable {
    public let capacity: Int
    private var values: [Key: Value] = [:]
    private var recency = Recency()

    /// The keys, least recently used first.
    private final class Recency: Sendable {
        let order = Mutex<[Key]>([])

        func touch(_ key: Key) {
            order.withLock { o in
                if let i = o.firstIndex(of: key) { o.remove(at: i) }
                o.append(key)
            }
        }

        func copy() -> Recency {
            let c = Recency()
            let order = self.order.withLock { $0 }
            c.order.withLock { $0 = order }
            return c
        }
    }

    /// Gives this copy an order of its own before it changes.
    private mutating func ownRecency() {
        if !isKnownUniquelyReferenced(&recency) { recency = recency.copy() }
    }

    public init(capacity: Int) {
        self.capacity = max(capacity, 1)
    }

    public static func == (a: LRUCache, b: LRUCache) -> Bool {
        a.capacity == b.capacity && a.values == b.values
    }

    public var count: Int { values.count }
    public var keys: [Key] { recency.order.withLock { $0 } }

    /// The value, which counts as a use.
    public subscript(key: Key) -> Value? {
        guard let v = values[key] else { return nil }
        recency.touch(key)
        return v
    }

    public mutating func set(_ key: Key, _ value: Value) {
        ownRecency()
        values[key] = value
        recency.touch(key)
        let evicted: [Key] = recency.order.withLock { o in
            guard o.count > capacity else { return [] }
            let drop = Array(o.prefix(o.count - capacity))
            o.removeFirst(drop.count)
            return drop
        }
        for key in evicted { values.removeValue(forKey: key) }
    }

    /// Changes one value in place, which counts as a use.
    public mutating func update(_ key: Key, default value: Value, _ change: (inout Value) -> Void) {
        var v = values[key] ?? value
        change(&v)
        set(key, v)
    }

    public mutating func removeAll(where shouldRemove: (Key) -> Bool = { _ in true }) {
        ownRecency()
        let gone = values.keys.filter(shouldRemove)
        for key in gone { values.removeValue(forKey: key) }
        let goneSet = Set(gone)
        recency.order.withLock { $0.removeAll { goneSet.contains($0) } }
    }

    /// Changes every value in place, without counting as a use.
    public mutating func mapValues(_ transform: (Value) -> Value) {
        for (key, v) in values { values[key] = transform(v) }
    }
}

/// The lines of one computer's record the app holds: sorted by `seq`, each `seq` once, at most
/// `capacity` of them (the newest).
public struct RecordLog: Equatable, Sendable {
    public static let capacity = 10_000

    public private(set) var lines: [RecordLine] = []
    /// Lines were left out to stay within `capacity`.
    public private(set) var isTruncated = false

    public init(lines: [RecordLine] = []) {
        merge(lines)
    }

    /// Whether this log and `other` hold the same lines byte for byte, including the truncation
    /// flag. Swift's `String ==` treats canonically equivalent Unicode sequences as equal; this
    /// compares raw UTF-8 bytes so a re-read that changes only encoding counts as a change.
    public func sameBytes(as other: RecordLog?) -> Bool {
        guard let other, isTruncated == other.isTruncated, lines.count == other.lines.count else {
            return false
        }
        let sameStorage = lines.withUnsafeBufferPointer { a in
            other.lines.withUnsafeBufferPointer { b in a.baseAddress == b.baseAddress }
        }
        if sameStorage { return true }
        for (a, b) in zip(lines, other.lines) {
            if a != b || !a.raw.utf8.elementsEqual(b.raw.utf8) { return false }
        }
        return true
    }

    /// Adds `new`; a line already held is replaced by the newer read of it.
    public mutating func merge(_ new: [RecordLine]) {
        guard !new.isEmpty else { return }
        var bySeq: [UInt64: RecordLine] = Dictionary(lines.map { ($0.seq, $0) }, uniquingKeysWith: { _, b in b })
        for line in new { bySeq[line.seq] = line }
        var merged = bySeq.values.sorted { $0.seq < $1.seq }
        if merged.count > Self.capacity {
            merged.removeFirst(merged.count - Self.capacity)
            isTruncated = true
        }
        lines = merged
    }

    public var lastTimeNs: Int64? { lines.last?.timeNs }
}

/// How each operation of one history ended, as `follow` said: the most recent `capacity`.
public struct CompletedOps: Equatable, Sendable {
    public static let capacity = 2_048

    private var outcomes: [UInt64: OperationOutcome] = [:]
    private var order: [UInt64] = []

    public init() {}

    public subscript(op: UInt64) -> OperationOutcome? { outcomes[op] }
    public var count: Int { outcomes.count }
    public var isEmpty: Bool { outcomes.isEmpty }
    public var values: [OperationOutcome] { order.compactMap { outcomes[$0] } }

    mutating func record(_ op: UInt64, _ outcome: OperationOutcome) {
        if outcomes.updateValue(outcome, forKey: op) == nil { order.append(op) }
        if order.count > Self.capacity {
            let drop = order.prefix(order.count - Self.capacity)
            for op in drop { outcomes.removeValue(forKey: op) }
            order.removeFirst(drop.count)
        }
    }
}

/// Which receipt a cached detail is.
public enum ReceiptKey: Hashable, Sendable {
    case receipt(UInt64)
    case between(computer: UInt64, from: UInt64, to: UInt64)
}

/// Which list of receipts was read.
public struct ReceiptQueryKey: Hashable, Sendable {
    public let computer: UInt64
    public let sinceNs: Int64?
    public let untilNs: Int64?

    public init(computer: UInt64, sinceNs: Int64? = nil, untilNs: Int64? = nil) {
        self.computer = computer
        self.sinceNs = sinceNs
        self.untilNs = untilNs
    }
}

/// Which diff a cached list of changes is.
public struct DiffKey: Hashable, Sendable {
    public let computer: UInt64
    public let from: UInt64
    public let to: UInt64

    public init(computer: UInt64, from: UInt64, to: UInt64) {
        self.computer = computer
        self.from = from
        self.to = to
    }
}
