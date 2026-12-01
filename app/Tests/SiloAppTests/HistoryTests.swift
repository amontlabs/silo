import Foundation
import SiloClient
import Testing

@testable import SiloAppCore

/// History says only what the events show: what an event leaves uncertain makes no entry.
@Suite struct HistoryTests {
    static let h = Wire.historyHex(5)

    /// Events numbered from 1, each ending its own input.
    static func events(_ list: [(SiloEventKind, [String: Any])]) -> [EventRecord] {
        list.enumerated().map { i, e in Wire.record(UInt64(i + 1), ends: true, e.0, e.1) }
    }

    /// A computer set up, or forked from computer `from` at checkpoint `parent`.
    static func added(
        _ c: UInt64, _ name: String, parent: UInt64? = nil, from: UInt64 = 1, state: String = "setting_up"
    ) -> (SiloEventKind, [String: Any]) {
        (.computerAdded, [
            "computer": c, "name": name, "state": state, "network_mode": "open",
            "parent_computer": parent == nil ? NSNull() : from, "parent_checkpoint": Wire.null(parent), "op": NSNull(),
        ])
    }

    static func state(_ c: UInt64, _ s: String) -> (SiloEventKind, [String: Any]) {
        (.computerState, ["computer": c, "state": s])
    }

    static func checkpoint(_ c: UInt64, _ cp: UInt64, parent: UInt64?, taken: Bool, label: String? = nil) -> (SiloEventKind, [String: Any]) {
        (.computerCheckpoint, ["computer": c, "checkpoint": cp, "parent": Wire.null(parent), "taken": taken, "label": label ?? NSNull()])
    }

    static func started(_ op: UInt64, _ c: UInt64, _ kind: String) -> (SiloEventKind, [String: Any]) {
        (.operationStarted, ["op": op, "computer": c, "kind": kind, "holds_computer": true])
    }

    static func finished(_ op: UInt64, _ c: UInt64) -> (SiloEventKind, [String: Any]) {
        (.operationFinished, ["op": op, "outcome": ["kind": "done"], "computer": c])
    }

    static func build(_ list: [(SiloEventKind, [String: Any])], projection: FakeState? = nil) -> [HistoryEntry] {
        let records = events(list)
        let p = projection ?? FakeState(history: h, seq: UInt64(records.count))
        return HistoryBuilder.build(recordItems: [], liveEvents: records, projection: Wire.projection(p), names: [:]).reversed()
    }

    /// A restore to a later checkpoint is a restore, not a checkpoint taken.
    @Test func aRestoreForwardIsARestore() {
        let entries = Self.build([
            Self.added(1, "dev-box", state: "stopped"),
            Self.started(10, 1, "create_checkpoint"), Self.checkpoint(1, 1, parent: nil, taken: true), Self.finished(10, 1),
            Self.started(11, 1, "create_checkpoint"), Self.checkpoint(1, 2, parent: 1, taken: true), Self.finished(11, 1),
            Self.started(12, 1, "restore_checkpoint"), Self.state(1, "restoring"), Self.checkpoint(1, 1, parent: 2, taken: false),
            Self.state(1, "stopped"), Self.finished(12, 1),
            Self.started(13, 1, "restore_checkpoint"), Self.state(1, "restoring"), Self.checkpoint(1, 2, parent: 1, taken: false),
            Self.state(1, "stopped"), Self.finished(13, 1),
        ])
        #expect(entries.map(\.category) == [.lifecycle, .checkpoint, .checkpoint, .restore, .restore])
        #expect(entries.last?.title == "Restored dev-box to checkpoint #2")
    }

