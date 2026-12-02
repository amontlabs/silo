import Darwin
import SiloClient
import Synchronization

/// The number of one read the store asked of the engine. Numbers are given by the store in
/// order and never twice, not even after a wipe, a drop or a new connection, so an answer is
/// tied to the one read that asked for it.
struct ReadNumber: Hashable, Sendable, Comparable {
    let value: UInt64

    static func < (a: ReadNumber, b: ReadNumber) -> Bool { a.value < b.value }
}

/// What asking for a read does.
enum ReadAsk: Equatable, Sendable {
    /// Read `number` now; `full` asks for the whole of a record.
    case start(ReadNumber, full: Bool)
    /// A read is under way: wait for `number`, which starts once it answered.
    case wait(ReadNumber)

    /// The read whose end answers this ask.
    var number: ReadNumber {
        switch self {
        case .start(let n, _), .wait(let n): n
        }
    }
}

/// What a read's answer that was kept leads to.
enum ReadSettled: Equatable, Sendable {
    /// Nothing more is under way.
    case done
    /// Read `number` now, as the next one asked.
    case startNext(ReadNumber, full: Bool)
}

/// Where one read of the engine stands: what the last read answered, and which read is under
/// way. A value once read is kept while it is read again and when a later read fails, so a
/// refresh never blanks what is shown. A read the engine cannot do yet shows as unsupported,
/// never as empty data.
///
/// At most one read of an entry is under way at a time; one asked meanwhile waits as the next,
/// and every ask made while that next waits joins it. Only the answer of the read under way is
/// kept (`OneLiveReadPerKey`, `NoOlderAnswerKept`), so an older answer never replaces a newer.
public struct LoadState<Value: Sendable & Equatable>: Equatable, Sendable {
    /// What the last read kept said.
    public enum Answer: Equatable, Sendable {
        case value(Value)
        /// The last read failed; `kept` is the value read before it, if any.
        case failed(SiloError, kept: Value?)
        /// The engine answered `not_supported_in_mvp`: the text says so to the person.
        case unsupported(reason: String)
    }

    /// The read under way, and the one asked to follow it.
    enum Reading: Equatable, Sendable {
        case one(ReadNumber)
        /// `next` starts once the first answered. `full` is whether any ask it holds asked for
        /// the whole of a record.
        case oneThenAgain(ReadNumber, next: ReadNumber, full: Bool)

        /// The read whose answer is kept.
        var current: ReadNumber {
            switch self {
            case .one(let n), .oneThenAgain(let n, _, _): n
            }
        }
    }

    public private(set) var answer: Answer?
    private(set) var reading: Reading?

    public init() {}

    /// An entry that holds `value` and reads nothing.
    public init(value: Value) {
        answer = .value(value)
    }

    /// An entry that holds `answer` and reads nothing.
    public init(answer: Answer) {
        self.answer = answer
    }

    public static var idle: LoadState { LoadState() }

    public var isLoading: Bool { reading != nil }

    /// The last value read, if any: kept when a later read failed.
    public var value: Value? {
        switch answer {
        case .value(let v): v
        case .failed(_, let kept): kept
        case .unsupported, nil: nil
        }
    }

    /// Why the last read failed, if it did.
    public var error: SiloError? {
        if case .failed(let e, _) = answer { return e }
        return nil
    }

    /// Set when the engine answered `not_supported_in_mvp`.
    public var unsupportedReason: String? {
        if case .unsupported(let reason) = answer { return reason }
        return nil
    }

    /// A read is asked. `number` gives a new read number, and is called only when one is needed.
    mutating func ask(full: Bool, number: () -> ReadNumber) -> ReadAsk {
        switch reading {
        case nil:
            let n = number()
            reading = .one(n)
            return .start(n, full: full)
        case .one(let n):
            let m = number()
            reading = .oneThenAgain(n, next: m, full: full)
            return .wait(m)
        case .oneThenAgain(let n, let m, let f):
            // A whole read asked once stays asked, whatever is asked after it.
            reading = .oneThenAgain(n, next: m, full: f || full)
            return .wait(m)
        }
    }

    /// Read `number` answered `result`. Kept only when `number` is the read under way; nil when
    /// the answer is dropped and nothing changed.
    mutating func settle(_ number: ReadNumber, _ result: Result<Value, SiloError>) -> ReadSettled? {
        guard let reading, reading.current == number else { return nil }
        switch result {
        case .success(let v):
            answer = .value(v)
        case .failure(let e) where e.code == .notSupportedInMvp:
            answer = .unsupported(reason: e.userMessage)
        case .failure(let e):
            answer = .failed(e, kept: value)
        }
        switch reading {
        case .one:
            self.reading = nil
            return .done
        case .oneThenAgain(_, let m, let f):
            self.reading = .one(m)
            return .startNext(m, full: f)
        }
    }

