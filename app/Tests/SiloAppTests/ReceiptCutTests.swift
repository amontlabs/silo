import Foundation
import SiloClient
import Testing

@testable import SiloAppCore

/// The app cuts a receipt from the records it holds as the engine does (`receiptAcross` in
/// `engine/src/loop/server.zig`): by the lines of the checkpoints taken at its ends, across the
/// computers a fork descends from.
@Suite struct ReceiptCutTests {
    static let h = Wire.historyHex(1)

    /// A record built line by line: checkpoints taken or gone back to, and other lines.
    struct Builder {
        let computer: UInt64
        var lines: [RecordLine] = []

        init(_ computer: UInt64) {
            self.computer = computer
        }

        private mutating func add(_ kind: String, _ fields: [String: Any]) {
            let seq = UInt64(lines.count + 1)
            var fields = fields
            fields["computer_id"] = computer
            lines.append(Wire.recordLine(
                seq: seq, history: ReceiptCutTests.h, eventSeq: computer * 1000 + seq, computer: computer,
                timeNs: 1_764_000_000_000_000_000 + Int64(seq), kind: kind, fields: fields))
        }

        mutating func added(parentComputer: UInt64? = nil, parentCheckpoint: UInt64? = nil) {
            add("computer_added", [
                "name": "c\(computer)", "state": "setting_up", "network_mode": "open",
                "parent_computer": Wire.null(parentComputer), "parent_checkpoint": Wire.null(parentCheckpoint), "op": NSNull(),
            ])
        }

        mutating func taken(_ cp: UInt64) {
            add("computer_checkpoint", ["checkpoint": cp, "parent": NSNull(), "taken": true])
        }

        mutating func wentBack(_ cp: UInt64) {
            add("computer_checkpoint", ["checkpoint": cp, "parent": NSNull(), "taken": false])
        }

        mutating func work() {
            add("computer_state", ["state": "running"])
        }

        var log: RecordLog { RecordLog(lines: lines) }
        var lastSeq: UInt64 { UInt64(lines.count) }
    }

    static func cut(
        _ span: ReceiptSpan, of computer: UInt64, logs: [UInt64: RecordLog], origins: [UInt64: ReceiptCut.Origin]
    ) -> ReceiptCut.Outcome {
        ReceiptCut.of(span: span, computer: computer, log: { logs[$0] }, origin: { origins[$0] ?? .unknown })
    }