    /// The save taken before a restore is a checkpoint; the one gone back to is the restore.
    @Test func theSaveBeforeARestoreIsACheckpoint() {
        let entries = Self.build([
            Self.added(1, "dev-box", state: "stopped"),
            Self.checkpoint(1, 1, parent: nil, taken: true),
            Self.started(12, 1, "restore_checkpoint"), Self.state(1, "restoring"),
            Self.checkpoint(1, 3, parent: 1, taken: true), Self.checkpoint(1, 1, parent: 3, taken: false), Self.state(1, "stopped"), Self.finished(12, 1),
        ])
        #expect(entries.map(\.category) == [.lifecycle, .checkpoint, .checkpoint, .restore])
    }

    /// A restore forward whose operation started before the events read is still a restore: the
    /// event says the checkpoint was gone back to, whatever its number.
    @Test func aRestoreForwardWithoutItsOperationIsARestore() {
        let entries = Self.build([
            Self.added(1, "dev-box", state: "stopped"),
            Self.checkpoint(1, 2, parent: nil, taken: true),
            Self.state(1, "restoring"), Self.checkpoint(1, 5, parent: 2, taken: false), Self.state(1, "stopped"),
            Self.finished(12, 1),
        ])
        #expect(entries.map(\.category) == [.lifecycle, .checkpoint, .restore])
        #expect(entries.last?.title == "Restored dev-box to checkpoint #5")
    }

    /// A checkpoint followed live shows the label it was asked for with at once.
    @Test func aLiveCheckpointShowsItsLabel() {
        let entries = Self.build([
            Self.added(1, "dev-box", state: "stopped"),
            Self.started(10, 1, "create_checkpoint"), Self.checkpoint(1, 1, parent: nil, taken: true, label: "before tests"),
            Self.finished(10, 1),
        ])
        #expect(entries.last?.title == "Checkpoint #1 of dev-box (before tests)")
    }

    /// A link answered and a port closed are entries of their computer, followed live or read from
    /// the engine's own record, though the port's opening was never read.
    @Test func linkAndPortEntriesNameTheirComputer() {
        let live = Self.build([
            Self.added(1, "dev-box", state: "stopped"),
            (.linkResolved, ["link": 9, "outcome": "approved", "computer": 1]),
            (.portClosed, ["port": 4, "computer": 1]),
        ])
        #expect(live.map(\.computer) == [1, 1, 1])
        #expect(live.last?.title == "Closed a port of dev-box")
        let lines = [
            Wire.recordLine(seq: 1, history: Self.h, eventSeq: 1, computer: nil, timeNs: 1_764_000_000_000_000_000, kind: "link_resolved", fields: ["link": 9, "outcome": "denied", "computer_id": 2]),
            Wire.recordLine(seq: 2, history: Self.h, eventSeq: 2, computer: nil, timeNs: 1_764_000_000_000_000_001, kind: "port_closed", fields: ["port": 4, "computer_id": 2]),
        ]
        let read = HistoryBuilder.build(
            recordItems: HistoryBuilder.recordItems(lines), liveEvents: [], projection: Wire.projection(FakeState(history: Self.h, seq: 2)), names: [:])
        #expect(read.map(\.computer) == [2, 2])
    }

    /// A restore of a running or paused computer says nothing of the state it comes back in.
    @Test func aRestoreSaysNothingOfTheStateAfter() {
        let entries = Self.build([
            Self.added(1, "dev-box", state: "stopped"),
            Self.state(1, "starting"), Self.state(1, "running"),
            Self.state(1, "restoring"), Self.state(1, "running"),
            Self.state(1, "pausing"), Self.state(1, "paused"),
            Self.state(1, "restoring"), Self.state(1, "paused"),
        ])
        #expect(entries.map(\.title) == ["Set up dev-box", "Started dev-box", "Paused dev-box"])
    }

    /// A state change whose state before is not known makes no entry.
    @Test func aStateChangeWithoutItsStateBeforeSaysNothing() {
        let entries = Self.build([Self.state(1, "running"), Self.state(1, "stopped")])
        #expect(entries.isEmpty)
    }

