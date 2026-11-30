import SiloClient

/// Where one read of the engine stands. A read the engine cannot do yet shows as
/// `unsupported`, never as empty data.
public enum LoadState<Value: Sendable & Equatable>: Equatable, Sendable {
    case idle
    case loading
    case loaded(Value)
    /// The engine answered `not_supported_in_mvp`; the text says so to the person.
    case unsupported(String)
    case failed(SiloError)

    public var value: Value? {
        if case .loaded(let v) = self { return v }
        return nil
    }

    public var isLoading: Bool {
        if case .loading = self { return true }
        return false
    }

    /// The state a read's answer leads to.
    public init(_ result: Result<Value, SiloError>) {
        switch result {
        case .success(let v): self = .loaded(v)
        case .failure(let e) where e.code == .notSupportedInMvp: self = .unsupported(e.userMessage)
        case .failure(let e): self = .failed(e)
        }
    }
}

/// A cache that keeps the `capacity` most recently used entries.
public struct LRUCache<Key: Hashable & Sendable, Value: Sendable & Equatable>: Equatable, Sendable {
    public let capacity: Int
    private var values: [Key: Value] = [:]
    /// Least recently used first.
    private var order: [Key] = []

    public init(capacity: Int) {
        self.capacity = max(capacity, 1)
    }

    public var count: Int { values.count }
    public var keys: [Key] { order }

    /// The value, without counting as a use: views read it while they draw.
    public func peek(_ key: Key) -> Value? {
        values[key]
    }

    public subscript(key: Key) -> Value? {
        values[key]
    }

    public mutating func set(_ key: Key, _ value: Value) {
        if values.updateValue(value, forKey: key) != nil {
            order.removeAll { $0 == key }
        }
        order.append(key)
        while order.count > capacity {
            let evicted = order.removeFirst()
            values.removeValue(forKey: evicted)
        }
    }

    public mutating func removeAll() {
        values.removeAll()
        order.removeAll()
    }

    /// Changes every value in place, keeping the order.
    public mutating func mapValues(_ transform: (Value) -> Value) {
        for key in order {
            if let v = values[key] { values[key] = transform(v) }
        }
    }
}

/// The lines of one computer's record the app holds: sorted by `seq`, each `seq` once, at most
/// `capacity` of them (the newest).
public struct RecordLog: Equatable, Sendable {
    public static let capacity = 10_000

    public private(set) var lines: [RecordLine] = []

    public init(lines: [RecordLine] = []) {
        merge(lines)
    }

    /// Adds `new`; a line already held is replaced by the newer read of it.
    public mutating func merge(_ new: [RecordLine]) {
        guard !new.isEmpty else { return }
        var bySeq: [UInt64: RecordLine] = Dictionary(lines.map { ($0.seq, $0) }, uniquingKeysWith: { _, b in b })
        for line in new { bySeq[line.seq] = line }
        var merged = bySeq.values.sorted { $0.seq < $1.seq }
        if merged.count > Self.capacity { merged.removeFirst(merged.count - Self.capacity) }
        lines = merged
    }

    public var lastTimeNs: Int64? { lines.last?.timeNs }
}

/// Which receipt a cached detail is.
public enum ReceiptKey: Hashable, Sendable {
    case receipt(UInt64)
    case between(computer: UInt64, from: UInt64, to: UInt64)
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