    @Test func aReceiptEndingAtACheckpointStartsAtTheOneTakenBefore() {
        var a = Builder(1)
        a.added()
        a.work()
        a.taken(10)
        a.work()
        a.wentBack(10)
        a.work()
        a.taken(11)
        let logs = [UInt64(1): a.log]
        let origins: [UInt64: ReceiptCut.Origin] = [1: .setUp]
        // The first receipt runs from the record's first line; a checkpoint gone back to bounds
        // nothing.
        #expect(Self.cut(ReceiptSpan(endingAt: 10), of: 1, logs: logs, origins: origins)
            == .cut(ReceiptCut(segments: [.init(computer: 1, afterSeq: nil, throughSeq: 3)])))
        #expect(Self.cut(ReceiptSpan(endingAt: 11), of: 1, logs: logs, origins: origins)
            == .cut(ReceiptCut(segments: [.init(computer: 1, afterSeq: 3, throughSeq: 7)])))
        #expect(Self.cut(ReceiptSpan(from: 10, to: 11), of: 1, logs: logs, origins: origins)
            == .cut(ReceiptCut(segments: [.init(computer: 1, afterSeq: 3, throughSeq: 7)])))
        // Backwards, or of a checkpoint not taken here.
        #expect(Self.cut(ReceiptSpan(from: 11, to: 10), of: 1, logs: logs, origins: origins) == .notOnTheWay)
        #expect(Self.cut(ReceiptSpan(endingAt: 99), of: 1, logs: logs, origins: origins) == .unknown)
        #expect(Self.cut(ReceiptSpan(endingAt: 10), of: 2, logs: logs, origins: origins) == .needsRecord(2))
    }

    /// A line the app cannot read may be a checkpoint it took: only one between the mark before
    /// and the receipt's last can move where the receipt starts.
    @Test func anUnreadableLineMattersOnlyBetweenTheMarksAroundTheStart() {
        var a = Builder(1)
        a.added()
        while a.lastSeq < 99 { a.work() }
        a.taken(10)
        while a.lastSeq < 199 { a.work() }
        a.taken(11)
        #expect(a.lines[99].seq == 100 && a.lines[199].seq == 200)
        func log(unreadableAt bad: UInt64) -> RecordLog {
            RecordLog(entries: a.lines.map { line in
                line.seq == bad
                    ? .unreadable(UnreadableRecordLine(seq: bad, after: nil, raw: "{}", reason: "RecordLine: no prev"))
                    : .line(line)
            })
        }
        let origins: [UInt64: ReceiptCut.Origin] = [1: .setUp]
        let early = [UInt64(1): log(unreadableAt: 3)]
        // Before #10's line: the receipt that ends at #11 still starts at #10.
        #expect(Self.cut(ReceiptSpan(endingAt: 11), of: 1, logs: early, origins: origins)
            == .cut(ReceiptCut(segments: [.init(computer: 1, afterSeq: 100, throughSeq: 200)])))
        // It may be a checkpoint before #10, where the receipt that ends at #10 would start.
        #expect(Self.cut(ReceiptSpan(endingAt: 10), of: 1, logs: early, origins: origins) == .unknown)
        // Between #10 and #11: the receipt that ends at #11 may start at it.
        #expect(Self.cut(ReceiptSpan(endingAt: 11), of: 1, logs: [1: log(unreadableAt: 150)], origins: origins) == .unknown)
        // After #11: it changes neither.
        a.work()
        let late = [UInt64(1): log(unreadableAt: 201)]
        #expect(Self.cut(ReceiptSpan(endingAt: 11), of: 1, logs: late, origins: origins)
            == .cut(ReceiptCut(segments: [.init(computer: 1, afterSeq: 100, throughSeq: 200)])))
    }

    /// Base takes #10 and #11, then #12 after the fork; the fork, made at #11, takes #20. A
    /// grandchild made at the fork's #20 takes #30.
    static func lineage() -> (logs: [UInt64: RecordLog], origins: [UInt64: ReceiptCut.Origin], seqs: [String: UInt64]) {
        var base = Builder(1)
        base.added()
        base.taken(10)
        base.work()
        base.taken(11)
        let fork11 = base.lastSeq
        base.work()
        base.taken(12)
        var fork = Builder(2)
        fork.added(parentComputer: 1, parentCheckpoint: 11)
        fork.work()
        fork.taken(20)
        var grand = Builder(3)
        grand.added(parentComputer: 2, parentCheckpoint: 20)
        grand.work()
        grand.taken(30)
        return (
            [1: base.log, 2: fork.log, 3: grand.log],
            [1: .setUp, 2: .fork(computer: 1, checkpoint: 11), 3: .fork(computer: 2, checkpoint: 20)],
            ["base10": 2, "base11": fork11, "fork20": fork.lastSeq, "grand30": grand.lastSeq])
    }

    @Test func aSpanFromAnAncestorHoldsTheLinesOfEveryComputerOnTheWay() {
        let (logs, origins, seqs) = Self.lineage()
        // From base's #10 to the fork's #20: base after #10 up to #11, then the fork up to #20.
        #expect(Self.cut(ReceiptSpan(from: 10, to: 20), of: 2, logs: logs, origins: origins)
            == .cut(ReceiptCut(segments: [
                .init(computer: 1, afterSeq: seqs["base10"], throughSeq: seqs["base11"]!),
                .init(computer: 2, afterSeq: nil, throughSeq: seqs["fork20"]!),
            ])))
        // From the fork point itself: only the fork's lines.
        #expect(Self.cut(ReceiptSpan(from: 11, to: 20), of: 2, logs: logs, origins: origins)
            == .cut(ReceiptCut(segments: [.init(computer: 2, afterSeq: nil, throughSeq: seqs["fork20"]!)])))
        // Two forks down.
        #expect(Self.cut(ReceiptSpan(from: 10, to: 30), of: 3, logs: logs, origins: origins)
            == .cut(ReceiptCut(segments: [
                .init(computer: 1, afterSeq: seqs["base10"], throughSeq: seqs["base11"]!),
                .init(computer: 2, afterSeq: nil, throughSeq: seqs["fork20"]!),
                .init(computer: 3, afterSeq: nil, throughSeq: seqs["grand30"]!),
            ])))
    }

    @Test func aCheckpointOffTheWayIsRefusedAsTheEngineRefusesIt() {
        var (logs, origins, _) = Self.lineage()
        // Taken of the ancestor after the fork.
        #expect(Self.cut(ReceiptSpan(from: 12, to: 20), of: 2, logs: logs, origins: origins) == .notOnTheWay)
        // Of a peer set up on its own.
        var peer = Builder(4)
        peer.added()
        peer.taken(40)
        logs[4] = peer.log
        origins[4] = .setUp
        #expect(Self.cut(ReceiptSpan(from: 40, to: 20), of: 2, logs: logs, origins: origins) == .notOnTheWay)
        // Of a sibling fork of the same base.
        var sibling = Builder(5)
        sibling.added(parentComputer: 1, parentCheckpoint: 11)
        sibling.taken(50)
        logs[5] = sibling.log
        origins[5] = .fork(computer: 1, checkpoint: 11)
        #expect(Self.cut(ReceiptSpan(from: 50, to: 20), of: 2, logs: logs, origins: origins) == .notOnTheWay)
    }

    @Test func whatTheRecordsHeldDoNotSayIsNeverGuessed() {
        let (logs, origins, _) = Self.lineage()
        // The ancestor's record is not read yet.
        var noBase = logs
        noBase[1] = nil
        #expect(Self.cut(ReceiptSpan(from: 10, to: 20), of: 2, logs: noBase, origins: origins) == .needsRecord(1))
        // Where the fork came from is not known.
        var unknown = origins
        unknown[2] = .unknown
        #expect(Self.cut(ReceiptSpan(from: 10, to: 20), of: 2, logs: logs, origins: unknown) == .unknown)
        // A record cut short may have lost the line of a checkpoint.
        var long = Builder(6)
        long.added()
        for _ in 0..<RecordLog.capacity { long.work() }
        long.taken(60)
        let truncated = long.log
        #expect(truncated.isTruncated)
        #expect(Self.cut(ReceiptSpan(endingAt: 60), of: 6, logs: [6: truncated], origins: [6: .setUp]) == .unknown)
        #expect(Self.cut(ReceiptSpan(from: 1, to: 60), of: 6, logs: [6: truncated], origins: [6: .setUp]) == .unknown)
    }

    /// A fork made at a checkpoint its source inherited and never took: the walk goes on up to
    /// the computer that took it, as long as each fork on the way was made at that checkpoint.
    @Test func aForkAtAnInheritedCheckpointIsCutThroughItsSource() {
        var base = Builder(1)
        base.added()
        base.taken(10)
        base.work()
        base.taken(11)
        var middle = Builder(2)
        middle.added(parentComputer: 1, parentCheckpoint: 11)
        middle.work()
        var last = Builder(3)
        last.added(parentComputer: 2, parentCheckpoint: 11)
        last.work()
        last.taken(30)
        let logs: [UInt64: RecordLog] = [1: base.log, 2: middle.log, 3: last.log]
        let origins: [UInt64: ReceiptCut.Origin] = [1: .setUp, 2: .fork(computer: 1, checkpoint: 11), 3: .fork(computer: 2, checkpoint: 11)]
        // The middle computer holds none of the lines on the way.
        #expect(Self.cut(ReceiptSpan(from: 10, to: 30), of: 3, logs: logs, origins: origins)
            == .cut(ReceiptCut(segments: [
                .init(computer: 1, afterSeq: 2, throughSeq: 4),
                .init(computer: 3, afterSeq: nil, throughSeq: last.lastSeq),
            ])))
        // A middle computer forked at another checkpoint than the one passed down: no such way.
        var other = origins
        other[2] = .fork(computer: 1, checkpoint: 10)
        #expect(Self.cut(ReceiptSpan(from: 10, to: 30), of: 3, logs: logs, origins: other) == .notOnTheWay)
    }

    /// A fork made at a checkpoint its source holds from its own source, older than the one its
    /// source was forked at: the engine cuts it through the computer that took the checkpoint
    /// (`receiptAcross`, the `inherit` computer of `engine/src/loop/server.zig`'s tests).
    @Test func aForkAtAnOlderInheritedCheckpointIsCutAsTheEngineCutsIt() {
        var base = Builder(1)
        base.added()
        base.taken(10)
        base.work()
        base.taken(11)
        let base11 = base.lastSeq
        base.work()
        base.taken(12)
        var middle = Builder(2)
        middle.added(parentComputer: 1, parentCheckpoint: 12)
        middle.work()
        var last = Builder(3)
        last.added(parentComputer: 2, parentCheckpoint: 11)
        last.work()
        last.taken(30)
        let logs: [UInt64: RecordLog] = [1: base.log, 2: middle.log, 3: last.log]
        let origins: [UInt64: ReceiptCut.Origin] = [1: .setUp, 2: .fork(computer: 1, checkpoint: 12), 3: .fork(computer: 2, checkpoint: 11)]
        #expect(Self.cut(ReceiptSpan(from: 10, to: 30), of: 3, logs: logs, origins: origins)
            == .cut(ReceiptCut(segments: [
                .init(computer: 1, afterSeq: 2, throughSeq: base11),
                .init(computer: 3, afterSeq: nil, throughSeq: last.lastSeq),
            ])))
        // From the checkpoint itself: only the last computer's lines.
        #expect(Self.cut(ReceiptSpan(from: 11, to: 30), of: 3, logs: logs, origins: origins)
            == .cut(ReceiptCut(segments: [.init(computer: 3, afterSeq: nil, throughSeq: last.lastSeq)])))
        // Taken of the base after 11, the checkpoint the way down leaves it at.
        #expect(Self.cut(ReceiptSpan(from: 12, to: 30), of: 3, logs: logs, origins: origins) == .notOnTheWay)
    }

    @Test func aComputersOriginIsReadFromItsStateOrItsRecord() {
        #expect(ReceiptCut.origin(parentComputer: nil, parentCheckpoint: nil) == .setUp)
        #expect(ReceiptCut.origin(parentComputer: 1, parentCheckpoint: 11) == .fork(computer: 1, checkpoint: 11))
        #expect(ReceiptCut.origin(parentComputer: 1, parentCheckpoint: nil) == .unknown)

        var forked = Builder(2)
        forked.added(parentComputer: 1, parentCheckpoint: 11)
        #expect(ReceiptCut.origin(record: forked.log, of: 2) == .fork(computer: 1, checkpoint: 11))
        var setUp = Builder(3)
        setUp.added()
        #expect(ReceiptCut.origin(record: setUp.log, of: 3) == .setUp)
        // A record of protocol v1 names the checkpoint and a role, never the parent computer.
        let legacy = Wire.recordLine(
            seq: 1, history: Self.h, eventSeq: 1, computer: 4, timeNs: 1_764_000_000_000_000_000, kind: "computer_added",
            fields: ["computer_id": 4, "name": "old", "role": "fork", "state": "setting_up", "network_mode": "open",
                     "parent_checkpoint": 11, "op": NSNull()])
        #expect(ReceiptCut.origin(record: RecordLog(lines: [legacy]), of: 4) == .unknown)
        #expect(ReceiptCut.origin(record: nil, of: 4) == .unknown)
        #expect(ReceiptCut.origin(record: RecordLog(), of: 4) == .unknown)
    }

    /// The record's `computer_added` line is read by its two parent fields alone, as the
    /// engine's `originOf` reads it (`engine/src/loop/server.zig`).
    @Test func aComputersOriginIsReadFromItsRecordAsTheEngineReadsIt() {
        func origin(_ fields: [String: Any], of computer: UInt64 = 4) -> ReceiptCut.Origin {
            var fields = fields
            fields["computer_id"] = computer
            let line = Wire.recordLine(
                seq: 1, history: Self.h, eventSeq: 1, computer: computer, timeNs: 1_764_000_000_000_000_000,
                kind: "computer_added", fields: fields)
            return ReceiptCut.origin(record: RecordLog(lines: [line]), of: computer)
        }
        let rest: [String: Any] = ["name": "c", "state": "setting_up", "network_mode": "open", "op": NSNull()]
        func with(_ parents: [String: Any]) -> [String: Any] { rest.merging(parents) { $1 } }
        // Neither field: the engine falls back on its state, which the app does not hold here.
        #expect(origin(rest) == .unknown)
        // A field this build does not know the value of says nothing of where it came from.
        let future = with(["parent_computer": NSNull(), "parent_checkpoint": NSNull(), "state": "hibernating"])
        #expect(origin(future) == .setUp)
        // A setup of protocol v1 names a null checkpoint and no parent computer.
        #expect(origin(with(["role": "setup", "parent_checkpoint": NSNull()])) == .setUp)
        // A parent named in part, one that is the computer itself, or one that is not a number
        // is damage.
        #expect(origin(with(["parent_computer": 1])) == .unknown)
        #expect(origin(with(["parent_computer": 1, "parent_checkpoint": NSNull()])) == .unknown)
        #expect(origin(with(["parent_computer": NSNull(), "parent_checkpoint": 11])) == .unknown)
        #expect(origin(with(["parent_computer": 4, "parent_checkpoint": 11])) == .unknown)
        #expect(origin(with(["parent_computer": "1", "parent_checkpoint": 11])) == .unknown)
        #expect(origin(with(["parent_computer": 0, "parent_checkpoint": 11])) == .unknown)
        #expect(origin(with(["parent_computer": 1, "parent_checkpoint": 11])) == .fork(computer: 1, checkpoint: 11))
    }
}
