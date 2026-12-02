import SiloClient

/// Where a receipt's lines lie in the records the app holds, cut as the engine cuts them
/// (`engine/src/loop/server.zig`, `receiptAcross`): a receipt is bounded by the lines of the
/// checkpoints taken at its ends, and one that starts on a computer this one was forked from
/// holds, oldest first, that computer's lines after its start up to the checkpoint the fork on
/// the way down was made from, those of every computer below it up to the checkpoint its own
/// fork was made from, and this computer's up to its end.
public struct ReceiptCut: Hashable, Sendable {
    /// The lines of one computer's record in the receipt: after `afterSeq` (from the record's
    /// first line when nil), up to and with `throughSeq`.
    public struct Segment: Hashable, Sendable {
        public let computer: UInt64
        public let afterSeq: UInt64?
        public let throughSeq: UInt64

        public init(computer: UInt64, afterSeq: UInt64?, throughSeq: UInt64) {
            self.computer = computer
            self.afterSeq = afterSeq
            self.throughSeq = throughSeq
        }

        public func contains(_ line: RecordLine) -> Bool {
            if let afterSeq, line.seq <= afterSeq { return false }
            return line.seq <= throughSeq
        }
    }

    /// Oldest first. The last is the computer the receipt ends on; those before it are of the
    /// computers it was forked from.
    public let segments: [Segment]

    /// What can be said of a receipt from the records held.
    public enum Outcome: Hashable, Sendable {
        case cut(ReceiptCut)
        /// The record of this computer is needed and not held.
        case needsRecord(UInt64)
        /// The records held do not say: a line it needs is not held, or the computer a fork was
        /// made from is not known.
        case unknown
        /// The span is not one the engine makes a receipt of: `from` is a checkpoint of no
        /// computer on the way up, or taken of one after the fork was made.
        case notOnTheWay
    }

    /// Where a computer came from.
    public enum Origin: Hashable, Sendable {
        /// Set up from nothing.
        case setUp
        /// Forked from `computer` at its checkpoint `checkpoint`.
        case fork(computer: UInt64, checkpoint: UInt64)
        /// What the app holds does not say.
        case unknown
    }

    /// A checkpoint taken, and the line of the record that says so. A line that says a computer
    /// went back to a checkpoint bounds no receipt.
    struct Mark {
        let checkpoint: UInt64
        let seq: UInt64
    }

    static func takenMarks(_ log: RecordLog) -> [Mark] {
        log.lines.compactMap { line in
            guard line.is == .fact, line.kind == .event(.computerCheckpoint), line.taken == true,
                  let cp = line.fields["checkpoint"]?.uint64Value
            else { return nil }
            return Mark(checkpoint: cp, seq: line.seq)
        }
    }

    /// Cuts `span` of `computer`. `log` gives a computer's record when it is held; `origin` where
    /// a computer came from.
    public static func of(
        span: ReceiptSpan, computer: UInt64, log: (UInt64) -> RecordLog?, origin: (UInt64) -> Origin
    ) -> Outcome {
        guard let target = log(computer) else { return .needsRecord(computer) }
        let marks = takenMarks(target)
        guard let toIndex = marks.firstIndex(where: { $0.checkpoint == span.to }) else { return .unknown }
        let toMark = marks[toIndex]
        guard let from = span.from else {
            // With older lines cut, a first mark held may not be the record's first. A line the
            // app cannot read between the mark before and this one may be a mark itself, which
            // the receipt would start at; one before the mark before cannot change where it starts.
            if toIndex == 0 && target.isTruncated { return .unknown }
            let after = toIndex > 0 ? marks[toIndex - 1].seq : nil
            let start = after.map { RecordPosition(seq: $0, sub: 0) }
            let end = RecordPosition(seq: toMark.seq, sub: 0)
            if target.unreadable.contains(where: { u in (start.map { u.position > $0 } ?? true) && u.position < end }) {
                return .unknown
            }
            return .cut(ReceiptCut(segments: [Segment(computer: computer, afterSeq: after, throughSeq: toMark.seq)]))
        }
        if let f = marks.first(where: { $0.checkpoint == from }) {
            guard f.seq <= toMark.seq else { return .notOnTheWay }
            return .cut(ReceiptCut(segments: [Segment(computer: computer, afterSeq: f.seq, throughSeq: toMark.seq)]))
        }
        // `from` may be on a computer this one was forked from. A record cut short, or holding a
        // line the app cannot read, may have lost its line.
        if target.mayLackLines { return .unknown }
        var segments = [Segment(computer: computer, afterSeq: nil, throughSeq: toMark.seq)]
        var child = computer
        var walked: Set<UInt64> = [computer]
        // The checkpoint the child was forked at when its parent did not take it: the parent
        // holds it from a computer above it, which it was forked from at that checkpoint or a
        // later one, since checkpoints are numbered in the order they are taken.
        var through: UInt64?
        while true {
            let parentId: UInt64
            let forkPoint: UInt64
            switch origin(child) {
            // The top of the lineage, and `from` was not on the way.
            case .setUp: return .notOnTheWay
            case .unknown: return .unknown
            case .fork(let c, let cp):
                parentId = c
                forkPoint = cp
            }
            // The checkpoint the child holds, which this parent took or holds in turn.
            if let cp = through, cp > forkPoint { return .notOnTheWay }
            let held = through ?? forkPoint
            guard walked.insert(parentId).inserted else { return .unknown }
            guard let parent = log(parentId) else { return .needsRecord(parentId) }
            let parentMarks = takenMarks(parent)
            let fromMark = parentMarks.first { $0.checkpoint == from }
            if let forkMark = parentMarks.first(where: { $0.checkpoint == held }) {
                if held == from { break }
                if let f = fromMark {
                    // Taken after the fork: the fork never had what came after it.
                    guard f.seq <= forkMark.seq else { return .notOnTheWay }
                    segments.append(Segment(computer: parentId, afterSeq: f.seq, throughSeq: forkMark.seq))
                    break
                }
                if parent.mayLackLines { return .unknown }
                segments.append(Segment(computer: parentId, afterSeq: nil, throughSeq: forkMark.seq))
                through = nil
            } else {
                if parent.mayLackLines { return .unknown }
                // None of the parent's lines is on the way, and a checkpoint it took is after.
                if fromMark != nil { return .notOnTheWay }
                through = held
            }
            child = parentId
        }
        return .cut(ReceiptCut(segments: segments.reversed()))
    }