    /// Every read under way or asked is dropped: their answers are not kept. Returns their
    /// numbers, so whoever waits on them is told. What was read stays.
    mutating func abandon() -> [ReadNumber] {
        defer { reading = nil }
        switch reading {
        case nil: return []
        case .one(let n): return [n]
        case .oneThenAgain(let n, let m, _): return [n, m]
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

    /// The value, without counting as a use.
    func peek(_ key: Key) -> Value? { values[key] }

    /// Sets `key` to `value`, which counts as a use, and returns the values evicted to stay
    /// within `capacity`. An entry for which `protecting` is true is never evicted: the cache
    /// then holds more than `capacity` only while more than `capacity` entries are protected.
    @discardableResult
    public mutating func set(_ key: Key, _ value: Value, protecting: (Value) -> Bool = { _ in false }) -> [Value] {
        ownRecency()
        values[key] = value
        recency.touch(key)
        let values = self.values
        let evicted: [Key] = recency.order.withLock { o in
            guard o.count > capacity else { return [] }
            var over = o.count - capacity
            var drop: [Key] = []
            for k in o where over > 0 && k != key {
                guard let v = values[k], !protecting(v) else { continue }
                drop.append(k)
                over -= 1
            }
            let dropped = Set(drop)
            o.removeAll { dropped.contains($0) }
            return drop
        }
        return evicted.compactMap { self.values.removeValue(forKey: $0) }
    }

    /// Removes the entries whose key `shouldRemove` names, and returns their values.
    @discardableResult
    public mutating func removeAll(where shouldRemove: (Key) -> Bool = { _ in true }) -> [Value] {
        ownRecency()
        let gone = values.keys.filter(shouldRemove)
        let removed = gone.compactMap { values.removeValue(forKey: $0) }
        let goneSet = Set(gone)
        recency.order.withLock { $0.removeAll { goneSet.contains($0) } }
        return removed
    }

    /// Changes every value in place, without counting as a use.
    mutating func modifyAll(_ change: (inout Value) -> Void) {
        for key in Array(values.keys) { change(&values[key]!) }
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
    /// compares raw UTF-8 bytes so a re-read that changes only encoding counts as a change. A
    /// line is decoded from its bytes alone (`RecordLine.decode(line:)`), so the same bytes are
    /// the same line.
    public func sameBytes(as other: RecordLog?) -> Bool {
        guard let other, isTruncated == other.isTruncated, lines.count == other.lines.count else {
            return false
        }
        let sameStorage = lines.withUnsafeBufferPointer { a in
            other.lines.withUnsafeBufferPointer { b in a.baseAddress == b.baseAddress }
        }
        if sameStorage { return true }
        for (a, b) in zip(lines, other.lines) {
            if a.seq != b.seq || !Self.sameBytes(a.raw, b.raw) { return false }
        }
        return true
    }

    /// Whether two texts are the same bytes. Text that shares its storage, as a line kept from
    /// one read to the next does, is the same at once; other text is compared with `memcmp`, not
    /// one byte at a time, so comparing every line held stays cheap however long the lines are.
    public static func sameBytes(_ a: String, _ b: String) -> Bool {
        let (x, y) = (a.utf8, b.utf8)
        guard x.count == y.count else { return false }
        guard !x.isEmpty else { return true }
        let compared = x.withContiguousStorageIfAvailable { p in
            y.withContiguousStorageIfAvailable { q in
                p.baseAddress == q.baseAddress || memcmp(p.baseAddress!, q.baseAddress!, p.count) == 0
            }
        }
        if let compared, let compared { return compared }
        return x.elementsEqual(y)
    }

    /// Adds `new`; a line already held is replaced by the newer read of it. Returns whether the
    /// lines held changed: a line was added, or one held was read again with other bytes. Only
    /// the lines of `new` are compared, so a read that brings one line costs one line, however
    /// many the log holds.
    @discardableResult
    public mutating func merge(_ new: [RecordLine]) -> Bool {
        guard !new.isEmpty else { return false }
        var bySeq: [UInt64: RecordLine] = Dictionary(lines.map { ($0.seq, $0) }, uniquingKeysWith: { _, b in b })
        var changed = false
        for line in new {
            if let held = bySeq.updateValue(line, forKey: line.seq) {
                if !changed, !Self.sameBytes(held.raw, line.raw) { changed = true }
            } else {
                changed = true
            }
        }
        var merged = bySeq.values.sorted { $0.seq < $1.seq }
        if merged.count > Self.capacity {
            merged.removeFirst(merged.count - Self.capacity)
            isTruncated = true
        }
        lines = merged
        return changed
    }

    /// The seq of the last line held: a read that goes on from here asks for the lines past it.
    public var lastSeq: UInt64? { lines.last?.seq }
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

/// How an action the store sent ended, as far as the store knows.
public enum ActionOutcome: Equatable, Sendable {
    /// On its way, or waiting for the operation it started.
    case pending
    /// The engine carried it out: it changed nothing, or its operation finished done.
    case succeeded
    /// The engine or the library refused it, or its operation finished with this failure.
    case failed(SiloError)
    /// It may or may not have been carried out: the connection or the history went before
    /// the store could tell.
    case unknown
}

/// How each action the store sent ended, by the id `perform` returned: the most recent
/// `capacity`.
public struct ActionOutcomes: Equatable, Sendable {
    public static let capacity = 256

    private var outcomes: [UInt64: ActionOutcome] = [:]
    private var order: [UInt64] = []

    public init() {}

    public subscript(action: UInt64) -> ActionOutcome? { outcomes[action] }
    public var count: Int { outcomes.count }

    /// The actions still pending.
    var pending: [UInt64] { order.filter { outcomes[$0] == .pending } }

    mutating func record(_ action: UInt64, _ outcome: ActionOutcome) {
        if outcomes.updateValue(outcome, forKey: action) == nil { order.append(action) }
        if order.count > Self.capacity {
            let drop = order.prefix(order.count - Self.capacity)
            for id in drop { outcomes.removeValue(forKey: id) }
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