    /// A computer that goes before its setup finished failed to be set up; it was not dropped.
    @Test func aFailedSetupOrForkIsSaidSo() {
        let entries = Self.build([
            Self.added(1, "dev-box"), (.computerDropped, ["computer": 1]),
            Self.added(2, "try-bun", parent: 7), (.computerDropped, ["computer": 2]),
            Self.added(3, "keep", state: "stopped"), (.computerDropped, ["computer": 3]),
            Self.added(4, "ready"), Self.state(4, "stopped"),
            (.linkResolved, ["link": 9, "outcome": "expired", "computer": 4]),
        ])
        #expect(entries.map(\.title) == [
            "Set up dev-box", "Setup failed for dev-box", "Forked try-bun from checkpoint #7", "Setup failed for try-bun",
            "Set up keep", "Dropped keep", "Set up ready",
        ])
    }

    /// A fork recorded by protocol v1 names its checkpoint and not its parent computer: it is
    /// still said to be a fork (`old-records-stay-readable`).
    @Test func aFirstVersionForkInTheRecordIsAFork() {
        let legacy = Wire.recordLine(
            seq: 1, history: Self.h, eventSeq: 1, computer: 4, timeNs: 1_764_000_000_000_000_000, kind: "computer_added",
            fields: ["computer_id": 4, "name": "old", "role": "fork", "state": "setting_up", "network_mode": "open",
                     "parent_checkpoint": 11, "op": NSNull()])
        let entries = HistoryBuilder.build(
            recordItems: HistoryBuilder.recordItems([legacy]), liveEvents: [],
            projection: Wire.projection(FakeState(history: Self.h, seq: 1)), names: [:])
        #expect(entries.map(\.title) == ["Forked old from checkpoint #11"])
    }

    /// Lines of several computers' records come in the engine's order, whatever their clocks.
    @Test func recordsOfSeveralComputersFollowTheEnginesOrder() {
        func line(_ seq: UInt64, computer: UInt64, timeNs: Int64, _ kind: String, _ fields: [String: Any]) -> RecordLine {
            Wire.recordLine(seq: seq, history: Self.h, eventSeq: seq, computer: computer, timeNs: timeNs, kind: kind, fields: fields)
        }
        let base: Int64 = 1_764_000_000_000_000_000
        // Computer 2's clock is behind: its later events carry earlier times.
        let lines = [
            line(1, computer: 1, timeNs: base + 10, "computer_added", [
                "computer_id": 1, "name": "a", "state": "stopped", "network_mode": "open",
                "parent_computer": NSNull(), "parent_checkpoint": NSNull(), "op": NSNull(),
            ]),
            line(2, computer: 2, timeNs: base + 1, "computer_added", [
                "computer_id": 2, "name": "b", "state": "stopped", "network_mode": "open",
                "parent_computer": NSNull(), "parent_checkpoint": NSNull(), "op": NSNull(),
            ]),
            line(3, computer: 1, timeNs: base + 20, "network_mode", ["computer_id": 1, "mode": "closed"]),
            line(4, computer: 2, timeNs: base + 2, "network_mode", ["computer_id": 2, "mode": "limited"]),
        ]
        let p = FakeState(history: Self.h, seq: 4)
        let entries = HistoryBuilder.build(
            recordItems: HistoryBuilder.recordItems(lines), liveEvents: [], projection: Wire.projection(p), names: [:])
        #expect(entries.map(\.eventSeq) == [4, 3, 2, 1])
        #expect(entries.allSatisfy { if case .record = $0.source { $0.time != nil } else { false } })
    }

    /// Lines of the first version, which name no history, are told apart by their computer:
    /// two computers' records number their lines alike.
    @Test func firstVersionLinesOfTwoComputersAreBothKept() {
        func line(_ computer: UInt64) -> RecordLine {
            var object: [String: Any] = [
                "v": 1, "seq": 1, "prev": String(repeating: "0", count: 64), "time": Wire.rfc3339(1_764_000_000_000_000_000),
                "computer": "c\(computer)", "source": ["engine_event": 3], "is": "fact", "kind": "host_allowed",
            ]
            object["computer_id"] = computer
            object["host"] = "a.example"
            do {
                let data = try JSONSerialization.data(withJSONObject: object)
                return try RecordLine.decode(line: String(decoding: data, as: UTF8.self))
            } catch {
                preconditionFailure("\(error)")
            }
        }
        let entries = HistoryBuilder.build(
            recordItems: HistoryBuilder.recordItems([line(1), line(2)]), liveEvents: [],
            projection: Wire.projection(FakeState(history: Self.h, seq: 9)), names: [:])
        #expect(entries.count == 2)
    }

    /// After events went missing, what was known of a computer is not trusted: its drop is a
    /// drop, not a failed setup.
    @Test func whatWasKnownIsForgottenAcrossMissingEvents() {
        let records = [
            Wire.record(1, ends: true, .computerAdded, Self.added(1, "dev-box").1),
            Wire.record(5, ends: true, .computerDropped, ["computer": 1]),
        ]
        let entries = HistoryBuilder.build(
            recordItems: [], liveEvents: records, projection: Wire.projection(FakeState(history: Self.h, seq: 5)), names: [:])
        #expect(entries.map(\.title) == ["Dropped dev-box", "Set up dev-box"])
        // A computer whose record was read whole keeps what was known.
        let kept = HistoryBuilder.build(
            recordItems: [], liveEvents: records, projection: Wire.projection(FakeState(history: Self.h, seq: 5)), names: [:],
            completeComputers: [1])
        #expect(kept.first?.title == "Setup failed for dev-box")
    }

    /// A revert is offered only for a computer that exists, is settled, and would change.
    @Test func revertsAreOfferedOnlyWhenTheyApply() {
        let list = [
            Self.added(1, "dev-box", state: "stopped"),
            Self.checkpoint(1, 1, parent: nil, taken: true),
            Self.checkpoint(1, 2, parent: 1, taken: true),
            (SiloEventKind.networkMode, ["computer": 1, "mode": "closed"] as [String: Any]),
        ]
        var p = FakeState(history: Self.h, seq: 4)
        p.computers = [.init(id: 1, name: "dev-box", state: .stopped, networkMode: .closed, lastCheckpoint: 2)]
        let settled = Self.build(list, projection: p)
        #expect(settled[1].revert?.call == .restoreCheckpoint(computer: 1, checkpoint: 1))
        #expect(settled[2].revert == nil, "the computer is at #2 already")
        #expect(settled[3].revert == HistoryRevertAction(history: Self.h, call: .setNetworkMode(computer: 1, mode: .open)))

        p.computers[0].op = 9
        #expect(Self.build(list, projection: p).allSatisfy { $0.revert == nil }, "an operation holds it")
        p.computers[0].op = nil
        p.computers[0].state = .starting
        #expect(Self.build(list, projection: p).allSatisfy { $0.revert == nil }, "it is not settled")
        p.computers = []
        #expect(Self.build(list, projection: p).allSatisfy { $0.revert == nil }, "it is gone")
    }

    /// A record of an earlier history, or of the first version with no history, makes entries
    /// that offer nothing to do.
    @Test func anEarlierHistoryOffersNoRevert() {
        let old = Wire.historyHex(4)
        let line = Wire.recordLine(
            seq: 1, history: old, eventSeq: 9, computer: 1, timeNs: 1_764_000_000_000_000_000,
            kind: "host_allowed", fields: ["computer_id": 1, "host": "a.example"])
        var p = FakeState(history: Self.h, seq: 1)
        p.computers = [.init(id: 1, name: "dev-box", state: .stopped, networkMode: .open, hosts: ["a.example"])]
        let entries = HistoryBuilder.build(
            recordItems: HistoryBuilder.recordItems([line]), liveEvents: [], projection: Wire.projection(p), names: [:])
        #expect(entries.count == 1 && entries[0].revert == nil)
    }
}