    /// Where a computer came from: as the state shown says, else as the `computer_added` line
    /// of its record says, when either is held.
    @MainActor
    public static func origin(of computer: UInt64, store: SiloStore) -> Origin {
        if let row = store.projection?.computer(computer) {
            return origin(parentComputer: row.parentComputer, parentCheckpoint: row.parentCheckpoint)
        }
        return origin(record: store.recordsByComputer[computer]?.value, of: computer)
    }

    /// Where `computer` came from, as the `computer_added` line of its record says, read by its
    /// two parent fields alone, as the engine's `originOf` reads them
    /// (`engine/src/loop/server.zig`). Where the engine turns to something else, the app holds
    /// nothing it could turn to, so where the computer came from is not known: a line that names
    /// neither field sends the engine to its state, which no longer holds the computer when the
    /// app reads its record, and a fork recorded by protocol v1, which names its checkpoint and
    /// not the computer it was forked from, sends it to the other records. A parent named in
    /// part, one that is the computer itself, or one that is not a number is damage.
    static func origin(record: RecordLog?, of computer: UInt64) -> Origin {
        guard let added = record?.lines.first(where: { $0.is == .fact && $0.kind.rawValue == "computer_added" }),
              let parent = ParentField(added.fields["parent_computer"]),
              let checkpoint = ParentField(added.fields["parent_checkpoint"])
        else { return .unknown }
        switch (checkpoint, parent) {
        case (.none, .absent), (.none, .none):
            return .setUp
        case (.id(let cp), .id(let pc)):
            return pc == computer ? .unknown : .fork(computer: pc, checkpoint: cp)
        case (.absent, _), (.none, .id), (.id, .none), (.id, .absent):
            return .unknown
        }
    }

    /// A parent field of a `computer_added` line, as the engine's `idField` reads it.
    private enum ParentField {
        case absent
        case none
        case id(UInt64)

        /// Nil for damage: anything but null or a number above zero that fits a signed 64-bit
        /// integer, as the engine reads JSON numbers.
        init?(_ value: JSONValue?) {
            switch value {
            case nil: self = .absent
            case .null?: self = .none
            case .int(let n)? where n > 0: self = .id(UInt64(n))
            case .uint(let n)? where n > 0 && n <= UInt64(Int64.max): self = .id(n)
            default: return nil
            }
        }
    }

    static func origin(parentComputer: UInt64?, parentCheckpoint: UInt64?) -> Origin {
        switch (parentComputer, parentCheckpoint) {
        case (nil, nil): .setUp
        case (let pc?, let cp?): .fork(computer: pc, checkpoint: cp)
        default: .unknown
        }
    }

    /// Cuts `span` of `computer` from what `store` holds.
    @MainActor
    public static func of(span: ReceiptSpan, computer: UInt64, store: SiloStore) -> Outcome {
        of(span: span, computer: computer,
           log: { store.recordsByComputer[$0]?.value },
           origin: { origin(of: $0, store: store) })
    }

    /// The computers above `computer` by forks, nearest first, as far as the state shown names
    /// them. A computer dropped since ends the walk.
    @MainActor
    public static func ancestors(of computer: UInt64, store: SiloStore) -> [UInt64] {
        var out: [UInt64] = []
        var seen: Set<UInt64> = [computer]
        var at = computer
        while let parent = store.projection?.computer(at)?.parentComputer, seen.insert(parent).inserted {
            out.append(parent)
            guard store.projection?.computer(parent) != nil else { break }
            at = parent
        }
        return out
    }
}
